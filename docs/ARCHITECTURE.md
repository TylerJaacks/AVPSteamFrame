# Architecture

## Overview

```
 visionOS Simulator (backboardd)            Mac                          Steam Frame
┌──────────────────────────────┐   ┌──────────────────────┐        ┌────────────────────┐
│ simhook.m                    │   │ simcast              │        │ browser page (web/)│
│                              │   │                      │        │                    │
│  renders L, R on alternate   │   │                      │        │                    │
│  frames, packs pairs ────────┼──▶│ FrameFeed ─┐         │  H.264 │ WebCodecs decode   │
│        shared file + UDP 8768│   │            ├ Encoder ├───────▶│ WebGL / WebXR draw │
│                              │   │ Capture ───┘  Server │  WS    │                    │
│                              │   │ (window, mono)       │  8766  │                    │
│  applies head pose ◀─────────┼───┤ Input ◀──────────────┤◀───────┤ pointer, keys,     │
│        UDP 8767              │   │   │                  │  JSON  │ head pose          │
└──────────────────────────────┘   │   ▼ mouse / keys     │        └────────────────────┘
                                   │ Device Hub window    │          page from HTTP 8765
                                   └──────────────────────┘          via ssh -R tunnel
```

There are two ways the picture leaves the simulator. `simcast` uses the
hook's whenever it is flowing and falls back to the window otherwise.

| Source | What | Needs |
|---|---|---|
| `FrameFeed` | Stereo pairs straight from the simulator's renderer | The hook, with stereo on |
| `Capture` | The simulator's window in Device Hub, mono | Screen Recording, the window open |

## Ports and files

| Where | What | Direction |
|---|---|---|
| TCP 8765 | The viewer page (HTTP) | Mac → browser |
| TCP 8766 | Video and input (WebSocket) | both |
| UDP 8767, localhost | Head poses | `simcast` → hook |
| UDP 8768, localhost | "A new stereo pair is ready" | hook → `simcast` |
| `/tmp/simcast-frames.bin` | The stereo pairs' pixels | hook → `simcast` |

The simulator shares the Mac's network stack and file system, which is why
localhost UDP and a file in `/tmp` work between them.

## The Mac host (`Sources/simcast`)

| File | Role |
|---|---|
| `main.swift` | Creates the pieces and connects their callbacks. |
| `Settings.swift` | Command-line options and their defaults. |
| `Capture.swift` | Finds the simulator window, captures it with ScreenCaptureKit, follows it as it moves or resizes, applies `--crop`. |
| `FrameFeed.swift` | Listens for the hook's notices, maps the shared file, scales each pair with a `VTPixelTransferSession`, encodes it. |
| `Encoder.swift` | Low-latency hardware H.264 through VideoToolbox, emitted as Annex B with SPS/PPS on every keyframe. |
| `Server.swift` | A minimal HTTP server for `web/` and a WebSocket server for the stream. Drops viewers that fall behind to the next keyframe rather than adding delay. |
| `Input.swift` | Viewer messages to macOS mouse and key events aimed at the simulator window; head poses on to the hook. |

Threading: the server and input run on the main queue. Capture and the
feed each have their own queue and hop to main to send.

### Input safety

Mouse and key events are global, so `Input` only posts them while the
simulator's app is frontmost. The first press raises it and waits for the
window to stop moving before clicking. Without this, a click meant for a
covered simulator window lands on whatever is on top.

## The stream protocol

One WebSocket on the port after the page's.

**Server → page, text:** sent when the stream starts or changes shape.

```json
{"t": "config", "w": 2880, "h": 810, "stereo": true, "codec": "avc1.640033"}
```

In stereo the picture is side by side: left eye in the left half.

**Server → page, binary:** one per video frame.

| Bytes | Content |
|---|---|
| 0 | Flags: 1 = keyframe, 2 = pose is valid |
| 1–8 | Send time, milliseconds since 1970, float64 little-endian |
| 9–36 | Head pose the frame was rendered from: position xyz, rotation xyzw, float32 little-endian |
| 37– | H.264 access unit, Annex B |

