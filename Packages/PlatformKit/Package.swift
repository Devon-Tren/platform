// swift-tools-version: 6.0
import PackageDescription

// Shared by the macOS app, the engine and the iOS remote: models, the command/event
// protocol, and the pure validators (SPEC §3, §4).
let package = Package(
    name: "PlatformKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "PlatformKit", targets: ["PlatformKit"])
    ],
    targets: [
        .target(name: "PlatformKit"),
        .testTarget(name: "PlatformKitTests", dependencies: ["PlatformKit"]),
    ]
)
