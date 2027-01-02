// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AmberProbe",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "amberprobe", targets: ["AmberProbe"]),
    ],
    dependencies: [
        // The shipping PlexKit clients: `provider-decode` runs the real
        // watchlist/search decoders against the live Discover provider.
        // Relative path — stays inside the repo.
        .package(path: "../../Packages/AmbercladCore"),
    ],
    targets: [
        .executableTarget(
            name: "AmberProbe",
            // Explicit .product form required: Swift 6.4.4 SwiftPM rejects the
            // bare-string cross-package reference ("product 'PlexKit' … not
            // found") despite the valid path dependency.
            dependencies: [.product(name: "PlexKit", package: "AmbercladCore")],
            path: "Sources/AmberProbe"
        ),
        .testTarget(
            name: "AmberProbeTests",
            dependencies: ["AmberProbe"],
            path: "Tests/AmberProbeTests"
        ),
    ]
)
