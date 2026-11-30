# simcast

Stream the Apple visionOS Simulator from a Mac to a Steam Frame, in stereo
and with head tracking, so you can test a visionOS app from inside a headset
instead of on a laptop screen.

- **Stereo.** Each eye gets its own view of the simulated world.
- **Head tracking.** Your head moves the simulator's camera.
- **Pointer and pinch.** The controller ray is the simulator's gaze pointer
  and the trigger is a pinch.
- **Passthrough.** Without head tracking, the simulator floats in your room
  as a curved panel.

It needs no app on the headset: the Frame's browser opens a page served by
the Mac.

> **Status.** Everything on the Mac side is tested from a desktop browser:
> video, stereo pairs, click input and head-pose injection. The headset view
> has not yet been run on a real Steam Frame. Stereo and head tracking use
> private simulator internals, verified on the visionOS 27.2 simulator; the
> 27.3 simulator also loads the hook and streams stereo.

## Quick start

On the Mac, with Xcode and a visionOS simulator installed:

```bash
scripts/start.sh
```

That builds everything, boots the Apple Vision Pro simulator, loads the
stereo and head-tracking hook into it, and starts the stream. Check it at
<http://localhost:8765> in a browser on the Mac.

Then connect the Frame (Developer Mode and SSH on):

```bash
scripts/tunnel.sh steamos@<frame-address>
```

In the Frame's browser open `http://localhost:8765` and press
**Enter headset view**.

| Control | Does |
|---|---|
| Trigger | Pinch (click or drag) where the ray points |
| Thumbstick | Scroll |
| A / X | Head tracking on / off |
| Grip | Bring the panel back in front of you |

Full instructions, including the macOS permissions and what to do for
clicks: [docs/SETUP.md](docs/SETUP.md).

## Documentation

- [docs/SETUP.md](docs/SETUP.md): step-by-step setup and every option.
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): what to check when
  something does not work.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): how it works, the ports and
  message formats, and where to change things.

## Layout

```
Package.swift            Swift package for the Mac host
Sources/simcast/         the Mac host
  main.swift               wires the pieces together
  Settings.swift           command-line options
  Capture.swift            captures the simulator window (mono)
  FrameFeed.swift          receives stereo pairs from the hook
  Encoder.swift            H.264 encoding
  Server.swift             serves the page and the stream
  Input.swift              pointer, keys and head poses back to the simulator
  web/                     the page the headset opens
hook/                    the library loaded into the simulator
  simhook.m                head poses in, stereo pairs out
  build.sh, inject.sh      build it, load it
scripts/
  start.sh                 boot, load the hook, run
  tunnel.sh                make the page reachable on the Frame
docs/                    setup, troubleshooting, architecture
```

There is no Xcode project. The host is a Swift package: build it with
`swift build -c release`, or open the folder in Xcode with `xed .` and Xcode
uses `Package.swift` directly. The hook is one file built by `hook/build.sh`.

## Limits

- The simulator renders one eye per frame, so the hook draws left and right
  on alternate frames: 120 frames a second become 60 stereo pairs. Fast
  motion is drawn a 120th of a second apart in the two eyes, and the
  simulator's own window shimmers slightly while the hook is loaded.
- Stereo has only been checked on the simulator's home environment. An app
  that draws with Metal through CompositorServices renders in its own
  process and may come out mono.
- The simulator has no hand tracking, so input is pointer and pinch only.

## Credits

The hook follows the injection approach of
[zhuowei/VisionOSStereoScreenshots](https://github.com/zhuowei/VisionOSStereoScreenshots).
