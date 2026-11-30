// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "simcast",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "simcast",
            path: "Sources/simcast",
            resources: [.copy("web")]
        )
    ]
)