**Page → server, text:**

| Message | Meaning |
|---|---|
| `{"t":"move","x":0.4,"y":0.6}` | Pointer position, as fractions of the picture |
| `{"t":"down","x":..,"y":..}` / `{"t":"up"}` | Press and release (pinch) |
| `{"t":"scroll","dx":..,"dy":..}` | Scroll, in pixels |
| `{"t":"key","code":13,"down":true,"shift":false,...}` | A key, as a macOS virtual key code |
| `{"t":"pose","p":[x,y,z],"q":[x,y,z,w]}` | Head pose, relative to where tracking was switched on |
| `{"t":"key"}` (no code) | Ask for a keyframe |

## The page (`Sources/simcast/web`)

Plain scripts that share one scope, loaded in this order:

| File | Role |
|---|---|
| `main.js` | The page elements and the WebGL context. |
| `stream.js` | WebSocket, WebCodecs decoder, `send()`. |
| `render.js` | The shader, meshes and video texture. |
| `flat.js` | The browser-tab view and mouse/keyboard input. |
| `headset.js` | The WebXR view: panel mode, tracking mode, controllers. |
| `start.js` | Starts everything. |

**Panel mode** draws the picture on a section of a cylinder fixed in the
room. **Tracking mode** draws it on a flat window sized to the simulator's
field of view (90 degrees wide), placed at the head pose that came with the
frame. Because the picture stays where it was rendered from while your head
keeps moving, the simulated world holds still between frames. In stereo each
eye's window is centred on that eye, so distant things in the simulator have
no disparity and look distant.

## The hook (`hook/simhook.m`)

`inject.sh` asks the simulator's `launchd` to start `backboardd` with
`DYLD_INSERT_LIBRARIES` pointing at the hook, then restarts it. `backboardd`
is the process that renders the simulated headset's view.

### Head tracking

The simulator models the headset as an `RSSimulatedHeadset` object (private,
in RealitySimulation). The hook replaces its `init` to capture the instance,
then calls `setHMDPose:` with each pose it receives. The pose structure is a
position (`simd_float3`) followed by a rotation (`simd_quatf`).

Poses arrive relative to where the wearer was when tracking was switched on
and are applied on top of the simulator's camera pose at that moment, so the
simulator's own navigation still combines with them.

### Stereo

The simulator renders a single 3840×2160 view. Its renderer could not be
made to draw two at once: presented with two views it draws both across the
same texture, whatever texture, layer or viewport each view asks for. So the
hook renders the eyes on alternate frames:

1. It interposes `cp_drawable_get_view`. Each frame it shifts the view's eye
   offset left or right by half the eye separation, by frame number. The
   offset lives inside the private `cp_view` structure; the hook finds where
   by changing a copy and asking the real accessor what moved. Only the
   renderer sees this, so apps still get a steady head pose.
2. It interposes `cp_drawable_encode_present`. For each frame it halves the
   rendered image and copies it into the left or right half of a
   side-by-side texture.
3. After each right-eye frame it copies the pair into the shared file and
   sends a notice (sequence, size, which of two buffers, and the head pose
   in force when the pair was rendered).

The simulator runs at 120 frames a second, giving 60 pairs.

## Changing things

- **A different headset.** Nothing is Frame-specific except
  `scripts/tunnel.sh`. Any browser with WebXR and WebCodecs H.264 works; the
  A / X button is `gamepad.buttons[4]` in `headset.js`.
- **Another simulator version.** If the hook logs that something is missing,
  the private names or layouts changed. Start from the class and symbol
  names in `simhook.m` and inspect the new runtime's `RSSimulatedHeadset`.
- **Picture quality.** `--eye-width` and `--mbps` on the host; the hook
  always produces half-resolution eyes (1920×1080 each).
- **Hand or eye input.** `headset.js` already prefers a gaze input source
  when the browser offers one. Hands would need a new message type and a
  way to feed them into the simulator.
