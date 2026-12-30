// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "moonwalk",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/stasel/WebRTC.git", exact: "159.0.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.2"),
    ],
    targets: [
        .target(name: "MoonwalkClient", dependencies: [.product(name: "WebRTC", package: "WebRTC"), .product(name: "Sparkle", package: "Sparkle")]),
        .executableTarget(name: "moonwalk", dependencies: ["MoonwalkClient"]),
        .testTarget(name: "MoonwalkClientTests", dependencies: ["MoonwalkClient"]),
    ]
)
