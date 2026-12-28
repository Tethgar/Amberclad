# SwifTube Analysis

**Analyzed source:** SwifTube 2.2.0, commit `fe9035d646a7e522f4c2a73d1aace49149d30a4a` (2026-12-24), MIT License. This is a source-level analysis of the real local project, not only its README.

> **Name disambiguation (checked 2026-12-24).** There is a different, closed-source *iOS* app styled "SwiftTube" (`https://swifttube.guillevc.dev`, feedback repo `https://github.com/guillevc/swifttube`; iOS 26.2+, Jellyfin/Tube Archivist YouTube library, TestFlight, open Plex-support request in its issue tracker). It is **not** the subject of this analysis. The local macOS **SwifTube 2.2.0** repository (Tethgar/SwifTube) is used because it matches the spelling in the request, exists in this workspace's sibling folder, and is the project whose "multi-tabbed browsing" (browser-style tabs) is an explicit feature. If the iOS closed-source app was intended instead, the mapping changes substantially. A useful data point from that app's public materials: its v0.2.0 offers a VLC-based default player with an opt-in native AVPlayer mode — independent precedent for Amberclad's "native player first, fallback engine if proven necessary" approach.

## 1. What SwifTube Is

SwifTube is a native macOS 15+ YouTube client written in Swift 6 with SwiftUI, AppKit, and AVFoundation. It has no third-party Swift package dependencies. Video plays through `AVPlayer` using YouTube HLS manifests, images are decoded and cached in-process, and local personal data lives in SQLite. A Safari Web Extension routes YouTube links into the app.

Its README's one-line positioning is the clearest statement of its philosophy:

> "A native macOS YouTube client, written in Swift 6. AVFoundation playback, a Liquid Glass interface, browser-style tabs and a floating mini player — no Electron."

It is local-first and anonymous by default. Signing in with Google is optional and adds personal feeds, subscriptions, likes, playlists, watch-history import, and watch-state reporting. The only web view is for optional browser sign-in.

### Codebase shape (measured)

| Area | Files / size | Notes |
| --- | --- | --- |
| App target | 46 Swift files, ~31,200 lines, ~1.6 MB source | Excludes tests and Safari extension |
| Tests | 1 Swift file, ~4,395 lines, 151 `@Test` cases | Swift Testing; mostly pure logic, layout math, parsers and model tests |
| Largest files | `PlayerController.swift` 2,312; `WatchView.swift` 2,119; `PlayerSurface.swift` 1,562; `PlayerPresentationCoordinator.swift` 1,386; `AppState.swift` 1,369; `SwifTubeApp.swift` 1,448; `SettingsView.swift` 1,109; `AccountManager.swift` 1,115; `StreamResolver.swift` 1,082; `LibraryViews.swift` 1,058 | Powerful but monolithic in the player and watch screen |
| Project generation | `project.yml` + generated `SwifTube.xcodeproj` | XcodeGen; Xcode 27.3 / Swift 6 language mode; `SWIFT_STRICT_CONCURRENCY: minimal` |
| Platform | macOS 15.0+ | Liquid Glass APIs gated on macOS 26+ with opaque fallback below |
| Entitlements | App Sandbox **off**, network client on | Credentials stored under Application Support, not Keychain |

Screenshots in `docs/swiftube/` show the visual system: an 80 pt icon rail, floating category pills, a four-column thumbnail grid, a Watch page with video left and "Up Next" right, a two-pane Settings screen, and borderless player chrome.

## 2. Design Philosophy

Seven principles are visible across the implementation:

