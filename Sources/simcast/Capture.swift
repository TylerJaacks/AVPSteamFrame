import CoreMedia
import Foundation
import ScreenCaptureKit

/// Finds the visionOS Simulator window, captures it with ScreenCaptureKit and
/// feeds frames to the encoder. Re-checks once a second so it follows the
/// window when it moves, resizes, closes or reopens.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let settings: Settings
    private let queue = DispatchQueue(label: "simcast.capture")
    private var stream: SCStream?
    private var encoder: Encoder?
    private var windowID: CGWindowID = 0
    private var capturedPointSize: CGSize = .zero
    private var lastBuffer: CVPixelBuffer?
    private var announcedWaiting = false

    private let frameLock = NSLock()
    /// Window frame in global display points (top-left origin), for input mapping.
    /// Read live from the window server, so input still lands correctly while
    /// the window is moving (Stage Manager and Mission Control animate it).
    var windowFrame: CGRect { cropped(fullWindowFrame) }

    /// The whole window, ignoring --crop.
    var fullWindowFrame: CGRect {
        let (id, cached) = frameLock.withLock { (_liveID, _fullFrame) }
        guard id != 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let dict = info.first?[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dict) else { return cached }
        return bounds
    }
    private var _fullFrame: CGRect = .zero
    private var _liveID: CGWindowID = 0
    private var pendingSize: CGSize = .zero

    private(set) var pixelSize: (Int, Int) = (0, 0)
    var onConfig: ((Int, Int) -> Void)?
    var onFrame: ((Data, Bool) -> Void)?

    init(settings: Settings) {
        self.settings = settings
    }

    func candidates(_ content: SCShareableContent) -> [SCWindow] {
        content.windows.filter {
            settings.bundleIDs.contains($0.owningApplication?.bundleIdentifier ?? "")
                && $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 200
        }
    }

    private func pick(_ content: SCShareableContent) -> SCWindow? {
        let all = candidates(content)
        let matching = all.filter { settings.titleFilter.isEmpty || ($0.title ?? "").localizedCaseInsensitiveContains(settings.titleFilter) }
        return (matching.isEmpty ? [] : matching).max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The part of the window that is streamed, after --crop.
    private func cropped(_ f: CGRect) -> CGRect {
        let c = settings.crop
        return CGRect(x: f.minX + f.width * c[0], y: f.minY + f.height * c[1],
                      width: f.width * max(0.05, 1 - c[0] - c[2]), height: f.height * max(0.05, 1 - c[1] - c[3]))
    }

    func run() async {
        while true {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let win = pick(content) {
                    announcedWaiting = false
                    frameLock.withLock { _fullFrame = win.frame; _liveID = win.windowID }
                    // Only follow a new size once it has settled, so a window
                    // that is mid-animation does not restart the stream.
                    let differs = abs(win.frame.width - capturedPointSize.width) > 3
                        || abs(win.frame.height - capturedPointSize.height) > 3
                    let resized = differs && win.frame.size == pendingSize
                    pendingSize = win.frame.size
                    if stream == nil || win.windowID != windowID || resized {
                        try await start(win)
                    }
                } else {
                    if stream != nil { await stop() }
                    if !announcedWaiting {
                        announcedWaiting = true
                        let titles = candidates(content).map { $0.title ?? "(untitled)" }
                        print("Waiting for a simulator window whose title contains \"\(settings.titleFilter)\"."
                            + (titles.isEmpty ? " No Device Hub or Simulator window is open." : " Open windows: \(titles). Select the Apple Vision Pro there, or pass --title."))
                    }
                }
            } catch {
                if !announcedWaiting {
                    announcedWaiting = true
                    print("Cannot read windows: \(error.localizedDescription)")
                    print("Grant Screen Recording to the app running simcast in System Settings > Privacy & Security, then restart it.")
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func stop() async {
        if let stream { try? await stream.stopCapture() }
        stream = nil
        queue.sync { encoder = nil; lastBuffer = nil }
        windowID = 0
        capturedPointSize = .zero
    }

    private func start(_ win: SCWindow) async throws {
        await stop()
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let scale = CGFloat(filter.pointPixelScale)
        let part = cropped(win.frame)
        var w = part.width * scale
        var h = part.height * scale
        let longSide = max(w, h)
        if longSide > CGFloat(settings.maxLongSide) {
            let k = CGFloat(settings.maxLongSide) / longSide
            w *= k; h *= k
        }
        let pw = max(2, Int(w) & ~1), ph = max(2, Int(h) & ~1)

        let config = SCStreamConfiguration()
        config.width = pw
        config.height = ph
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = false
        config.queueDepth = 6
        config.scalesToFit = true
        if settings.crop != [0, 0, 0, 0] {
            config.sourceRect = CGRect(x: part.minX - win.frame.minX, y: part.minY - win.frame.minY,
                                       width: part.width, height: part.height)
        }

        let sink = onFrame
        guard let enc = Encoder(
            width: Int32(pw), height: Int32(ph),
            bitrate: Int(settings.bitrateMbps * 1_000_000), fps: settings.fps,
            onFrame: { data, key, _ in sink?(data, key) })
        else {
            throw NSError(domain: "simcast", code: 1, userInfo: [NSLocalizedDescriptionKey: "H.264 encoder unavailable"])
        }
        queue.sync { encoder = enc }
        pixelSize = (pw, ph)

        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        windowID = win.windowID
        capturedPointSize = win.frame.size
        print("Streaming \"\(win.title ?? "Simulator")\" at \(pw)x\(ph), \(settings.fps) fps")
        onConfig?(pw, ph)
    }

    /// Ask for a keyframe now. The simulator only produces frames when its
    /// picture changes, so the last frame is re-encoded for a viewer that
    /// joins while it is still.
    func requestKeyframe() {
        queue.async { [self] in
            guard let encoder else { return }
            encoder.requestKeyframe()
            if let lastBuffer {
                encoder.encode(lastBuffer, pts: CMClockGetTime(CMClockGetHostTimeClock()))
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let buffer = sb.imageBuffer else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = arr.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete {
            return
        }
        lastBuffer = buffer
        encoder?.encode(buffer, pts: sb.presentationTimeStamp)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("Capture stopped: \(error.localizedDescription)")
        Task { await self.stop() }
    }
}
