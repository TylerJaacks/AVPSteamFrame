import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Receives side-by-side stereo frames from simhook (hook/simhook.m), which
/// runs inside the simulator. The hook writes each pair into a shared file
/// and announces it with a UDP datagram; this scales and encodes it.
final class FrameFeed {
    private let settings: Settings
    private let queue = DispatchQueue(label: "simcast.feed")
    private var socketFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var watchdog: DispatchSourceTimer?

    private var map: UnsafeMutableRawPointer?
    private var mapLength = 0
    private var sourceSize = (0, 0)
    private var encoder: Encoder?
    private var transfer: VTPixelTransferSession?
    private var scaled: CVPixelBuffer?
    private var poses: [Int64: [Float]] = [:]
    private var lastSequence: UInt32 = .max
    private var running = false

    private let stateLock = NSLock()
    private var _lastFrame = Date.distantPast
    private var _wanted = false

    /// True while the hook is delivering frames.
    var isActive: Bool { stateLock.withLock { Date().timeIntervalSince(_lastFrame) < 1.5 } }
    /// Encoding is skipped while nobody is watching.
    var wanted: Bool {
        get { stateLock.withLock { _wanted } }
        set { stateLock.withLock { _wanted = newValue } }
    }

    var onConfig: ((Int, Int) -> Void)?
    var onFrame: ((Data, Bool, [Float]?) -> Void)?
    var onStopped: (() -> Void)?

    init(settings: Settings) {
        self.settings = settings
    }

    func start() {
        socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = settings.framePort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard socketFD >= 0, bound == 0 else {
            print("Stereo feed unavailable: cannot listen on UDP \(settings.framePort).")
            return
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        src.resume()
        source = src

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.running, !self.isActive else { return }
            self.running = false
            self.encoder = nil
            self.sourceSize = (0, 0)
            print("Stereo feed from the simulator hook stopped.")
            self.onStopped?()
        }
        timer.resume()
        watchdog = timer
    }

    func requestKeyframe() {
        queue.async { self.encoder?.requestKeyframe() }
    }

    /// Reads every waiting datagram and keeps only the newest frame.
    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 64)
        var newest: [UInt8]?
        while true {
            let n = recv(socketFD, &buffer, buffer.count, MSG_DONTWAIT)
            if n < 48 { break }
            newest = Array(buffer[0..<48])
        }
        guard let notice = newest else { return }
        let words = notice.withUnsafeBytes { raw in (0..<5).map { raw.load(fromByteOffset: $0 * 4, as: UInt32.self) } }
        guard words[0] == 0x3146_4353 else { return }
        let pose = notice.withUnsafeBytes { raw in (0..<7).map { raw.load(fromByteOffset: 20 + $0 * 4, as: Float.self) } }
        stateLock.withLock { _lastFrame = Date() }
        handle(sequence: words[1], width: Int(words[2]), height: Int(words[3]), index: Int(words[4]), pose: pose)
    }

    private func handle(sequence: UInt32, width: Int, height: Int, index: Int, pose: [Float]) {
        guard width > 0, height > 0, width <= 8192, height <= 4320, index < 2 else { return }
        if (width, height) != sourceSize, !configure(width: width, height: height) { return }
        guard wanted, let map, let transfer, let scaled, let encoder else { return }

        var wrapped: CVPixelBuffer?
        let frameBytes = width * height * 4
        CVPixelBufferCreateWithBytes(nil, width, height, kCVPixelFormatType_32BGRA,
                                     map + 64 + index * frameBytes, width * 4, nil, nil, nil, &wrapped)
        guard let wrapped, VTPixelTransferSessionTransferImage(transfer, from: wrapped, to: scaled) == noErr else { return }
        let key = Int64(sequence)
        poses[key] = pose
        if poses.count > 32 { poses = poses.filter { $0.key > key - 16 } }
        encoder.encode(scaled, pts: CMTime(value: key, timescale: 60))
    }

    private func configure(width: Int, height: Int) -> Bool {
        if let map { munmap(map, mapLength) }
        map = nil
        let fd = open(settings.framesPath, O_RDONLY)
        guard fd >= 0 else { return false }
        mapLength = 64 + 2 * width * height * 4
        let mapped = mmap(nil, mapLength, PROT_READ, MAP_SHARED, fd, 0)
        close(fd)
        guard mapped != MAP_FAILED else { return false }
        map = mapped

        // Each eye is half the pair. Keep the pair's shape, cap the eye width.
        let eyeWidth = min(width / 2, settings.stereoEyeWidth) & ~1
        let outW = eyeWidth * 2
        let outH = max(2, Int(Double(height) * Double(outW) / Double(width))) & ~1
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, outW, outH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &buffer)
        let sink = onFrame
        guard let session, let buffer,
              let enc = Encoder(width: Int32(outW), height: Int32(outH),
                                bitrate: Int(settings.bitrateMbps * 1_500_000), fps: settings.fps,
                                onFrame: { [weak self] data, isKey, pts in
                                    guard let self else { return }
                                    self.queue.async {
                                        let pose = self.poses.removeValue(forKey: pts.value)
                                        sink?(data, isKey, pose)
                                    }
                                })
        else { return false }
        transfer = session
        scaled = buffer
        encoder = enc
        sourceSize = (width, height)
        running = true
        print("Stereo feed from the simulator hook: \(width)x\(height) pairs, streaming at \(outW)x\(outH)")
        onConfig?(outW, outH)
        return true
    }
}
