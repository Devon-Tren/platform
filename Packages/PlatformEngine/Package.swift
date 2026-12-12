// swift-tools-version: 6.0
import PackageDescription

// macOS only: everything that spawns processes, touches git, or writes the ledger (SPEC §2).
let package = Package(
    name: "PlatformEngine",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PlatformEngine", targets: ["PlatformEngine"])
    ],
    dependencies: [
        .package(path: "../PlatformKit")
    ],
    targets: [
        .target(name: "PlatformEngine", dependencies: ["PlatformKit"]),
        .testTarget(
            name: "PlatformEngineTests",
            dependencies: ["PlatformEngine", "PlatformKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
