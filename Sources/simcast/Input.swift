import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Turns viewer messages into mouse and keyboard events aimed at the
/// Simulator window. Positions arrive normalised (0...1) over the window.
final class Input {
    private let frame: () -> CGRect
    private let fullFrame: () -> CGRect
    private let settings: Settings
    private let bundleIDs: [String]
    private var poseSocket: Int32 = -1
    private var poseAddress = sockaddr_in()
    private var isDown = false
    private var last = CGPoint.zero
    private var warned = false
    private var pendingDown = false
    private var pendingNorm: (x: Double, y: Double)?
    private var releaseAfterDown = false

    init(settings: Settings, frame: @escaping () -> CGRect, fullFrame: @escaping () -> CGRect) {
        self.settings = settings
        self.bundleIDs = settings.bundleIDs
        self.frame = frame
        self.fullFrame = fullFrame
    }

    static func promptForAccess() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private func allowed() -> Bool {
        if AXIsProcessTrusted() { return true }
        if !warned {
            warned = true
            print("Input ignored: grant Accessibility to the app running simcast in System Settings > Privacy & Security.")
        }
        return false
    }

    private func point(_ x: Double, _ y: Double) -> CGPoint? {
        let f = frame()
        guard f.width > 0 else { return nil }
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        return CGPoint(x: f.minX + cx * f.width, y: f.minY + cy * f.height)
    }

    private func mouse(_ type: CGEventType, at p: CGPoint) {
        guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
        // Without a click count, SwiftUI and AppKit controls ignore the press.
        if type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged {
            e.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        e.post(tap: .cghidEventTap)
    }

    private func simulatorApp() -> NSRunningApplication? {
        bundleIDs.lazy.compactMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }.first
    }

    /// Events are only posted while the simulator is the frontmost app, so a
    /// click can never land on some other window that happens to cover it.
    private var isFront: Bool {
        guard let app = simulatorApp() else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }

    private func raise() {
        guard let app = simulatorApp() else { return }
        app.activate(options: [.activateAllWindows])
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXMainWindowAttribute as CFString, &value) == .success, let value {
            AXUIElementPerformAction(value as! AXUIElement, kAXRaiseAction as CFString)
        }
    }

    /// Wait while macOS switches apps and the window stops moving, then press.
    private func waitForFront(tries: Int, previous: CGRect = .null) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [self] in
            let now = frame()
            if (isFront && now == previous) || tries <= 1 {
                if let n = pendingNorm, let p = point(n.x, n.y) { last = p }
                press()
            } else {
                waitForFront(tries: tries - 1, previous: now)
            }
        }
    }

    private func press() {
        pendingDown = false
        guard isFront else {
            print("Click dropped: could not bring the simulator window to the front.")
            return
        }
        isDown = true
        mouse(.leftMouseDown, at: last)
        if releaseAfterDown {
            releaseAfterDown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [self] in
                isDown = false
                mouse(.leftMouseUp, at: last)
            }
        }
    }

    // MARK: Head tracking

    /// Forwards a head pose to simhook inside the simulator (hook/simhook.m).
    private func forward(pose p: [Double], _ q: [Double]) {
        if poseSocket < 0 {
            poseSocket = socket(AF_INET, SOCK_DGRAM, 0)
            poseAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            poseAddress.sin_family = sa_family_t(AF_INET)
            poseAddress.sin_port = settings.posePort.bigEndian
            poseAddress.sin_addr.s_addr = inet_addr("127.0.0.1")
        }
        let packet = (p + q).map { Float($0) }
        packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &poseAddress) { addr in
                addr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = sendto(poseSocket, bytes.baseAddress, bytes.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func handle(_ msg: [String: Any]) {
        guard let type = msg["t"] as? String else { return }
        if type == "pose" {
            if let p = msg["p"] as? [Double], let q = msg["q"] as? [Double], p.count == 3, q.count == 4 { forward(pose: p, q) }
            return
        }
        guard allowed() else { return }
        switch type {
        case "move":
            guard let x = msg["x"] as? Double, let y = msg["y"] as? Double, let p = point(x, y) else { return }
            last = p
            guard isFront else { return }
            mouse(isDown ? .leftMouseDragged : .mouseMoved, at: p)
        case "down":
            if let x = msg["x"] as? Double, let y = msg["y"] as? Double, let p = point(x, y) {
                last = p
                pendingNorm = (x, y)
            }
            guard !isDown, !pendingDown else { return }
            if isFront {
                press()
            } else {
                // First press from the headset brings the simulator forward.
                pendingDown = true
                raise()
                waitForFront(tries: 25)
            }
        case "up":
            if pendingDown { releaseAfterDown = true; return }
            guard isDown else { return }
            isDown = false
            mouse(.leftMouseUp, at: last)
        case "scroll":
            guard isFront else { return }
            let dx = Int32((msg["dx"] as? Double) ?? 0), dy = Int32((msg["dy"] as? Double) ?? 0)
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?
                .post(tap: .cghidEventTap)
        case "key":
            guard isFront else { return }
            guard let code = msg["code"] as? Int, let down = msg["down"] as? Bool else { return }
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else { return }
            var flags = CGEventFlags()
            if msg["shift"] as? Bool == true { flags.insert(.maskShift) }
            if msg["ctrl"] as? Bool == true { flags.insert(.maskControl) }
            if msg["alt"] as? Bool == true { flags.insert(.maskAlternate) }
            if msg["meta"] as? Bool == true { flags.insert(.maskCommand) }
            e.flags = flags
            e.post(tap: .cghidEventTap)
        default:
            break
        }
    }

    /// Never leave the button held if the viewer goes away mid-drag.
    func releaseAll() {
        if isDown {
            isDown = false
            mouse(.leftMouseUp, at: last)
        }
    }
}
