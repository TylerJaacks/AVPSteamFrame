import CoreGraphics
import Foundation

/// Everything that can be set from the command line, with its default.
struct Settings {
    // MARK: Serving

    /// The viewer page is served on this port and the stream on the next one.
    var httpPort: UInt16 = 8765

    // MARK: Window capture

    /// The simulator window's title must contain this.
    var titleFilter = "Vision"
    /// Apps whose windows are considered. Xcode 27 shows simulators in Device
    /// Hub; older Xcodes use Simulator.app.
    var bundleIDs = ["com.apple.dt.Devices", "com.apple.iphonesimulator"]
    /// Fractions of the window to trim from the left, top, right and bottom.
    var crop: [CGFloat] = [0, 0, 0, 0]
    /// Longest side of the captured stream in pixels.
    var maxLongSide = 1920

    // MARK: Video

    var fps = 60
    var bitrateMbps = 16.0

    // MARK: Simulator hook (hook/simhook.m)

    /// UDP port simhook listens on inside the simulator for head poses.
    var posePort: UInt16 = 8767
    /// UDP port simcast listens on for stereo frames announced by simhook.
    var framePort: UInt16 = 8768
    /// Shared file simhook writes stereo frames into.
    var framesPath = "/tmp/simcast-frames.bin"
    /// Widest each eye is streamed at; the hook's pairs are scaled down to fit.
    var stereoEyeWidth = 1440

    // MARK: Modes

    /// List candidate windows and exit instead of streaming.
    var listOnly = false

    static let usage = """
    simcast: stream the visionOS Simulator to a headset browser.

    Usage: simcast [options]

    Serving
      --port N          page on N, stream on N+1 (default 8765)

    Window capture (used when the simulator hook is not loaded, and for clicks)
      --title S         window title must contain S (default "Vision")
      --crop L,T,R,B    trim these fractions of the window from each side,
                        e.g. 0.235,0.25,0.22,0.24 for the simulator viewport
      --max N           longest side of the stream in pixels (default 1920)
      --list            list candidate windows and exit

    Video
      --fps N           frame rate (default 60)
      --mbps N          bitrate in megabits per second (default 16)

    Simulator hook (stereo and head tracking, see hook/)
      --eye-width N     widest each eye is streamed at (default 1440)
      --pose-port N     UDP port the hook listens on for head poses (default 8767)
      --frame-port N    UDP port simcast listens on for stereo frames (default 8768)
    """

    /// Reads the command line. Prints usage and exits on `--help` or a bad option.
    static func fromCommandLine() -> Settings {
        var settings = Settings()
        var args = Array(CommandLine.arguments.dropFirst())

        func fail(_ message: String) -> Never {
            print(message)
            print("Run simcast --help for the options.")
            exit(2)
        }
        func text(_ flag: String) -> String {
            guard !args.isEmpty else { fail("\(flag) needs a value.") }
            return args.removeFirst()
        }
        func number<T: LosslessStringConvertible>(_ flag: String) -> T {
            let raw = text(flag)
            guard let value = T(raw) else { fail("\(flag) needs a number, not \"\(raw)\".") }
            return value
        }

        while !args.isEmpty {
            let flag = args.removeFirst()
            switch flag {
            case "--port": settings.httpPort = number(flag)
            case "--title": settings.titleFilter = text(flag)
            case "--bundle": settings.bundleIDs = [text(flag)]
            case "--max": settings.maxLongSide = number(flag)
            case "--fps": settings.fps = number(flag)
            case "--mbps": settings.bitrateMbps = number(flag)
            case "--eye-width": settings.stereoEyeWidth = number(flag)
            case "--pose-port": settings.posePort = number(flag)
            case "--frame-port": settings.framePort = number(flag)
            case "--list": settings.listOnly = true
            case "--crop":
                let parts = text(flag).split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
                guard parts.count == 4, parts.allSatisfy({ $0 >= 0 && $0 < 1 }), parts[0] + parts[2] < 1, parts[1] + parts[3] < 1 else {
                    fail("--crop needs left,top,right,bottom as fractions of the window, e.g. 0.235,0.25,0.22,0.24.")
                }
                settings.crop = parts
            case "--help", "-h":
                print(usage)
                exit(0)
            default:
                fail("Unknown option \(flag).")
            }
        }
        return settings
    }
}
