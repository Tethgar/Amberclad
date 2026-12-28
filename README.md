<p align="center">
  <img src="Amberclad/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" alt="Amberclad" width="112">
</p>

<h1 align="center">Amberclad</h1>

<p align="center">
  <strong>A native macOS Plex client, written in Swift 6.</strong><br>
  AetherEngine playback with native HDR and Dolby Vision, a Liquid Glass interface, watch-state sync and offline downloads.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2026.4%2B-000000" alt="macOS 26.4+">
  <img src="https://img.shields.io/badge/Swift-6-F05138" alt="Swift 6">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-0A84FF" alt="SwiftUI and AppKit">
  <img src="https://img.shields.io/badge/playback-AetherEngine-34C759" alt="AetherEngine">
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="GPL-3.0">
</p>

Amberclad is a native macOS Plex client built with SwiftUI, AppKit and Swift 6. Sign in with your Plex account, browse your server's libraries, and play media through one persistent AetherEngine surface with native HDR and Dolby Vision. Watch state syncs through a durable SQLite outbox, and movies and episodes can be downloaded for offline playback.

The app is sandboxed and hardened. Plex tokens travel header-only and are stored in the macOS Keychain.

---

## What it does

### Browse
- **Home**: Continue Watching cards and your server's promoted shelves, with pull to refresh.
- **Library**: adaptive poster grid with container paging, sorting, unwatched filtering and an Available Offline filter.
- **Search**: live debounced search across movies, shows and episodes.
- **Detail pages**: artwork, metadata, technical details, credits, season and episode selector, and Mark Watched/Unwatched for movies, shows, seasons and episodes.
- **Activity**: live Watching now sessions and per-user Recently watched, with initials chips and Load more.
- **Downloads**: active and completed transfers, pause/resume/cancel/retry, storage summary, Play and Reveal in Finder for completed files, and Clear finished.

### Playback
- **One persistent player**: inline, floating mini player and in-window full-screen stage share a single AetherEngine surface without restarting playback. Supports pull-to-minimize, scroll restore, hover chrome, an Esc cascade, PiP, macOS Now Playing and Reduce Motion.
- **Original files**: Plex originals play through AetherEngine via loopback remux or software decode, including MKV and modern codecs. Plex HLS conversion is an experimental opt-in and is never used for Dolby Vision.
- **HDR and Dolby Vision**: native HDR10/HLG and Dolby Vision Profiles 5, 8.1 and 8.4; dual-layer Profile 7 plays as 8.1 with MEL lossless and the FEL residual dropped. Plex never transcodes Dolby Vision video.
- **Audio and subtitles**: E-AC-3 JOC/Atmos copy, TrueHD/DTS bridging and decoding, PGS/ASS subtitle support, audio and subtitle track menus, and adjustable overlay subtitle size and background.
- **On-screen controls**: scrubber, skip intro and skip credits, Next Episode, version switching, keyboard shortcuts and a Playback menu.
- **Playback Info**: presentation advisories, plan and engine details, fallback info and Copy Diagnostics with no tokens, headers or credentials.
- **Failure recovery**: Try Again, Switch Version or Lower Quality on the failure card.
- **Dynamic Theater** (optional, off by default): collapses the window's bottom edge to the inline video after a 2-second dwell over the video or outside the window. The collapsed window ignores the pointer and restores when leaving inline playback, turning the toggle off, or relaunching.

### Watch-state sync
- **Exactly-once watch state**: progress, completion and explicit mark watched/unwatched writes go through a durable SQLite outbox and reconciler, so each playback completes at most once.
- **Offline queue**: watch-state writes made without a server connection flush automatically on reconnect.
- **Sync status**: a Settings card shows pending items and last errors with Retry, Discard, Refresh now, Clear local history and Reset sync database. Plex remains authoritative.
- **Scoped and private**: state is isolated per Plex server and user; signing out wipes that scope's local data.

### Offline downloads
- **Original downloads**: authenticated Range-resuming downloads with part-key re-resolution, `.part` resume truth, size and SHA-256 validation, crash recovery and configurable concurrency.
- **Compatible downloads** (Beta, default off): server-transcoded copies through `/downloadQueue`, with server status polling and Dolby Vision Profile 5 blocked before any request.
- **Offline playback**: completed downloads play through the same AetherEngine path without a server connection; watch state queues locally and syncs later.
- **Storage**: choose the app container or a custom folder via security-scoped bookmark; pause, resume, retry, cancel, remove, verify and clear finished downloads.

### Settings and macOS integration
- **Account**: Plex sign-in with the Ed25519 JWT PIN flow, server picker, account and Plex Home summary, and Sign Out.
- **Appearance**: color scheme, accent color and icons-only sidebar.
- **Playback**: original-only or experimental Plex HLS source selection, Dynamic Theater, subtitle size and background, skip intro and skip credits policies.
- **Downloads**: download location, storage usage, default variant and the Compatible toggle.
- **About**: version, bundle identifier and platform details.