1. **Content first, chrome last.** The title bar is hidden. On Home, the top area is empty until the pointer enters the top band. Chrome appears on hover and recedes during playback. Page backgrounds are plain white or true black; artwork supplies the color.
2. **One persistent player.** There is exactly one `AVPlayerLayer` for the window, hosted inline on the Watch page, morphing into a floating mini player, and expanding into a full-screen stage. The player surface is moved between portal views instead of being recreated, so playback, HDR, and audio never restart during presentation changes.
3. **Local-first and private by default.** The app is fully usable signed out. Local subscriptions, history, playlists, search history, and downloads live on the Mac. Sign-in is additive, not a gate.
4. **Rich but quiet.** Dense metadata is set at 12–14.5 pt and kept to two muted secondary lines. Primary actions are pills; destructive and secondary actions stay in overflow menus. Advanced controls exist without occupying the default surface.
5. **Native platform behavior.** SwiftUI for layout, AppKit where SwiftUI is insufficient (window chrome, event monitors, layer hosting, PiP), `AVPlayer`, `MPNowPlayingInfoCenter`, `AVPictureInPictureController`, system menus, trackpad back/forward, native full-screen, system Reduce Motion, and URL schemes.
6. **Physical, measured motion.** Transitions are driven by measured source/target geometry and spring solvers, not opacity swaps. Layout constants and geometry math are extracted into pure, testable types.
7. **Power-user depth.** Keyboard shortcuts, menu bar commands, middle-click and ⌘-click, right-click popovers, custom accent colors, icon-only sidebar with hover labels, settings for nearly every behavior, and a native Search menu.

## 3. Visual System

### Color and materials (`SwifTube/App/Theme.swift`)

- **Themes:** Dark, Light, System. Dark is true black (`#000000`) for surfaces, with `#1C1C21` elevated controls, `#26262B` borders, and translucent white hairlines.
- **Accent:** default blue `#3B82F6`; seven options (Stream Red `#FF1744`, Pink, Purple, Blue, Teal, Green, Amber).
- **Text:** primary is near-white/near-black; secondary is zinc-400/600; tertiary is muted. Metadata uses 12–13 pt.
- **Surfaces:** `cardSurface` = background fill + continuous 14 pt corner radius + 1 pt hairline border.
- **Glass:** a custom `glassSurface` modifier uses Liquid Glass (`.glassEffect`, tinted, optionally interactive, inside `GlassEffectContainer`) on macOS 26+, with explicit fill/stroke/shadow fallbacks on older systems.
- **Selection:** selected sidebar rows and chips use neutral glass tint with accent-colored icon/text, rather than a solid accent fill.

### Typography and spacing

| Role | Size / weight | Evidence |
| --- | --- | --- |
| Page title | 26 pt heavy | `PageHeader`, `SettingsView` uses 25 pt heavy |
| Card title | 14.5 pt semibold, 2 lines reserved | `VideoCard` |
| Metadata | 12 pt regular, secondary; `·` separators | `MetadataLine` |
| Chips | 13 pt semibold, capsule, 14×8 padding | `ChipButton` |
| Sidebar rows | 13.5 pt medium/semibold, 40 pt icon buttons in icon mode | `SidebarView` |
| Settings rows | 13.5 pt semibold title, 12 pt secondary subtitle | `SettingsView` |
| Horizontal content inset | 26 pt | Home, History, Playlists, Downloads |
| Grid | Minimum 240 pt 16:9 columns, 22 pt column spacing, 26 pt row spacing | `VideoGrid` |
| Home section spacing | 20 pt | `HomeView` |

### Layout and chrome

- **Sidebar:** icons-only by default (80 pt wide, 40 pt buttons, columns aligned under the traffic light); expanded mode is 204 pt. Selected rows are glass capsules; icon-only rows show sliding hover labels. Section labels ("You", "Explore") appear only when expanded. Settings is pinned to the bottom.
- **Top chrome:** minimal title bar, content extends under it. The browser tab strip is revealed by hovering the top band; single-tab bubbles are hidden. Search is a compact glass control in the top strip or focused with `⌘F`.
- **Home:** horizontally scrolling chip bar with soft edge fades; an inline pull-to-refresh pill whose width stays stable across Pull/Release/Refreshing states; adaptive grid; hover scale 1.012 plus centered play button; duration badge and accent progress bar over thumbnails.
- **Cards:** thumbnail (11 pt radius) → avatar + title/channel/metadata + overflow menu; all actions have context menus.
- **Soft scroll edges:** horizontal and vertical scroll views fade content at edges using mask gradients driven by `onScrollGeometryChange`.
- **Screens:** Home/Explore, Search results, Subscriptions, History, Playlists, Downloads, Channel, Remote/Local Playlist, Watch, Settings, Account sheets.

## 4. Navigation and Feature Inventory

### Navigation model

