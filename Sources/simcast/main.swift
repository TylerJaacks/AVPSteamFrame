// simcast: streams the visionOS Simulator from this Mac to a headset browser.
//
// Two picture sources feed one stream:
//   - Capture    the simulator's window, via ScreenCaptureKit (mono)
//   - FrameFeed  stereo pairs from the hook inside the simulator (hook/simhook.m)
// The hook's frames take over whenever they are flowing.
//
// Input from the viewer goes the other way through Input: pointer and keys as
// macOS events aimed at the simulator window, head poses on to the hook.

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)

// ScreenCaptureKit needs a window-server connection, which a bare command-line
// process only gets once NSApplication exists.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let settings = Settings.fromCommandLine()

if !CGPreflightScreenCaptureAccess() {
    CGRequestScreenCaptureAccess()
    print("Screen Recording is not granted yet. Allow it for the app running simcast in System Settings > Privacy & Security > Screen & System Audio Recording, then run simcast again.")
}

let capture = Capture(settings: settings)

if settings.listOnly {
    Task {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let windows = capture.candidates(content)
            if windows.isEmpty { print("No Device Hub or Simulator windows are open.") }
            for w in windows { print("\(Int(w.frame.width))x\(Int(w.frame.height))  \(w.title ?? "(untitled)")") }
            exit(0)
        } catch {
            print("Cannot read windows: \(error.localizedDescription)")
            exit(1)
        }
    }
    dispatchMain()
}

let server = Server(port: settings.httpPort)
let feed = FrameFeed(settings: settings)
let input = Input(settings: settings, frame: { capture.windowFrame }, fullFrame: { capture.fullWindowFrame })
if !Input.promptForAccess() {
    print("Accessibility is not granted yet, so the stream is view-only. Allow it in System Settings > Privacy & Security > Accessibility to control the simulator from the headset.")
}

// MARK: Picture out. Everything that touches the server hops to the main queue.

capture.onConfig = { width, height in
    DispatchQueue.main.async {
        if !feed.isActive { server.setConfig(width: width, height: height, stereo: false) }
    }
}
capture.onFrame = { data, isKey in
    DispatchQueue.main.async {
        if !feed.isActive { server.broadcast(frame: data, isKey: isKey) }
    }
}
feed.onConfig = { width, height in
    DispatchQueue.main.async { server.setConfig(width: width, height: height, stereo: true) }
}
feed.onFrame = { data, isKey, pose in
    DispatchQueue.main.async { server.broadcast(frame: data, isKey: isKey, pose: pose) }
}
feed.onStopped = {
    // The hook went away: fall back to the captured window if there is one.
    DispatchQueue.main.async {
        let (width, height) = capture.pixelSize
        guard width > 0 else { return }
        server.setConfig(width: width, height: height, stereo: false)
        capture.requestKeyframe()
    }
}

// MARK: Requests and input in

server.onKeyframeNeeded = {
    if feed.isActive { feed.requestKeyframe() } else { capture.requestKeyframe() }
}
server.onMessage = { input.handle($0) }
server.onViewersChanged = { count in
    print("Viewers connected: \(count)")
    feed.wanted = count > 0
    if count == 0 { input.releaseAll() }
}

// MARK: Start

do {
    try server.start()
} catch {
    print("Cannot listen on ports \(settings.httpPort)/\(settings.httpPort + 1): \(error.localizedDescription)")
    exit(1)
}
feed.start()
print("Viewer page: http://localhost:\(settings.httpPort)")

Task { await capture.run() }
app.run()