---

## Keyboard shortcuts

| Keys | Action |
| --- | --- |
| `Space` / `K` / `P` | Play or pause |
| `←` / `→` | Seek 5 seconds |
| `J` / `L` | Seek 10 seconds |
| `⇧S` | Skip active intro or credits marker |
| `C` | Cycle subtitle track |
| `A` | Cycle audio track |
| `N` | Next episode |
| `I` | Minimize or restore the mini player |
| `F` | Toggle native window full screen |
| `Esc` | Exit stage full screen, native full screen or return / minimize |
| `⇧⌘F` | Toggle in-window full-screen stage |
| `⌘P` | Play or pause |
| `⇧⌘P` | Picture in Picture |
| `⌘I` | Playback Info |
| `⌘.` | Stop playback |
| `⌘[` / `⌘]` | Back / forward |
| `⇧⌘H` | Home |

---

## Build and run

Requirements:

- macOS 26.4 or newer on Apple silicon
- Xcode 27 or newer (developed with Xcode 27.3 and Swift 6.4)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) when regenerating the project
- [AetherEngine](https://github.com/superuser404notfound/AetherEngine) 7.86.0 or newer, fetched via Swift Package Manager

The generated `Amberclad.xcodeproj` is included in the repository, so you can open it directly:

```bash
open Amberclad.xcodeproj
```

Or build from the command line:

```bash
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad \
  -configuration Debug -destination 'platform=macOS,arch=arm64' build
```

Run the unit tests:

```bash
cd Packages/AmbercladCore && swift test
```

`project.yml` describes the project. After adding or removing source files, regenerate the Xcode project:

```bash
xcodegen generate
```

The app is sandboxed with an app-container download folder default and user-selected read/write access for custom folders. `project.yml` signs Debug builds with the local Apple Development team; set `DEVELOPMENT_TEAM` to your own team when building elsewhere.

---

## Architecture

| Path | Purpose |
| --- | --- |
| `Amberclad/` | App target: SwiftUI screens, AppKit window and presentation plumbing, menu commands and app state |
| `Amberclad/Playback/` | Persistent AetherEngine host, playback coordinator, presentation controller, Dynamic Theater window controller, gates and diagnostics |
| `Amberclad/Views/` | Home, Library, Detail, Search, Activity, Downloads, Settings and shell views; player page, chrome, scrubber, skip pills and playback info/failure views under `Views/Player/` |
| `Amberclad/Sync/`, `Amberclad/Downloads/` | App-facing sync status and coordinator, downloads coordinator, download location store and download queue adapter |
| `Packages/AmbercladCore/Sources/PlexKit/` | Plex auth, cloud and server clients, typed models, session cache, Keychain token vault, activity and `/downloadQueue` clients |
| `Packages/AmbercladCore/Sources/PlaybackKit/` | Pure playback planner, media facts, presentation state machine, Dynamic Theater core, scrubber, skip, keyboard, subtitle and PiP-stop models |
| `Packages/AmbercladCore/Sources/SyncKit/` | Durable outbox, reconciler, explicit intents, watch-state mirror and exactly-once completion tracker |
| `Packages/AmbercladCore/Sources/DownloadsKit/` | Range-resuming download engine, Compatible queue lifecycle, integrity, paths, storage and queue policies |
| `Packages/AmbercladCore/Sources/AmbercladStore/` | SQLite schema, migrations and stores for sync, history and downloads (schema v2) |
| `Packages/AmbercladCore/Tests/` | 671 unit tests covering PlexKit, PlaybackKit, SyncKit, DownloadsKit and AmbercladStore |
| `Tools/` | Diagnostic probes and verification scripts (`AmberProbe`, `PlaybackProbe`, DV fixture gate) |
| `docs/` | Implementation notes, smoke matrices and sanitized API fixtures |

---

## Scope and limitations

- macOS 26.4+ on Apple silicon only.
- In-app Plex Home user switching is not implemented; Plex Home users are listed in Settings and used for Activity attribution.
- Plex HLS conversion is experimental and off by default; it is never used for Dolby Vision.
- Skip intro and skip credits require Plex Pass and marker data from the server.
- Compatible downloads are Beta and off by default; Dolby Vision Profile 5 items are never offered for them.
- Playback of some formats depends on AetherEngine and macOS codec support; hardware-dependent paths such as Dolby Vision and picture-in-picture require supported Macs and displays.

---

## Credits and license

- [AetherEngine](https://github.com/superuser404notfound/AetherEngine) powers playback under LGPL-3.0 with an App Store/DRM exception; it uses FFmpeg (LGPL) and libdovi (MIT).
- Plex is a trademark of Plex, Inc. Amberclad is not affiliated with or endorsed by Plex or Dolby.

Amberclad is open source under the [GPL-3.0 License](LICENSE).