- `Route` enum: `.home`, `.explore(category)`, `.shorts`, `.subscriptions`, `.history`, `.playlists`, `.localPlaylist(id)`, `.downloads`, `.settings(section)`, `.watch(videoID, playlistID, start)`, `.channel(id)`, `.remotePlaylist(id)`, `.search(query)`.
- `BrowserTab` holds `path: [Route]`, `forwardStack`, and a cached title. Each tab has independent history and scroll memory; settings, sidebar, and a single player are shared. **This is the multi-tab browsing layer the Amberclad plan excludes.**
- Sidebar auto-collapses when entering a Watch route and restores when leaving, unless the user manually changed it.
- Watch routes can stack (Watch → related Watch); the mini-player landing route skips trailing Watch/Shorts routes while preserving Forward history.
- Settings has its own two-pane navigation: 218 pt left section list + 840 pt max-width form of grouped cards.

### Home and content discovery

- Chips: All + Explore categories (Music, Gaming, News, Sports, Live, Fashion & Beauty, Learning, etc.). Signed-in Home is YouTube's home feed; signed-out with local subscriptions, All becomes the subscription feed.
- Infinite continuation with end-of-feed footer; content filters (hide Shorts, live, upcoming, members-only, watched, view counts, comments; blocked keywords).
- Explore feed pages reuse the same grid.

### Search

- Live suggestions, recent searches, pasted YouTube URLs (videos, Shorts, channels, playlists), kind chips (All, Videos, Channels, Playlists, Movies), full filter popover (sort, upload date, duration, HD, subtitles, CC, live, 4K, HDR).
- Search results use horizontal rows: 260 pt thumbnail + title, metadata, channel/avatar, two-line snippet, overflow menu.
- A native menu-bar Search menu exposes recent searches and live suggestions.

### Watch page

- Wide layout: 16:9 player + details column on the left; "Up Next" sidebar on the right (370 pt in theater, 360 pt regular, 220 pt compact; narrow layout below 900 pt stacks sections).
- Details: title, DeArrow/original attribution, stats, channel row + Subscribe, action pills (Save, Share, Download, theater dimming eye), expandable description card, chapters, comments, Up Next.
- Player is always the same persistent surface; page content can fade to black in theater mode (1.6 s fade, 0.22 s reveal); Dynamic Theater Mode shrinks a windowed app's bottom edge to the video viewport after pointer idle and re-expands on hover.
- Theaters: windowed wide layout and full-screen overlay stage; pinch gestures and `T` toggle; fullscreen overlay `F`.

### Shorts, channels, playlists

- Shorts: 9:16 vertical sequence player with looping, scrubber, ±10 s, PiP, mute, arrows/drag, save/share/download, "Watch in regular player".
- Channel page: banner, avatar, handle, counts, expandable description, every YouTube tab, sort chips, local Subscribe.
- Playlists: remote and local, Play All, copy link, infinite loading, create/rename/delete local playlists, Save-to-Playlist sheet from any video.
- Comments: Top/Newest, infinite pages, pinned/creator/hearted, attachments, replies.

### Library and personal data

- Local subscriptions from RSS; History grouped Today / Yesterday / This week / Earlier with progress bars and resume; Favorites, Watch Later, custom playlists; search history; downloads with a persistent completed list.
- SQLite schema: subscriptions, history, playlists, playlist_items, search_history, downloads, kv, seen_shorts (WAL mode, `synchronous=NORMAL`).
- Settings are a single JSON blob in `UserDefaults` with tolerant decode that fills missing keys from defaults.

### Settings

Sections: General (account, language, region, tabs behavior, downloads folder/quality), Appearance (theme, seven accents, branding, icon, start page, sidebar), Player (quality, HDR, autoplay, resume, auto-PiP, speed, volume, theater darkness, dynamic theater), SponsorBlock & DeArrow, Content Filters, Downloads, About. Reusable rows: toggle, picker, text field, card headers, notes.

### Keyboard, menus, URL scheme, extension

- Playback keys: Space/K, ←/→, J/L, ↑/↓, `,`/`.`, 0–9, `-`/`+`, M, C, P, I, T, F, Esc, Fn+F.
- Tabs: ⌘T, ⌘W, ⌃Tab, ⇧⌃Tab, ⌘1–9 (to be dropped with tabs).
- Other: ⌘F search, ⌘[ / ⌘] back/forward, ⌘, settings, ⌘R reload, ⇧⌘H Home, ⇧⌘S Subscriptions, ⌥⌘S sidebar.
- `swiftube://` URLs: watch, channel, playlist, search, account, shorts, subscriptions, history, playlists, downloads, open, settings.
- Safari Web Extension forwards YouTube links into the app.

