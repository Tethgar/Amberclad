// swift-tools-version: 6.0
import PackageDescription

// AmbercladCore — the testable, UI-free core of Amberclad (PLAN.md §3.1).
// PlexKit/PlaybackKit/SyncKit/DownloadsKit are Foundation-only so the domain
// stays portable and unit tests stay fast. AmbercladStore is the only target
// that links SQLite3 (system library, no third-party dependencies); it
// implements the SyncStore protocol from SyncKit and the DownloadsStore
// protocol from DownloadsKit. AetherEngine lives only in the app target
// (`PlaybackHost`); no engine type ever crosses into the core.
let package = Package(
    name: "AmbercladCore",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "PlexKit", targets: ["PlexKit"]),
        .library(name: "PlaybackKit", targets: ["PlaybackKit"]),
        .library(name: "SyncKit", targets: ["SyncKit"]),
        .library(name: "DownloadsKit", targets: ["DownloadsKit"]),
        .library(name: "AmbercladStore", targets: ["AmbercladStore"]),
        .library(name: "ArtworkCacheKit", targets: ["ArtworkCacheKit"]),
    ],
    targets: [
        .target(name: "PlexKit"),
        .target(name: "PlaybackKit", dependencies: ["PlexKit"]),
        .target(name: "SyncKit", dependencies: ["PlexKit", "PlaybackKit"]),
        .target(name: "DownloadsKit", dependencies: ["PlexKit"]),
        .target(name: "ArtworkCacheKit"),
        .target(name: "AmbercladStore", dependencies: ["SyncKit", "PlexKit", "DownloadsKit"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "PlexKitTests", dependencies: ["PlexKit"]),
        .testTarget(name: "PlaybackKitTests", dependencies: ["PlaybackKit", "PlexKit"]),
        .testTarget(name: "SyncKitTests", dependencies: ["SyncKit", "PlexKit"]),
        .testTarget(name: "DownloadsKitTests", dependencies: ["DownloadsKit", "PlexKit"]),
        .testTarget(name: "ArtworkCacheKitTests", dependencies: ["ArtworkCacheKit"]),
        .testTarget(name: "AmbercladStoreTests", dependencies: ["AmbercladStore", "SyncKit", "PlexKit", "DownloadsKit"]),
    ]
)
