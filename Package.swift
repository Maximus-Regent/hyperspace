// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Hyperspace",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "CDockSwipe",
            path: "Sources/CDockSwipe"
        ),
        .executableTarget(
            name: "Hyperspace",
            dependencies: ["CDockSwipe"],
            path: "Sources/Hyperspace"
        ),
    ]
)