## 5. Player Architecture (the most important part to reuse)

| Component | Role |
| --- | --- |
| `PlayerController` (2,312 lines) | Owns `AVPlayer`, item preparation, HDR variant selection, quality switching with playhead/play-state preservation, captions, SponsorBlock, chapters skip, resume/progress persistence, Now Playing, remote commands, PiP + auto-PiP, sleep prevention, stall detection and stale-stream recovery |
| `PlayerSurfaceNSView` | Hosts `AVPlayerLayer`; sets HDR/EDR (`preferredDynamicRange = .high` on macOS 26+, `wantsExtendedDynamicRangeContent = true` below); corner mask; PiP controller registration |
| `PlayerSurfaceOwner` / portal views | One persistent surface moved between inline, stage, and Shorts portal hosts; tracks measured frames; preserves PiP and layer across moves |
| `PlayerPresentationCoordinator` (1,386 lines) | Explicit phase machine: hidden/inline/shorts/fullscreen/tracking-minimize/settling-minimize/mini/tracking-restore/awaitingRestoreAnchor/settling-restore/awaitingTheaterAnchor/settling-theater/closing. Drives geometry, springs, chrome opacity, hit testing, gestures |
| `PlayerTransitionModel` | Pure geometry, corner interpolation, spring solver, gesture trackers, release projection |
| `PlayerSurface` | Chrome: scrub rail with buffered range, chapters, SponsorBlock segments, heat graph; controls capsule; menus; skip banner; caption overlay; mini-player chrome |
| `InputMonitors` | Scroll, swipe, pull-to-refresh, right-click, top-area hover, dynamic theater window monitors, mini-player gesture monitors |
| `StreamResolver` | Chooses a playable HDR or SDR HLS pool based on display eligibility and codec support; rewrites master playlists through a custom `AVAssetResourceLoader` scheme |

Player behavior worth preserving in a Plex client:

- Playback and HDR continue through inline → theater → fullscreen → mini-player transitions because the layer itself never changes.
- Quality changes rebuild the item but resume at the same playhead with the same play intent.
- HDR auto-selection re-evaluates when display eligibility changes or the setting is toggled.
- Progress persists at most every 10 seconds, and on pause/leave; resume seeks before playback starts.
- Stall watchdog detects no-progress playback and refreshes the stream after sleep/wake.
- Auto-PiP modes: Off / Space switch / Focus loss / Both; PiP stops cleanly when the watch page is gone; display sleep is prevented while playing.
- Captions are parsed from WebVTT and rendered as a SwiftUI overlay with language preference.

## 6. Data and State Architecture

- `@MainActor @Observable AppState` per window owns tabs, route, sidebar state, player, player surface owner, presentation coordinator, toasts, search state, and scroll memory.
- `AppServices.shared` holds long-lived `AppSettings`, `LibraryStore`, and `DownloadManager`.
- `AccountManager.shared` handles sign-in, multi-account, feed/playlist/subscription/history sync, and reports.
- `LibraryStore` wraps SQLite3 directly with WAL, migrations-by-column-check, and synchronous queries; UI reacts through Observation.
- Services are thin singletons/actors using async/await. No Combine.
- `project.yml` is the source of truth for project structure; `xcodeproj` is generated by XcodeGen.

## 7. Strengths to Keep

1. The visual system: icon rail, glass pills, true-black surfaces, restrained type scale, hover-revealed chrome, and dense-but-calm cards.
2. The single persistent player surface and measured mini-player/theater morphs.
3. Player chrome that is discoverable on hover, keyboard-complete, and never forces controls over the video while idle.
4. Local-first caching with explicit offline behavior and visible sync state.
5. Extracting decision logic (tab close policy, HDR variant selection, transition geometry, spring solver, recovery policy, filter encoding) into pure testable functions.
6. A real Settings IA with reusable card rows, plus native menus and URL scheme.
7. Tolerance in persistence: settings decode fills missing keys; network models are parsed without brittle third-party schema dependencies.

## 8. Weaknesses to Avoid in Amberclad

