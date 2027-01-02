<p align="center">
  <img src="Amberclad/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png?v=6" alt="Amberclad" width="112">
</p>

<h1 align="center">Amberclad</h1>

<p align="center">
  <strong>Native macOS Plex client in Swift 6.</strong><br>
  AetherEngine playback with native HDR and Dolby Vision, watch-state sync, account watchlist, and offline downloads.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2026.4%2B-000000" alt="macOS 26.4+">
  <img src="https://img.shields.io/badge/Swift-6-F05138" alt="Swift 6">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-0A84FF" alt="SwiftUI and AppKit">
  <img src="https://img.shields.io/badge/playback-AetherEngine-34C759" alt="AetherEngine">
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="GPL-3.0">
</p>

Sandboxed, hardened macOS Plex client built with SwiftUI, AppKit, and Swift 6. Auth uses Plex's Ed25519 JWT PIN flow; tokens are stored in the Keychain and sent header-only.

## Features

- **Browse**: Home (Continue Watching + promoted hubs), account **Watchlist** (Plex Discover list matched to the active server, sortable, adjustable poster grid, cached offline read-only), paged/filterable Library grid (including Available Offline), live Search (library results plus Plex's global catalog with watchlist add/remove), media Detail pages with watch toggles, and server Activity (live sessions + per-user history).
- **Persistent player**: Inline, floating mini player, and in-window full-screen stage share one AetherEngine surface without restarting playback. Includes Liquid Glass scrub rail + control capsule, video scrub previews, click-video-to-play/pause, hover tooltips and accent highlights, skip intro/credits, Next Episode, PiP, Now Playing, Reduce Motion, and redacted Playback Info (More menu) / diagnostics export.
- **Native playback**: Originals play via loopback remux or software decode (MKV and modern codecs). Native HDR10/HLG and Dolby Vision P5/P8.1/P8.4; P7 plays as P8.1 (MEL lossless, FEL dropped). Plex never transcodes DV video.
- **Audio & subtitles**: E-AC-3 JOC/Atmos copy, TrueHD/DTS bridging and decode, PGS/ASS subtitles, and adjustable overlay styling.
- **Dynamic Theater** *(optional, off by default)*: Collapses the window's bottom edge to the inline video as soon as playback starts; restores on exit, toggle-off, quit, or relaunch. Once shrunk, window resizing preserves the video aspect ratio like QuickTime Player (toggle Aspect Ratio Lock in the player chrome); the pre-shrink size is protected across quit and crash.
- **Watch-state sync**: Durable SQLite outbox with reconciliation and an exactly-once completion invariant. Offline writes flush on reconnect. State is scoped per server and user and wiped on sign-out.
- **Offline downloads**: Range-resuming original downloads with part-key re-resolution, `.part` resume, size/SHA-256 verification, and security-scoped custom folder bookmarks. Optional Compatible downloads (`/downloadQueue`, Beta, default off) block DV P5 before any request. Completed files play through the same offline AetherEngine path.
- **Profiles**: Switch between Plex Home profiles from the sidebar avatar (PIN prompt when Plex requires one), with synced Plex profile pictures and isolated per-profile library, sync, and download state.
- **Auto-updates**: Sparkle checks a signed EdDSA appcast on GitHub daily, with Check for Updates… and an automatic-check toggle in Settings.

## Keyboard shortcuts

| Keys | Action |
| --- | --- |
| `Space` / `K` / `P` / `⌘P` | Play or pause |
| `←` / `→` | Seek ±5 s |
| `J` / `L` | Seek ±10 s |
| `⇧S` | Skip intro or credits |
| `C` / `A` | Cycle subtitle / audio track |
| `N` | Next episode |
| `I` | Toggle mini player |
| `F` / `⇧⌘F` | Native full screen / stage full screen |
| `⇧⌘P` | Picture in Picture |
| `⌘I` | Playback Info |
| `⌘.` | Stop playback |
| `Esc` | Cascade exit (stage → native full screen → return / minimize) |
| `⌘[` / `⌘]` / `⇧⌘H` | Back / forward / Home |

## Build and run

Requires macOS 26.4+ (Apple silicon), Xcode 27+ (Swift 6.4), [AetherEngine](https://github.com/superuser404notfound/AetherEngine) 7.86.0+ and [Sparkle](https://sparkle-project.org) 2.11.1 (via SPM), and [XcodeGen](https://github.com/yonaskolb/XcodeGen) when changing `project.yml`.

```bash
open Amberclad.xcodeproj

# CLI build
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID build

# Unit tests
cd Packages/AmbercladCore && swift test

# Regenerate Xcode project after adding/removing files
xcodegen generate
```

For a scrubbed checkout, pass your local Apple Development team ID on the command line (replace `YOUR_TEAM_ID` above). Do not commit a real team identifier to `project.yml`.

## Architecture

| Path | Purpose |
| --- | --- |
| `Amberclad/` | App target: `Views/` (incl. `Views/Player/`), `Playback/` (AetherEngine host, presentation, Dynamic Theater, gates), `Sync/`, `Downloads/`, `Watchlist/`, and `AppState` |
| `Packages/AmbercladCore/Sources/PlexKit/` | Auth, cloud/server clients, typed models, session cache, Keychain vault, activity, watchlist, Discover catalog search, and `/downloadQueue` |
| `Packages/AmbercladCore/Sources/PlaybackKit/` | Playback planner, presentation state machine, Dynamic Theater core, scrubber/skip/PiP models |
| `Packages/AmbercladCore/Sources/SyncKit/` | Durable outbox, reconciler, explicit intents, and exactly-once completion tracker |
| `Packages/AmbercladCore/Sources/DownloadsKit/` | Range-resume download engine, Compatible queue lifecycle, integrity, and storage policies |
| `Packages/AmbercladCore/Sources/AmbercladStore/` | SQLite schema (v3), migrations, and stores for sync, history, downloads, and the watchlist cache |
| `Packages/AmbercladCore/Tests/` | 832 unit tests across all six core modules |
| `Tools/` | Diagnostic probes (`AmberProbe`, `PlaybackProbe`), DV fixture verification script, and `update-appcast.sh` |
| `docs/` | Phase notes, smoke matrices, and sanitized API fixtures |

## Limitations

- Apple silicon, macOS 26.4+ only.
- Plex HLS conversion (experimental) and Compatible downloads (Beta) are off by default; DV is never transcoded via HLS, and DV P5 is blocked from Compatible downloads.
- Skip intro/credits require Plex Pass and server-side markers.
- Codec, HDR/DV, and PiP support depend on AetherEngine, macOS, and display hardware.
- App-target lifecycle coordination has no standalone XCTest target; core logic is unit-tested, while app-layer behavior requires manual smoke verification.

## License

- Powered by [AetherEngine](https://github.com/superuser404notfound/AetherEngine) (LGPL-3.0 with App Store/DRM exception), FFmpeg (LGPL), libdovi (MIT), and [Sparkle](https://sparkle-project.org) (MIT).
- Plex is a trademark of Plex, Inc. Not affiliated with or endorsed by Plex or Dolby.
- Released under [GPL-3.0](LICENSE).
