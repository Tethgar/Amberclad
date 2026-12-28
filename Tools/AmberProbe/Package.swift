// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AmberProbe",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "amberprobe", targets: ["AmberProbe"]),
    ],
    targets: [
        .executableTarget(
            name: "AmberProbe",
            path: "Sources/AmberProbe"
        ),
    ]
)
