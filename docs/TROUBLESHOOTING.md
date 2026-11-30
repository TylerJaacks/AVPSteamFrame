# Troubleshooting

Start by reading what `simcast` printed, then the hook's log at
`hook/build/simhook.log`.

## On the Mac

**"Screen Recording is not granted yet" / "Cannot read windows"**
Allow the app you run `simcast` from in System Settings > Privacy & Security
> Screen & System Audio Recording, then start it again.

**"Waiting for a simulator window whose title contains ..."**
Only matters without the hook, or for clicks. Open Device Hub and select the
Apple Vision Pro. `simcast --list` shows the windows it can see; use
`--title` if yours is named differently.

**The page says "Waiting for the visionOS Simulator window on the Mac"**
Neither picture source is running. With the hook: check
`hook/build/simhook.log` ends with a `stereo: publishing` line; if not, run
`./hook/inject.sh` again. Without it: see the item above.

**`./hook/inject.sh` says the hook did not report in**
The log it prints says why. `RSSimulatedHeadset is missing or has changed`
or `could not locate the eye offset` means this simulator version's
internals differ from 27.2; `--mono` may still work when stereo does not.

**The hook stopped working after a while**
It only lasts while the simulator's `backboardd` keeps running. A simulator
restart, or a crash of its UI, drops it. Run `./hook/inject.sh` again.

**Clicks do nothing**
Accessibility must be granted, Device Hub must be open on the Apple Vision
Pro, and `--crop` must match where the viewport sits in that window (see
[SETUP.md](SETUP.md#5-clicking-things)). `Click dropped: could not bring the
simulator window to the front` means another app refused to give up focus.

**Clicks land in the wrong place**
The `--crop` numbers do not match Device Hub's current layout. Run without
the hook (`scripts/start.sh --no-hook -- --crop ...`) and adjust until the
page shows exactly the simulator's viewport.

**"Cannot listen on ports 8765/8766"**
Another `simcast` is still running (`pkill -x simcast`), or pick another
port with `--port`.

## On the headset

**"This browser cannot decode the stream on this address"**
The page was opened by the Mac's network address. Open it as
`http://localhost:8765` through `scripts/tunnel.sh`.

**"Headset view unavailable in this browser"**
The browser has no WebXR. Update the Frame to the SteamOS 0.5.7 beta or
later and use Chromium 157 or later.

**Low frame rate or stutter**
The Frame decodes H.264 in software. Lower the load:
`--eye-width 1080`, `--mbps 8`, or `--fps 45`.

**The world swims when I turn my head**
In stereo each picture is placed using the head pose it was drawn from, so
this should be small. In `--mono` it is estimated: tune `?lag=N` on the page
address. Network delay adds to it either way; use 5 GHz or 6 GHz Wi-Fi.

**Depth looks wrong or uncomfortable**
Set your own eye separation: `IPD=63 ./hook/inject.sh`.

**An app is flat while the home view has depth**
Apps that draw with Metal through CompositorServices render in their own
process, which the hook does not reach.

## Starting clean

```bash
pkill -x simcast
```

```bash
./hook/inject.sh --remove
```

```bash
xcrun simctl shutdown all
```
