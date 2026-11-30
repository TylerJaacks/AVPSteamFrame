# Setup

## What you need

**On the Mac**

- Apple Silicon Mac with Xcode and a visionOS simulator runtime installed.
  Stereo and head tracking are verified on the visionOS 27.2 simulator; 27.3
  also loads the hook and streams stereo. `scripts/start.sh` boots the newest
  Apple Vision Pro simulator installed unless one is already running.
- The Swift toolchain that comes with Xcode. Nothing else to install.

**On the Steam Frame**

- A browser with WebXR. On the Frame that arrived in the SteamOS 0.5.7 beta
  (Chromium 157 or later).
- Developer Mode and SSH enabled, so the Mac can forward the page to it:
  Steam Settings > System > Enable Developer Mode, then Developer > Set User
  Password.
- The Mac and the Frame on the same network.

## 1. Start everything on the Mac

```bash
scripts/start.sh
```

This:

1. builds `simcast`,
2. boots the Apple Vision Pro simulator if none is running,
3. loads the hook into it (the simulator's UI restarts once),
4. starts streaming and prints `Viewer page: http://localhost:8765`.

Variants:

| Command | Result |
|---|---|
| `scripts/start.sh` | Stereo and head tracking |
| `scripts/start.sh --mono` | Head tracking, single picture |
| `scripts/start.sh --no-hook` | Plain capture of the simulator window |
| `scripts/start.sh -- --eye-width 1080` | Anything after `--` goes to `simcast` |

Stop it with Ctrl-C. The simulator keeps running.

### macOS permissions

The first run asks for two permissions, for the app you launch it from
(Terminal, iTerm, Claude, ...):

- **Screen Recording** (System Settings > Privacy & Security > Screen &
  System Audio Recording): to capture the simulator window.
- **Accessibility** (System Settings > Privacy & Security > Accessibility):
  to send clicks and keys to the simulator.

Restart `scripts/start.sh` after granting them. With the hook loaded, video
works without Screen Recording, and viewing works without Accessibility.

## 2. Check it on the Mac

Open <http://localhost:8765> in a browser on the Mac. You should see the
simulator, and the line at the bottom should read something like
`2880×810 stereo · 60 fps`. In stereo the browser tab shows the left eye.

## 3. Connect the Steam Frame

Browsers only allow WebXR and video decoding on `localhost` or HTTPS, so the
page is forwarded to the Frame over SSH rather than opened by the Mac's
address. In a second terminal:

```bash
scripts/tunnel.sh steamos@<frame-address>
```

Leave it running. In the Frame's browser, open:

```
http://localhost:8765
```

Press **Enter headset view**.

## 4. In the headset

You start in **panel mode**: the simulator is a curved panel in passthrough.

| Control | Does |
|---|---|
| Trigger | Pinch (click or drag) where the ray points |
| Thumbstick | Scroll |
| Grip | Bring the panel back in front of you |
| A / X | Switch head tracking on and off |

Press **A / X** for **tracking mode**: your head now moves the simulator's
camera and the picture fills a 90-degree window in front of you. Tracking
carries on from wherever the simulator's camera is, so you can still
reposition with the simulator's own controls.

If no controller is tracked, the centre of your view is the pointer.

## 5. Clicking things

The picture comes straight from the hook, but clicks are delivered as mouse
events to the simulator's window in Xcode's Device Hub. To pinch things:

1. Open Device Hub and select the running Apple Vision Pro:

```bash
open /Applications/Xcode.app/Contents/Applications/DeviceHub.app
```

2. Tell `simcast` where the simulator's viewport sits inside that window:

```bash
scripts/start.sh -- --crop 0.235,0.25,0.22,0.24
```

The four numbers are the fractions of the window to trim from the left, top,
right and bottom. Those values fit Device Hub's default layout with both
side panels showing; hiding the panels changes them. The first pinch brings
Device Hub to the front, and input is only sent while it is frontmost.

## Options

### `simcast`

```bash
.build/release/simcast --help
```

| Option | Meaning | Default |
|---|---|---|
| `--port N` | Page on N, stream on N+1 | 8765 |
| `--title S` | Simulator window title must contain S | Vision |
| `--crop L,T,R,B` | Fractions of the window to trim from each side | none |
| `--max N` | Longest side of the stream, window capture | 1920 |
| `--list` | List candidate windows and exit | |
| `--fps N` | Frame rate | 60 |
| `--mbps N` | Bitrate in megabits per second | 16 |
| `--eye-width N` | Widest each eye is streamed at, stereo | 1440 |
| `--pose-port N` | UDP port the hook listens on for head poses | 8767 |
| `--frame-port N` | UDP port `simcast` listens on for stereo frames | 8768 |

### The hook

```bash
./hook/inject.sh
```

| Command | Result |
|---|---|
| `./hook/inject.sh` | Head tracking and stereo |
| `./hook/inject.sh --mono` | Head tracking only |
| `./hook/inject.sh --remove` | Take the hook out |
| `IPD=63 ./hook/inject.sh` | Eye separation in millimetres (default 64) |

Loading or removing the hook restarts the simulator's system UI, which
closes running apps. It lasts until the simulator shuts down; run it again
after a restart. `scripts/start.sh` does this for you.

### The page

Add to the page address:

| Parameter | Meaning | Default |
|---|---|---|
| `?lag=N` | Mono tracking only: estimated picture delay in milliseconds, used to keep the world still as you turn | 80 |

## Running the pieces by hand

`scripts/start.sh` is only a convenience. The same thing step by step:

```bash
swift build -c release
```

```bash
xcrun simctl boot "Apple Vision Pro"
```

If you have several simulators with that name, use the identifier from
`xcrun simctl list devices` instead.

```bash
./hook/inject.sh
```

```bash
.build/release/simcast
```