1. **Monolithic player and watch files.** Split player engine protocol, transport/session sync, queue, markers, chrome, and presentation coordinator into separate types and files.
2. **One giant test file.** Organize tests by domain (Plex API decoding, planner, sync invariants, presentation math, downloads).
3. **Minimal strict concurrency.** SwifTube uses `SWIFT_STRICT_CONCURRENCY: minimal` and `nonisolated(unsafe)` escape hatches. Amberclad should use Swift 6 complete checking with actors for API/cache/database and `@MainActor` UI/player session.
4. **Credentials in Application Support and sandbox off.** Use Keychain for Plex tokens and keep the app sandboxed for distribution.
5. **Fragile upstream protocol assumptions.** SwifTube depends on YouTube's internal endpoints. Plex server APIs are also partly undocumented; isolate them behind a typed client, recorded fixtures, tolerant decoding, and feature flags, and validate against multiple Plex Media Server versions.
6. **Extreme window choreography as a baseline dependency.** Dynamic Theater Mode's window shrinking depends on dozens of metrics and edge cases. Ship the core single-surface mini-player/theater morph first; add dynamic window shrinking as a later enhancement.

## 9. SwifTube → Amberclad Translation

| SwifTube concept | Amberclad equivalent | Disposition |
| --- | --- | --- |
| Browser tabs / tab strip / tab shortcuts | Single navigation stack per window; no tab strip | **Drop tabs explicitly** |
| Home feed + category chips | Home hubs (Continue Watching, Recently Added, Next Up, library rows) + library chips | Keep interaction, change data |
| Explore categories | Libraries (Movies, TV Shows, …) | Adapt |
| Subscriptions | Watchlist (if Plex API permits) / Playlists / pinned libraries | Replace |
| Channel page | Show page (banner, poster, seasons, episodes) / Person page later | Adapt |
| Watch page + Up Next | Player page + Play Queue rail + details | Keep layout and chrome |
| Shorts | None (video-only Plex client; no vertical feed) | Drop |
| Comments | None; replace with Extras/Trailers/Info/Chapters | Drop |
| SponsorBlock | Plex Intro & Credits markers (Off / Ask / Auto skip) | Translate |
| DeArrow / Return YouTube Dislike | Not applicable; Plex ratings/artwork | Drop |
| Likes / Subscribe | Plex rating, Watchlist, Mark Played, Add to Playlist | Translate |
| Video quality menu (HLS variants) | Versions picker + stream quality cap + Direct Play/Stream/Transcode info | Translate |
| HDR auto-selection | HDR10 / HLG / Dolby Vision profile handling + display EDR | Extend substantially |
| Watch progress every 10 s + YouTube history pings | Plex timeline + scrobble/unscrobble + durable outbox + server reconciliation | Rebuild for full sync |
| History (local + YouTube import) | Local event log + Plex lastViewedAt / server history | Adapt |
| Playlists (local + YouTube) | Plex playlists and collections | Adapt |
| Downloads via yt-dlp | Plex downloads / offline cache (Plex Pass and API feasibility gating) | Adapt, gate feasibility |
| Google sign-in / multiple accounts | Plex.tv PIN auth, server picker, Plex Home users | Replace |
| Settings sections | General, Appearance, Playback, Subtitles & Audio, Network & Sync, Downloads, Filters, About | Adapt |
| Keyboard shortcuts, menus, URL scheme | Same philosophy with Plex-specific actions | Keep |
| Safari Web Extension | Optional later; Plex web links are hash-routed and less reliable to capture | Defer |
| SQLite local store | SQLite cache + watch state + outbox + downloads | Keep pattern, extend schema |
| Single AVPlayerLayer surface | Single engine-agnostic surface container; AVPlayer primary, optional fallback engine | Extend carefully |

**Bottom line:** SwifTube is primarily a *presentation and interaction* achievement: one persistent player, a severe and consistent glass/true-black design language, local-first data, and deep settings/keyboard support. Amberclad should port those interaction patterns and design tokens (MIT-licensed, with attribution) while replacing nearly all data and playback-decision logic with Plex-specific, testable components.

See [`PLAN.md`](PLAN.md) for the resulting product, architecture, HDR/Dolby Vision, watch-sync, verification, and delivery plan.
