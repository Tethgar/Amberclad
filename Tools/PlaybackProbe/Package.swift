// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PlaybackProbe",
    platforms: [.macOS("26.4")],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/AetherEngine", from: "7.86.0"),
    ],
    targets: [
        .executableTarget(
            name: "PlaybackProbe",
            dependencies: [
                .product(name: "AetherEngine", package: "AetherEngine"),
            ],
            path: "Sources/PlaybackProbe"
        ),
        .testTarget(
            name: "PlaybackProbeTests",
            dependencies: ["PlaybackProbe"],
            path: "Tests/PlaybackProbeTests"
        ),
    ]
)
