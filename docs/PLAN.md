# Amberclad — Native Plex Client for macOS

**Planning document · 2026-12-24**
**Name:** **Amberclad**
**Companion document:** [`SWIFTTUBE-ANALYSIS.md`](SWIFTTUBE-ANALYSIS.md) — source-level analysis of SwifTube 2.2.0 (sibling checkout, commit `fe9035d`, MIT).

> **Which SwifTube?** This plan mirrors the local macOS **SwifTube 2.2.0** project (SwiftUI/AppKit/AVFoundation, browser-style tabs). A different, closed-source iOS app is also styled "SwiftTube" (Jellyfin/YouTube libraries); it is not the basis of this plan. See the disambiguation note at the top of the analysis document.

**Research last updated:** 2026-12-24. Primary research inputs: local SwifTube source, Apple documentation/SDK headers, Plex Media Server OpenAPI v1.2.5 + live community measurements, Dolby's Apple profile matrix, and AetherEngine/KSPlayer/Plezy/Strimr repositories and docs. Remaining unknowns are explicitly listed as Phase 0 gates; they are not silently assumed.

> **Decisions confirmed by the user (2026-12-24):** local macOS SwifTube 2.2.0 is the UI reference; macOS 26.4+ / Apple silicon baseline; DV support contract approved (native P5/P8.1/P8.4, P7→P8.1 with FEL residual dropped by default, no Plex DV transcode); AetherEngine approved subject to the Phase 0 runtime/sandbox gate; **Plex Pass is available and offline downloads are required in 1.0**; distribution is Developer ID–notarized direct (not Mac App Store); bundle identifier **`com.amberclad.app`** with unsigned/ad-hoc signing for the Phase 0b harness (Apple developer team provided before Phase 1); DV/P7 fixtures: agent researches legal demo sources, user approves the plan, then **user ordered the agent to perform the downloads/verification itself** (2026-12-24); watch-state write tests approved on The Crossing ep `1142` (before/after state recorded; item restored); name is **Amberclad**; test server is **<test-server>:32400** with Plex Web access. Phase 0a has begun — see `docs/phase-0/LAB.md`.

**Contents:** [0. Executive Summary](#0-executive-summary) · [1. Scope & Definitions](#1-scope-definitions-and-success-criteria) · [2. Product Plan](#2-product-plan) · [3. Technical Architecture](#3-technical-architecture) · [4. Plex Integration](#4-plex-integration-architecture) · [5. Playback & HDR/Dolby Vision](#5-playback-architecture-and-hdrdolby-vision-plan) · [6. Watch-State Sync](#6-watch-state-synchronization-architecture) · [7. Downloads, Security & Licensing](#7-downloads-security-privacy-licensing-and-distribution) · [8. Verification](#8-verification-strategy) · [9. Roadmap](#9-delivery-roadmap) · [10. Risks & Decisions](#10-risks-open-questions-and-decisions-needed) · [11. References](#11-references) · [Appendices](#appendix-a-design-tokens-to-port-from-swifttube)


---

## 0. Executive Summary

Amberclad is a native, local-first Plex client for macOS that carries over SwifTube's interaction design and philosophy — a minimal hover-revealed chrome, an icon-rail sidebar, Liquid Glass controls over true-black surfaces, adaptive media grids, and one persistent player surface that morphs between inline, theater, full-screen, and floating mini-player presentations — while deliberately dropping browser-style tabs. It replaces SwifTube's YouTube data and playback logic with a Plex-specific stack: Plex.tv PIN authentication, server discovery and connection fallback, Plex Home user isolation, library/hub browsing, play queues, an embedded AetherEngine playback host, HDR10/HLG/Dolby Vision playback, and a durable watch-state synchronization engine.

Three choices define the plan:

1. **macOS-first, video-first, Liquid Glass baseline (confirmed).** Amberclad targets **macOS 26.4+** on Apple silicon: Liquid Glass is always available, `AVPlayerLayer` supports the modern high-dynamic-range control, and native Dolby Vision Profile 8.1 playback is available (per the current Dolby/Apple support matrix; to be reconfirmed in Phase 0). No pre-26.4 compatibility is in scope for 1.0. Scope is movie and TV libraries; music, photos, and other Apple platforms are subsequent tracks.
2. **AetherEngine as the playback host (chosen and probe-verified).** Real Dolby Vision, E-AC-3 Atmos, PiP, AirPlay, and Apple's display handling depend on AVPlayer/VideoToolbox, but Apple has **no Profile 7 dual-layer decoder and no MKV demuxer**, and Plex lacks a Dolby license to transcode/tone-map Dolby Vision. The architecture therefore embeds **AetherEngine** (`github.com/superuser404notfound/AetherEngine`: LGPL-3.0 plus an explicit App Store/DRM binary-distribution exception, with the source-code obligations intact; Swift Package Manager; macOS 14.4+; FFmpeg dynamic LGPL-2.1+ + libdovi MIT; no built-in UI) as the **single playback host**: it ingests Plex originals (including MKV) with authenticated headers, remuxes or software-decodes, rewrites Profile 7 RPUs to 8.1, bridges/decodes audio and subtitles, renders through one persistent `AetherPlayerView` (AVPlayerLayer on the native path, AVSampleBufferDisplayLayer on the software path), and owns PiP/Now Playing. Phase 0b live probing verified real playback of four Plex titles (HDR10 HEVC/AV1 loopback, SDR AV1 loopback, VC1/TrueHD software route). Plex's own Direct Stream/transcode remains a loadable fallback source for non-DV content. The plan never labels HDR10 fallback as Dolby Vision and never sends DV to a Plex video transcode. AetherEngine's license exception was verified from its LICENSE file; the sandboxed-app/PiP/performance gates and single-maintainer maturity remain Phase 0b items.
3. **Server-authoritative watch state with a local optimistic mirror and durable outbox.** Every play, pause, seek, stop, completion, and watched toggle is written locally first, coalesced, persisted, sent to the Plex server, and reconciled with server pushes, polling, and metadata refetches. State is scoped by server + Plex Home user so one user's history can never leak into another's.

The critical first step is not scaffolding the app; it is a short, instrumented **Phase 0 feasibility spike** that (a) captures real Plex server responses and calibrates watch-state semantics, (b) proves the HDR/Dolby Vision paths on the target Mac and display, and (c) verifies AetherEngine's license, macOS support, and actual behavior on the fixture matrix.

> **Confirmed platform, distribution, and lab assumptions**
> - **Target (confirmed):** macOS 26.4+, Apple silicon, built with Xcode 27.3 / Swift 6; Liquid Glass throughout. No pre-26.4 compatibility is required for 1.0.
> - **Test machine available:** MacBook Pro (Apple silicon) with built-in Liquid Retina XDR display (macOS 27.3, Xcode 27.3, XcodeGen 2.49.1, FFmpeg 9.1, Homebrew mpv 0.42.0 / libplacebo 7.387.0).
> - **Test server (confirmed):** `<test-server>:32400` — Plex Media Server `1.43.6.0-redacted`, API `1.2.5`, machine identifier `<redacted-machine-id>`, claimed, Plex Web reachable (`/web` → `/web/index.html`); Plex Pass available. Identity endpoint verified over LAN HTTP; direct-IP HTTPS fails certificate validation as expected (use `plex.direct` or HTTP LAN). Plex account authorization is still needed before authenticated endpoints can be captured.
> - **Display facts (current Apple support):** true Dolby Vision on Mac is a built-in Liquid Retina XDR / Pro Display XDR feature; external HDR10 displays receive HDR10-converted output. Low Power Mode / battery-optimization settings can disable HDR playback. Phase 0 records the exact behavior of this machine.
> - **Distribution (confirmed):** Developer ID–notarized direct distribution (not Mac App Store). AetherEngine's LICENSE App Store/DRM exception was verified, but the App Store path is not planned; LGPL source/notice obligations still apply.
> - **Name (confirmed):** **Amberclad**. Bundle identifier still to be chosen.
> - **Downloads (confirmed P0):** Plex Pass is available and **offline downloads are required in 1.0**. Phase 0/2 validate the exact Plex download API and the implementation path; downloads are no longer optional or P1.

---

## 1. Scope, Definitions, and Success Criteria

### 1.1 In scope for 1.0

- Plex.tv account sign-in via PIN, server selection, Plex Home user selection/switching (including PIN-protected users).
- Movie and TV libraries: Home hubs, library browsing with sort/filter, unified search, movie/show/season/episode/collection/playlist pages.
- Playback: AetherEngine as the single playback host (native loopback remux or software decode from Plex originals) as the primary path, plus Plex server Direct Stream/Transcode HLS fallback; version selection; server play queues; next-episode autoplay.
- Full player experience: SwifTube-style chrome, chapter/marker navigation, subtitle and audio track selection, speed, PiP and auto-PiP, Now Playing/media keys, mini player, theater, full-screen, stall recovery, playback diagnostics.
- HDR10, HLG, and Dolby Vision as defined in §1.3.
- Full watch-state synchronization as defined in §1.4: resume position, watched state, play counts, mark watched/unwatched at episode/season/show/movie level, cross-device updates, offline queueing.
- Local-first behavior: cached library screens, cached watch state, **offline downloads and offline playback (P0, required for 1.0)**, clear offline/error states.
- SwifTube-parity craftsmanship: Settings IA, keyboard shortcuts, native menu commands, URL scheme, toasts, empty/loading/error states, Reduce Motion and accessibility basics.

### 1.2 Out of scope for 1.0 (explicit non-goals)

- Browser-style tabs, tab strip, new-tab shortcuts, and the SwifTube Safari link-forwarding extension.
- Plex's ad-supported streaming/Discover catalog, live TV/DVR, music libraries, photo libraries, and Plex social features.
- iOS/iPadOS/tvOS/visionOS versions (core modules stay platform-neutral so this is not precluded).
- Casting to Plex clients or Chromecast; AirPlay routing comes only as far as AVPlayer supports it natively.
- Multiple simultaneous player windows; one window and one active playback session per app instance.
- In-app updater, telemetry/analytics, and cloud services owned by this project.

### 1.3 Definition: "Full HDR and Dolby Vision support"

"Full" is defined against verified platform reality (research date 2026-12-24), not marketing. The support contract is:

1. **HDR10 and HLG:** native decode and EDR presentation through AVPlayer on HDR-capable Macs/displays; correct automatic tone mapping on SDR displays. Video is never re-encoded when the source can be delivered/remuxed intact. If a Plex video transcode is unavoidable (e.g., remote bandwidth), HDR10-to-SDR tone-mapped output is labeled as Transcode/SDR; HDR is never claimed for it.
2. **Native Dolby Vision (P5, P8.1, P8.4):** real Dolby Vision—RPU applied, display/HDR signal switched appropriately on DV-capable displays—through AVPlayer's licensed pipeline using HLS/fMP4 with Dolby Vision signaling. On Dolby Vision-capable Macs running macOS 26.4+ and a DV-capable built-in/Pro Display XDR, P5, P8.1, and P8.4 must play as Dolby Vision, not as plain HDR10/SDR. On non-DV or external HDR10 displays, correct HDR10/HLG/automatic tone-mapped fallback is expected and labeled accordingly. P5 must never take a path that produces green/purple colors.
3. **Dolby Vision Profile 7 (dual-layer remuxes):** Apple has no P7 dual-layer decoder. AetherEngine rewrites P7 RPUs to Profile 8.1 (the `dovi_tool`-equivalent transformation via libdovi, used by other Apple clients) and presents true P8.1 Dolby Vision through its native AVPlayer path: MEL conversions are lossless; FEL residual is dropped by default (documented, with a clear label) or enhanced via a license-reviewed curve-fold technique. Full per-pixel FEL dual-layer reconstruction is **not** shipped without a Dolby license. If the engine is unavailable/declined, P7 plays as its HDR10 base layer with an explicit "HDR10 fallback — Dolby Vision enhancement layer not used" diagnostic, or is refused with an explanation—never labeled as Dolby Vision.
4. **Containers, audio, and subtitles:** MKV and other FFmpeg-demuxable containers play through AetherEngine (native loopback remux as fMP4 HLS to its AVPlayer path, or the software decode route) with video stream-copied on the native path (no quality loss). Plex's own Direct Stream/Transcode remains the fallback when the engine cannot handle a file. **Dolby Atmos:** E-AC-3 JOC is stream-copied and works natively (Dolby MAT over HDMI where supported, spatial audio on supported outputs). TrueHD/DTS/DTS-HD MA cannot be bitstreamed by third-party apps on Apple platforms; they are decoded to PCM or re-encoded, and height/object rendering is only enabled if licensing permits—labels must say "PCM" / "converted", never "TrueHD bitstream". PGS/ASS subtitles are rendered through the engine's subtitle APIs where possible; burn-in is a last resort and carries an explicit pre-play warning that it forces video transcode/loss of HDR/DV.
5. **Plex never handles Dolby Vision video transcoding.** Plex Media Server has no Dolby license to transcode/tone-map DV. The planner must never send DV P5 to a Plex video transcode; DV files are loaded into AetherEngine from the original part URL or delivered as compatible fMP4/HLS. If a quality cap, relay, or bandwidth limit would force video transcoding of a DV file, the player warns and blocks the automatic transcode, offering "play original", "choose an SDR version", or—only for P8/P7 and only after Phase 0 proves usable output—an explicit opt-in "Transcode (loses Dolby Vision)" choice. P5 is never sent to a Plex video transcode. Audio-only transcode that preserves the copied DV video is allowed and does not lose DV.
6. **Display, OS, and system limitations are explicit:** true Dolby Vision on Mac is a built-in Liquid Retina XDR / Pro Display XDR feature (external HDR10 displays receive HDR10-converted output); native P8.1 DV requires macOS 26.4+ per the current Dolby/Apple matrix (reconfirm in Phase 0); Low Power Mode and "Optimize video streaming while on battery" can force SDR; PiP/screen recording may be SDR. Playback Info reports the active path; the app never claims DV when the system is not presenting it.
7. **Not required for 1.0:** HDR10+ dynamic metadata (falls back to HDR10 base), AV1 Dolby Vision (P10.x—platform support is still evolving), TrueHD/DTS bitstreaming, full FEL reconstruction, and Dolby Atmos height rendering for TrueHD. Each is tracked as a later, license-gated enhancement.
8. **No false claims:** if Phase 0 cannot prove a path (native DV, P7→P8.1, Atmos stream-copy, engine licensing), that path is disabled or the scope is renegotiated with the user before implementation proceeds. The app never shows a Dolby Vision badge for HDR10 fallback, PCM from TrueHD, or a server-transcoded stream.

The detailed capability verdicts, architecture, and Phase 0 gates are in §5 and Appendix E.

### 1.4 Definition: "Full watch state sync"

Watch state is correct and convergent when all of the following hold:

- **Fields:** resume offset (`viewOffset`), duration, watched state, play count, last-viewed time, and the server-derived Continue Watching/Next Up shelves.
- **Actions:** play, pause, seek, buffer, stop, end-of-item, next-episode transitions, mark movie/episode/season/show watched and unwatched, and start-over.
- **Latency target:** online write events are sent immediately (heartbeat ≤10 s) and confirmed against the server within ~5 s of server commit; remote changes appear in Amberclad within ≤10 s when SSE/WebSocket push is connected, or ≤15 s in polling-only mode, and immediately on app activation or manual refresh.
- **Exactly-once *effect* for completion:** a completed playback increments the server's watched state/play count once—whether completion occurs via Plex's threshold/credits rule on a `playing` report or via explicit `scrobble`—even across duplicate sends, crashes, offline queue replay, or another device having already scrobbled. The two paths must never both increment the count.
- **Isolation:** every cached state and queued mutation is scoped to `(server, Plex Home user)`. Switching user or server cannot attribute a play to the wrong identity.
- **Offline:** playback of downloaded media and explicit watched toggles while offline are queued durably and converge after reconnect; passive progress updates coalesce instead of replaying stale ticks.
- **Recovery:** quitting, crashing, sleeping, or losing the network mid-playback never loses more than the last few seconds of progress and never resurrects stale state over a newer remote state.

The concrete algorithm and acceptance matrix are in §6, Appendix C, and §8.3.

### 1.5 Product success criteria

A user can, on a clean Mac with a real Plex server:

1. Install Amberclad, sign in through Plex in the browser, choose a server and Home user, and never see a web view inside the app.
2. Browse a 1,000+ item library at 60 fps, search it, open a show, and start the next episode in two clicks.
3. Play HDR10, HLG, and Dolby Vision titles (P5, P8.1, P8.4, and P7 converted to P8.1) direct from the library with the correct HDR/DV path; see exactly what pipeline, conversion, audio output, and display mode is active, with no mislabeled fallback or unintended SDR output.
4. Start playback on Amberclad, pause, seek, and finish; see the same resume point, watched state, and Continue Watching ordering on Plex Web and a second Amberclad instance; and see changes made on Plex Web reflected back without manual refresh.
5. Move the player from inline to mini player, back, into theater/full-screen, and PiP without losing A/V sync, HDR, or watch-state continuity.
6. Use the app offline: browse cached library state, play downloaded media (including remuxed original MKV) offline, and reconnect to watch queued watch-state changes converge without duplicates. Offline downloads are a required 1.0 feature.

---

## 2. Product Plan

### 2.1 Vision and design principles

**Vision:** the calm, fast, native Mac living room for a personal Plex library — the same "content first, chrome last" feeling as SwifTube, with the depth of a serious media client.

| Principle | What it means in Amberclad |
| --- | --- |
| Content first, chrome last | Hidden title bar; top chrome appears on hover; player controls auto-hide; artwork and video carry the color; true-black dark theme with hairline borders. |
| One persistent player | A single engine-agnostic surface container lives for the window's lifetime and moves between inline, mini, theater, and full-screen hosts. No re-creation, no black flash, no HDR drop on layout changes. |
| Local-first | Instant render from SQLite cache; stale-while-revalidate network refresh; offline banner; durable outbox; downloaded playback; no account data leaves the Mac except to Plex. |
| Honest state | The UI distinguishes Direct Play / Direct Stream / Transcode, HDR10 / HLG / Dolby Vision / HDR10 fallback, local / remote / relay, and synced / pending / failed — in badges and a Playback Info panel, never with vague labels. |
| Power without clutter | Every common action has a keyboard shortcut and menu command; advanced actions live in overflow and right-click menus; settings are deep and explanatory. |
| Native platform behavior | SwiftUI + AppKit where needed; AVPlayer/PiP/Now Playing; system Reduce Motion; native full-screen; macOS menus and search; no Electron or embedded browser UI. |
| Household-safe | Plex Home user avatar and switch flow are first-class; state, caches, downloads, and queues are visibly per user. |

> **Difference from SwifTube's anonymous mode:** SwifTube works fully signed out; Plex server access requires an authorized Plex account and server token, so Amberclad cannot be anonymous. "Local-first" here means cached library/watch state, instant launch, offline queueing, and downloaded playback after sign-in — not accountless use. A manual "server URL + token" connection could be added later for advanced/self-hosted setups if Plex permits it, but is not required for 1.0.

### 2.2 Information architecture

#### Window shell

- Hidden title bar; default window 1,440 × 900; minimum 540 × 360 (matching SwifTube's minimum).
- Left **icon rail** (80 pt, icons-only default; 204 pt expanded with ⌥⌘S): selected row is neutral Liquid Glass with accent icon/text; hover slides out a label pill; soft vertical scroll fades.
- **No tab strip.** The top band reveals only the compact search control on hover; ⌘F focuses it. Traffic lights align with the rail and remain reachable in full-screen.
- Sidebar sections:
  - **Browse:** Home, Search, Watchlist (when supported), and each video library (Movies, TV Shows, …).
  - **You:** History, Playlists, Downloads.
  - **Bottom:** active Home user avatar (click → Switch User / Server / Account) and Settings.
- Sidebar auto-collapses when a Player route is entered and auto-restores when leaving (SwifTube's `SidebarNavigationState` behavior); a manual toggle is remembered.
- Back/forward: ⌘[ / ⌘] and two-finger trackpad swipes; one custom route stack per window with forward history (no tabs).

#### Route model

```
.home
.library(sectionID, LibraryFilter?)
.title(ratingKey)                  // movie or show page; show pages include seasons/episodes
.collection(sectionID?, ratingKey)
.playlist(ratingKey)
.search(query)
.watchlist
.history
.downloads
.player(itemRatingKey, queueID, startAt?)   // auto-collapses sidebar
.settings(section)
```

The Player route is pushed rather than replacing the stack, so closing/minimizing the player returns to the exact prior context (the mini-player landing-route rule from SwifTube, minus tabs).

### 2.3 Screen specifications

#### Onboarding / Connect

A focused sheet over the empty Home shell, built in the same card/glass language:

1. Brand mark + "Connect to Plex".
2. Plex sign-in: request a strong PIN tied to this app's Ed25519 device key (JWT flow), open `https://app.plex.tv/auth` in the default browser with the code prefilled, show the code in large monospaced text, and poll/exchange for a 7-day JWT with automatic refresh; legacy PIN remains a feature-flagged fallback. No in-app web view.
3. Server picker: show owned and shared servers from `plex.tv/resources`, probe connections, select the fastest healthy one.
4. Home user picker: avatars and names; PIN prompt for protected users; "Use admin" if no other users.
5. Library selection: show accessible video libraries (all enabled by default), then land on Home.

Re-authentication and account/server/user switching reuse the same components.

#### Home

Mirrors SwifTube's Home composition:

- Top padding under transparent chrome; **chip bar** = "All" + each enabled video library + "Playlists". Soft horizontal edge fades; chips are capsule glass pills; selected chip uses neutral glass + accent text.
- **Pull-to-refresh pill** with stable width across "Pull to refresh" → "Release to refresh" → "Refreshing…" using SwifTube's spring and offset rules; ⌘R triggers the same refresh without a pull. A small "Updated just now / Offline copy" caption replaces ambiguity.
- **Hub sections** in server order where available, with a local fallback order:
  1. *Continue Watching* — landscape 16:9 cards (min 300 pt columns): still/backdrop, accent progress bar, remaining-time badge, episode code `S2 · E4`, resume on click, context menu for Go to Show / Mark Watched / Play from Beginning.
  2. *Next Up* — landscape cards for the next episode of in-progress shows; click plays the next episode.
  3. *Recently Added* — poster grid (2:3 posters, adaptive min ~170 pt), grouped by library; badges for 4K/DV when present.
  4. *Library rows* — one poster row per library (first 12–20 items + "See All").
  5. *Playlists / Collections* — landscape art cards.
- **Hub sources:** `/hubs/promoted?count=12` (home.continue, home.ondeck, recently added/collections, etc.), `/hubs/sections/{id}?count=12` (per-library recommended, empty hubs dropped), and `/hubs/continueWatching/items` (paged, `lastViewedAt` desc) supply the shelves. Continue Watching is only partially watched items (`viewOffset`); watched items have `viewCount`. Items embed full `Media[].Part[]`, so resume/direct play needs no extra fetch. Genre/actor hub identifiers rotate between requests—never key UI state on them; key on section/type.
- Loading skeletons use the card shapes; failures show SwifTube's `ErrorStateView` pattern with Try Again; empty libraries explain sharing/permissions.
- Offline: cached hubs render immediately with a compact glass banner ("Offline — showing saved library · 3 changes waiting to sync"). Playback is enabled only for downloaded items.
- **Quick access:** Continue Watching cards have a "Play from Beginning" context action; watched items are hidden from Continue Watching server-side. Multi-server Continue Watching dedupe is not in 1.0 (active server only).

#### Library

- Header: library name 26 pt heavy, subtitle ("412 movies · 38 unwatched" / "24 shows"), sort picker, filter button.
- Chips row: filter presets that make sense for Plex — e.g. All, Unwatched, 4K/HDR/DV, Collections, Genres (menu) — plus the same sort/filter popover pattern as SwifTube search.
- **Movies:** adaptive poster grid; hover lifts 1.012 and shows a glass play overlay; progress bar overlay for in-progress; watched check; context menu (Play/Resume, Play from Beginning, Play Version, Watchlist, Add to Playlist, Mark Watched/Unwatched, Download, Go to Collection, Copy Link, Refresh).
- **TV Shows:** poster grid of shows, with unwatched-count badge and next-episode metadata; clicking opens Show page.
- Sort/filter options: title, year, date added, last viewed, rating; filters: unwatched (`unwatched=1` for movies/episodes, `unwatchedLeaves=1` for shows), genre, decade, content rating, resolution (4K/1080p/720p), dynamic range (Dolby Vision/HDR/HLG), collection, actor/director (P1). Menus should be driven by server-declared `Meta.Type[].Sort[]/Filter[]` from `/all?includeMeta=1`; operators include `>=`/`<=`/`=` and comma OR, relative dates. **Unknown filters are silently ignored by PMS—validate against the declared list and fail closed rather than showing unfiltered results.**
- Paging requires **both** `X-Plex-Container-Start` and `X-Plex-Container-Size` (`Size` alone is silently ignored); `Start=0&Size=0` is a count-only probe. The API returns `totalSize` and sort/filter metadata; cache pages by full query key.
- Infinite scroll with Plex container paging; footer spinner/error/retry reads as SwifTube's `PaginationFooter`.
- Cached-per-scope snapshots and a "last updated" affordance.

#### Search

- Reuses SwifTube's Search results layout: page title 26 pt heavy, quoted query subtitle in secondary text, kind chips (**All, Movies, Shows, Episodes, Collections**; People only when the P1 Person page ships), right-aligned Filters button.
- Debounced live queries; recent searches (local SQLite) shown when the query is empty, with remove/clear; no fake suggestion API. Plex `/hubs/search?query=&limit=&sectionId=&includeCollections=1` returns **actors/directors/collections in `Directory[]` and everything else in `Metadata[]`**; people repeat per section and are deduplicated by `tagKey` with summed counts. Search errors may be HTML—map to a retryable error, never raw HTML. `/library/search?searchTypes=movies,tv,people,...` is the alternative if Phase 0 finds it more reliable.
- Rows: thumbnail (poster for titles, 16:9 still for episodes), title, metadata line, two-line overview, overflow menu. Episodes show `Show · S1 E2`.
- Native Search menu in the menu bar with recent searches; ⌘F opens/focuses the compact top search.

#### Movie page

The Channel page of SwifTube, adapted to a title:

- 16:5-ish backdrop banner (rounded 14 pt) with a gradient fade toward the background; poster card overlapping the banner at the lower left.
- Title, metadata line (`2024 · PG-13 · 2h 18m · ★ 8.2`), format chips (`4K`, `Dolby Vision`, `HDR10`, `Atmos 7.1`), genres.
- Action row (glass capsules, grouped with `glassContainer`):
  - **Play / Resume** (accent): starts the best compatible version and queue.
  - **From Beginning** (if in progress), **Watchlist** (P1, when validated), **Mark Watched/Unwatched**, **Versions** (if multiple Media), **Download** (P0).
- Synopsis card with Show more/less; credits (director, writers, cast, studio); technical details row (video codec/resolution/dynamic range, audio, container, subtitles) for the selected version.
- **Extras/Trailers** horizontal row and **More Like This / Related** poster grid, using Plex extras and related endpoints.
- Clicking Play pushes the Player route; the Movie page remains beneath for back navigation.

#### Show page

- SwifTube's Channel header: full-width backdrop, poster, show title, metadata (years, content rating, seasons/episodes, rating), expandable summary, action row: **Play / Resume next episode**, **Shuffle** (P1), **Watchlist** (P1), **Mark Show Watched/Unwatched**, **Download** (P0 required).
- Tab chips (like Channel tabs): **Seasons**, **Extras**, **Related**. Season selector chips (`Seasons`, `Specials`).
- Episode rows in a lazy list:
  - 16:9 still (~220 pt), episode number + title, air date, duration, two-line overview, progress bar if in progress.
  - Watched check, Next Up highlight, hover play button; context menu (Play, Play from Beginning, Play Version, Mark Watched/Unwatched, Add to Playlist, Download).
  - Clicking the row opens the Player at that episode; the play button resumes if in progress.
- Season/show bulk watched actions show inline progress and confirm via toast; they go through the sync engine as explicit intents.

#### Collection / Playlist / Person pages

- **Collection:** backdrop/artwork header, item count, Play All / Shuffle, poster grid; context menu to play from an item.
- **Playlist:** header art, description, Play All / Shuffle; ordered item list with drag-handle-free reorder via menu (Move Up/Down) if Plex allows editing; rename/delete for user playlists; add/remove from item menus.
- **Person (P1):** avatar header + filmography grid; omitted from 1.0 if time-constrained.

#### History

- Groups: Today, Yesterday, This week, Earlier (SwifTube's grouping and typography).
- Rows: still/poster, title + episode, watched timestamp, progress bar, resume/mark watched/remove-from-local-history actions.
- Data: local playback event log (SQLite) merged with server metadata (`lastViewedAt`, recently viewed/history endpoints where available). A note explains that "Clear local history" does not change Plex watch state.
- Offline/pending sync badge per row when a state change is not yet confirmed.

#### Watchlist (P1, API-gated)

- Shown in the sidebar/start-page picker only when Phase 0 validates a current account-scoped watchlist API (metadata-provider host or a verified server-backed equivalent); otherwise the action, sidebar row, and start-page option are hidden/disabled with no dead UI.
- Page header "Watchlist" with count; poster grid matching Library; rows include items not present on the active server with a muted "Not on this server" badge (no play button, remove still works); context menu removes from watchlist; item pages/menus toggle Add/Remove Watchlist with optimistic state + toast + server confirmation.
- Cached per profile; offline shows cached list read-only and disables mutations with an explanation.

#### Playlists and Downloads

- **Playlists:** Plex playlists + Play All/Shuffle + ordered items; create/rename/delete/add/remove and reorder are P1 once the playlist mutation APIs are verified in Phase 0/2. Collections are browsable alongside.
- **Downloads (P0, required for 1.0; Plex Pass available):** active queue with progress, pause/resume/cancel, completed list, storage summary, Reveal in Finder, delete, quality/version/size info; Download actions on title/episode pages and menus. Offline playback uses the downloaded original through the same `PlaybackPlan`/engine local-file path (including MKV/P7), or a compatible downloaded/transcoded variant where required. Downloads are visible in the sidebar and work with watch-state sync while offline.

#### Player page

The direct descendant of SwifTube's Watch page, without Shorts/tabs:

- **Layout:** on wide windows, 16:9 player region on the left + **Up Next / Play Queue** rail on the right (220 pt compact below 1,200 pt; 360–370 pt regular/theater; stacked below 900 pt). Details column under the player, as in SwifTube. Sidebar collapses on entry.
- **Up Next rail:** "Up Next" header + Autoplay toggle; queue items with 16:9 stills, title, episode code, duration, active highlight and progress; drag not required. The rail reflects the server play queue (or local fallback queue) and exposes "Play Now", "Remove from Queue" (if supported) and "Go to Show".
- **Details column:** title (24–26 pt heavy, 2 lines), metadata line + format badges (resolution, HDR/DV, audio codec/channels, content rating, year), action pills — **Play/Pause**, **Play from Beginning**, **Watchlist**, **Mark Watched**, **Versions**, **Download**, **Share/Copy Link** — and an expandable synopsis card. Below: Chapters/Markers, Extras, Related.
- **Player chrome:** identical geometry to SwifTube — a scrub rail with buffered range and markers, and a rounded glass control capsule beneath. The scrub rail shows:
  - buffered range (white 28%),
  - played range (white),
  - accent-colored intro/credits marker segments (or distinct colors; legend in the marker menu),
  - chapter ticks,
  - hover tooltip with time and chapter title (trickplay thumbnail in P1).
- **Controls (left → right):** play/pause, −10 s, +10 s, mute + volume slider (collapses in narrow layouts via `ViewThatFits`), elapsed/total time; right: Subtitles, Audio, Quality/Versions, Speed, PiP, Mini player, Theater, Full-screen, More.
  - **Subtitles:** Off, track list grouped by language/format (text tracks rendered by the player/engine overlay; PGS/ASS marked "Engine native" or "Burn-in"), subtitle settings.
  - **Audio:** track list (language, codec, channels, default), conversion note ("E-AC-3 Atmos copied", "TrueHD → PCM 7.1", "Transcoded AAC").
  - **Quality/Versions:** Auto/Original first, versions list, quality caps/remote presets; warnings when a cap would force a Plex video transcode and lose HDR/DV (Dolby Vision transcode is blocked by default); active choice shown with checkmarks.
  - **More:** Playback Info (diagnostics), Mark Watched, Go to Show, Copy Link at Current Time, Download, Report/Retry, keyboard help.
- **Skip pills:** `Skip Intro` when inside an intro marker (auto/ask per settings), `Skip Credits` / `Next Episode` for credits markers and end-of-episode. "Ask" shows the pill; "Auto" skips and shows a short "Skipped intro · Undo" banner (modeled on SwifTube's SponsorBlock skip banner). Skip controls appear only when the server supplies markers **and** the viewer's Plex features allow skipping (detection requires Plex Pass on the server admin; skipping requires Plex Pass on the viewer or Plex Home admin); otherwise the UI explains availability in the marker/chapter section instead of showing dead buttons.
- **Buffering / stalls:** spinner over video after a short delay; automatic stream refresh/re-decision after sleep/wake or a stalled item, with bounded retries; failure card has Try Again, Lower Quality, Switch Version, Copy Diagnostics.
- **HDR/DV:** video renders in the persistent `AetherPlayerView` surface beneath all chrome. No SwiftUI material, dimming overlay, or color effect is ever placed over the video region while HDR is active; chrome floats only in bars/capsules. Mini-player/theater changes reuse the same surface so EDR/DV continues. PiP/system screen recording may present SDR; the UI says "Playing in Picture in Picture" and Playback Info reports the active path.
- **Auto-next:** at end-of-item, enqueue completion + stop timeline, advance to the next queue item, preload the next stream while credits are playing (P1), and keep a seamless surface.
- **Playback Info panel (P0):** source and route (engine native loopback / remote bypass / software / Plex HLS; decision kind + server reason), connection (local/remote/relay + URL host), conversion path (e.g., "MKV → fMP4 HLS", "DV P7 → P8.1 MEL"), container, video codec/profile/bit-depth/resolution/frame rate, dynamic range (HDR10/HLG/DV profile/fallback/SDR), color primaries/transfer, audio source and output (codec/channels/sample rate/Atmos copied or converted), subtitle mode, source and output bitrate, hardware decode, dropped frames, buffer health, session ID, display/E(D)R state, timeline sync status. Values come from engine-published truth (`$videoFormat`/`$videoRoute`/`$audioDelivery`/`$errorInfo`) plus Plex metadata. Copyable as text. This is both a user feature and the main QA instrument.

#### Settings

Reuses SwifTube's 218 pt section list + max 840 pt grouped card forms, with rows built from the same toggle, picker, text field, slider, and note helpers.

| Section | Contents |
| --- | --- |
| **General** | Account & active Home user, active server, start page (Home/History/Watchlist/Downloads), app language, region, library visibility, switch/sign-out actions. |
| **Appearance** | Dark/Light/System, seven accent colors (same palette as SwifTube), true-black dark surfaces, Liquid Glass/matte preview, sidebar icons-only default, reduce motion follows system. |
| **Playback** | Streaming mode (Original quality [default] / Allow Plex conversion / Direct Play only), default version preference (Auto/Best compatible/Highest quality/Lowest), remote/quality cap (Original/Auto/1080p/720p/custom Mbps; warns or blocks when it would force a DV transcode), prefer HDR/DV on HDR displays, P7 handling (Convert to 8.1 [default] / HDR10 base layer), FEL handling (Drop residual [default] / Curve-fold [only if licensed]), autoplay next, resume behavior, skip intro (Off/Ask/Auto), skip credits (Off/Ask/Ask+Next), default speed, default volume, auto-PiP mode (Off/Space switch/Focus loss/Both), prevent sleep while playing, preload next episode (P1), audio mode (E-AC-3/Atmos stream copy when possible, TrueHD/DTS decode to PCM; height rendering only if licensed/available). |
| **Subtitles & Audio** | Preferred subtitle language, forced/default behavior, subtitle styling (size, weight, background opacity, position), preferred audio language, downmix/volume boost notes, burn-in warning. |
| **Network & Sync** | Connection preference (Auto/Prefer local/Prefer remote/Allow relay), live connection diagnostics, sync status (pending count, last confirmed, Failed items with Retry), force sync now, refresh servers, clear caches, conflict/retry notes. |
| **Downloads** | Download folder, default quality/version, Wi-Fi-only-equivalent policy for expensive networks, active/completed management, storage usage, Clear finished. |
| **Library & Privacy** | Hide watched from Home, show spoilers (episode overviews), save local history toggle (does not disable required server sync unless separately turned off), local search history, clear local data, diagnostics export (redacted). |
| **About** | Version, build, credits (SwifTube design inspiration, MIT; Plezy/research acknowledgments if applicable), open-source licenses, privacy statement, links. |

### 2.4 Player presentation states

Port SwifTube's state machine and geometry approach, not its exact YouTube-specific code:

- **Inline:** 16:9 shell with rounded 14 pt corners inside the Player page; controls auto-hide after pointer inactivity; hover/tap reveals a bottom scrim + glass capsule.
- **Mini player:** leaving a playing/paused Player page docks the surface in the bottom-right with the same measured morph (frame, corner radius, shadow, chrome cross-fade), hover controls expand/close, click toggles play/pause, upward scroll on the Player page minimizes with the pull-confirm gate, downward scroll on the mini restores. Restoring returns to the Player route (or pushes it if the user navigated elsewhere), preserving the underlying browsing stack.
- **Theater (windowed):** the player expands to the content width, details and queue slide below; optional page dimming and eye-button popover with strength slider (Off/Ask/Auto handled independently).
- **Dynamic Theater Mode (P1):** shrink the window's bottom edge to the video viewport when the pointer leaves the detail area; restore on hover/focus change; never persist the shrunk frame. Deferred until core presentation is stable.
- **Full-screen stage:** black backdrop, rounded stage corners, chrome fades in on pointer movement, Esc exits; F toggles player full-screen while Fn+F toggles native window full-screen. Rounded corners and black backing are handled exactly as SwifTube's `AppWindowMetrics` rules to avoid antialias hairlines.

### 2.5 Keyboard, menus, and automation

- **Player (SwifTube-compatible unless noted):** Space/K play/pause; ←/→ 5 s; J/L 10 s; ↑/↓ volume; 0–9 percentage jumps; −/+ speed; `,`/`.` step 1 s (P1); M mute; C subtitles; **A audio tracks (new)**; P PiP; I mini player; T theater; F full-screen; Esc exit; **Shift+S skip intro when a marker pill is active (new)**; **N next episode (new)**.
- **Navigation:** ⌘F search, ⌘[ / ⌘] back/forward, ⇧⌘H Home, ⌥⌘S toggle sidebar (SwifTube pattern; no tab shortcuts), ⌘R refresh, ⌘, settings; optional ⌘1… library shortcuts are P1.
- **Menus:** App (Settings, Switch User, Sign Out), File (Download if available, Close Window), Edit, View (Sidebar, Theater, Full-screen, Mini Player), Navigate (Home, Search, History, Watchlist, Playlists, Downloads, Back/Forward), Playback (Play/Pause, Skip, Subtitles, Audio, Speed, PiP), Window, Help (Keyboard Shortcuts, Playback Info).
- **Search menu:** native menu-bar Search with recent searches (SwifTube pattern).
- **URL scheme:** `amberclad://open?key=...`, `amberclad://play?key=...`, `amberclad://search?q=...`, `amberclad://settings?section=...`, `amberclad://history`, `amberclad://downloads`, `amberclad://watchlist`. Keys resolve within the active server; links fail gracefully with a toast if the item is unavailable.
- **Copy Link:** builds a shareable Plex web link for the item when the server's web host is known, plus the deep link; includes timestamp for episodes/movies.

### 2.6 Feature priority matrix

| Priority | Feature |
| --- | --- |
| **P0 — 1.0 required** | Plex JWT PIN auth + refresh; server discovery/fallback; Home user picker + switching; per-server token exchange; Keychain; Home hubs; library browse/sort/filter; search + recents; Movie/Show/Season/Episode pages; collections/playlists browse + play; AetherEngine playback host (MKV/containers, P7→P8.1, audio copy/bridge/decode, subtitles) + Plex Direct Stream/Transcode HLS fallback; HDR10, HLG, native DV P5/P8.1/P8.4, P7→P8.1, Atmos stream-copy/TrueHD-DTS decode per §1.3; subtitles/audio tracks; play queue; autoplay next; intro/credits markers when available (Pass-gated); resume/start over; PiP + auto-PiP; Now Playing/media keys; mini player; theater/full-screen; playback info; full watch-state sync; mark watched/unwatched; history; **offline downloads + offline playback + queued sync (Plex Pass available; required)**; settings core; keyboard/menus/URL scheme; offline cache + status. |
| **P1 — target for 1.0 or first update** | Watchlist; playlist create/edit; skip intro/credits auto mode; subtitle styling; shuffle; sleep timer; trickplay scrub thumbnails; person page; Dynamic Theater window shrink; preload next episode; rich history; AirPlay via AVPlayer where it works; FEL curve-fold only if license-reviewed. |
| **P2 — later** | Music/photo libraries; iOS/tvOS clients; multi-window; Plex Discover/watchlist extras; Safari extension; widgets/Shortcuts intents; in-app updater; AV1 Dolby Vision (P10.x), HDR10+ / TrueHD height rendering if licensing and platform support permit. |

---

## 3. Technical Architecture

### 3.1 Targets and module map

Keep the app a single macOS target plus a local Swift package for the testable core. The package has no AppKit/SwiftUI imports, which keeps the domain portable to a future iOS/tvOS client and makes unit tests fast. The core has **no third-party dependencies**. The playback stack uses **AetherEngine** (Swift Package Manager, macOS 14.4+, Swift 6.4/Xcode 27 toolchain; pinned `7.86.0`, currently resolving FFmpegBuild 4.2.2, LibDovi 2.2.0, SMBClient 0.3.1) with dynamically linked LGPL FFmpeg frameworks; Phase 0 confirmed the license/default traits and a working live playback harness, while the sandboxed-app/perf gate remains.

| Target / module | Responsibility | Depends on |
| --- | --- | --- |
| `Amberclad` (app) | SwiftUI/AppKit shell, design system, routes, feature views, player chrome/presentation, menus, Settings, onboarding | `AmbercladCore`, `PlaybackHost` |
| `PlexKit` (core target) | Plex JWT/legacy auth + refresh, resource discovery/token exchange, Home users, typed server endpoints, DTOs, tolerant JSON/XML decoding, client identity/headers, connection selection, device profile and playback decisions, play queues, timeline/scrobble requests, SSE/WebSocket notifications | Foundation, CryptoKit |
| `PlaybackKit` (core) | `PlaybackPlan`/`EngineLoadPlan` (source URL/headers/options selection), marker logic, subtitle (SRT/VTT/ASS) policy, session state machine, track/version selection policies, playback diagnostics model | Foundation, `PlexKit` models |
| `SyncKit` (core) | Watch-state model, outbox, coalescing rules, session tracker, watch policy/thresholds, reconciliation, retry/backoff clock, per-user scope | Foundation, `PlexKit` models |
| `AmbercladStore` (core target) | SQLite wrapper/migrations, repositories for cache/watch/outbox/history/downloads/search, Keychain token vault abstraction | Foundation, SQLite3 |
| `PlaybackHost` (app target) | Owns one long-lived **`AetherEngine`** and one persistent **`AetherPlayerView`**, bridged to `PlaybackCoordinator`; wraps published state/format/route/audio/error properties, `load`, `seek`, `reloadAtCurrentPosition`, `PictureInPictureSession`, Now Playing opt-ins, and a persistent surface container for the presentation coordinator | `AetherEngine` SPM package, `PlaybackKit`, AVKit/Combine |
| `AmbercladCoreTests` | Swift Testing tests for pure core logic with recorded fixtures and deterministic clock/IDs | Core targets |
| `AmbercladTests` / `AmbercladUITests` | App-level integration, presentation geometry, UI smoke tests | App target |

**Project generation:** `project.yml` + XcodeGen, mirroring SwifTube's workflow, with the generated `.xcodeproj` checked in. Recommended build settings: `SWIFT_VERSION = 6.0`, `SWIFT_STRICT_CONCURRENCY = complete`, `MACOSX_DEPLOYMENT_TARGET = 26.4` (recommended baseline; see §10.2), Apple silicon, hardened runtime on, App Sandbox with `com.apple.security.network.client` and **`com.apple.security.network.server` (required for AetherEngine's in-app loopback HLS server; any extra token-injecting proxy must bind strictly to 127.0.0.1/::1)** plus user-selected file access for downloads. `project.yml` declares `NSLocalNetworkUsageDescription`, `NSAppTransportSecurity` with `NSAllowsLocalNetworking`, the `amberclad://` URL type, and Keychain access. The confirmed 1.0 baseline is macOS 26.4+/Apple silicon; no pre-26.4 fallback is built. Because AetherEngine is statically linked SPM while FFmpeg ships as dynamic frameworks, verify hardened-runtime library validation and bundle embedding in the sandboxed app target during Phase 0b (the SPM `PlaybackProbe` CLI is unsandboxed; a sandboxed harness is still required).

**AetherEngine integration facts (verified 2026-12-24, still runtime-gated):** SPM only (`.package(url: "https://github.com/superuser404notfound/AetherEngine", from: "7.86.0")`); iOS/tvOS 17.4+, macOS 14.4+, visionOS, Catalyst; Swift 6.4/Xcode 27; library only ("No built-in UI"), with `MinimalPlayer`/`DemoPlayerMac` examples. It fetches remote HTTP(S) itself via `URLSession`/AVIOReader and sends `LoadOptions.httpHeaders` on every demux/segment request, so Plex part URLs + `X-Plex-Token` are supported directly (and its ingest fallback handles 401/403 cases where AVPlayer cannot authenticate). License: LGPL-3.0 plus an **App Store / DRM exception for binary distribution only**; source-code obligations remain (ship license/notices; if modified, publish modified source under LGPL-3.0; unmodified use keeps the app closed-source under the exception). Default build: FFmpeg dynamic LGPL-2.1+ frameworks, libdovi MIT, dav1d BSD-2, no GPL components. Patent-gated traits (`TrueHDObjectAudio`, `DTSXObjectAudio`, `DualLayerDolbyVision`, `DolbyVisionStillReshaping`, `DolbyVisionFelCurves`, `BitstreamMediaClock`) are **off by default**; `BitstreamMediaClock` is explicitly not for App Store builds, and `DualLayerDolbyVision` is not recommended for distributed apps. Phase 0 must verify sandbox operation with both network entitlements, hardened-runtime re-signing, Swift 6.4/Xcode 27 build, startup/CPU/memory, and actual Plex remote inputs.

**Phase 0b live findings (2026-12-24):** `Tools/PlaybackProbe` (AppKit) compiled and played four real Plex titles by loading original part URLs + `LoadOptions(httpHeaders:)` through AetherEngine: Ray Gunn (HEVC 4K HDR10 MKV → loopback, `.hdr10`, streamCopy), Interstellar (AV1 4K HDR10 MKV + Opus → loopback, `.hdr10`, bridged), The Crossing (AV1 1080p + Opus → loopback, bridged), Clone Wars (VC1 1080p + TrueHD → **software route**, decoded audio). First frame came ~1 s after load; 15–26 s runs advanced playhead smoothly. **AetherEngine owns the rendered layer inside `AetherPlayerView` and swaps internally** between `AVPlayerLayer` (native loopback/remote bypass) and `AVSampleBufferDisplayLayer` (software path); it also supplies `PictureInPictureSession(engine:)`, Now Playing opt-ins (`ownsVideoNowPlayingSession`, `ownsVideoNowPlayingCommands`, `ownsSoftwareNowPlaying`), `$videoFormat`, `$videoRoute`, `$audioDelivery`, and `$errorInfo`. Amberclad must not create its own AVPlayerLayer/PiP controller; the persistent surface is an `AetherPlayerView` moved across portal containers and bound once to the single engine. Still pending in Phase 0b: sandboxed harness with network entitlements, PiP/Now Playing/corner-mask tests, subtitles, seeking/reload, DV fixtures, HDR EDR measurements, performance/teardown soak.

**Folder layout (suggested):**

```
Amberclad/
  project.yml
  docs/
    PLAN.md
    SWIFTTUBE-ANALYSIS.md
  Amberclad/
    App/                 # AmbercladApp, AppDelegate, RootView, AppModel, Route, Commands, Theme
    DesignSystem/        # glass helpers, buttons, chips, cards, scroll fades, toasts, state views
    Features/
      Onboarding/
      Home/
      Library/
      Detail/
      Search/
      Player/            # PlayerPage, PlayerChrome, ScrubBar, UpNextRail, SurfacePortal, PresentationCoordinator
      Playback/          # PlaybackHost (AetherEngine adapter), engine bridge, presentation coordinator hookup
      History/
      Playlists/
      Downloads/
      Settings/
    Resources/           # Assets, localizations, license notices
  Packages/AmbercladCore/
    Sources/{PlexKit,PlaybackKit,SyncKit,AmbercladStore}/
    Tests/...
  AmbercladTests/
  AmbercladUITests/
```

### 3.2 Data flow, state ownership, and concurrency

- **UI state:** one `@MainActor @Observable AppModel` per window owns the route stack, sidebar state, active session/profile, toasts, search state, and player presentation. Feature views own their own view-local loading state and talk to repositories/use cases, not directly to `URLSession`.
- **Scope object:** `SessionScope = (serverID, homeUserUUID)` is the key for every cache entry, watch-state row, outbox row, download, and in-memory subscription. Switching user/server changes the scope, stops active playback after flushing, and tears down/recreates scoped stores. UI views observe a scoped `LibraryModel`/`PlayerModel`, so stale-scope data cannot paint after a switch.
- **Networking:** `PlexAPIClient` is a `Sendable` value/actor wrapper around a dedicated `URLSession` (ephemeral configuration, no cookie store, custom timeouts). Requests are typed endpoints with a single builder that injects identity headers, token, and language. Retries apply only to idempotent requests; playback decisions and timeline sends have explicit retry policies.
- **Persistence:** `AmbercladStore` owns SQLite on a dedicated actor/queue; UI reads immutable snapshots or `@Observable` projections refreshed from the store. No SQLite calls on the main thread. Migrations are versioned with `PRAGMA user_version`.
- **Sync:** `SyncEngine` is an actor per active scope. It serializes all watch-state writes (timeline, scrobble, unscrobble, metadata reconciliation) so no two requests for the same scope race. Its API is intent-based (`playbackStarted`, `progress`, `paused`, `stopped`, `markWatched`, `markUnwatched`, `reconcile`), not raw endpoint calls.
- **Playback:** `PlaybackCoordinator` (`@MainActor @Observable`) owns the logical `PlaybackSession`, the **`PlaybackHost`/one long-lived AetherEngine**, queue navigation, and presentation state. AetherEngine publishes state/format/route/audio/error/clock properties; `PlaybackHost` bridges them into an `AsyncStream<PlaybackEvent>` (ready, time, playing/paused/seeking/rebuffering/stalled, ended, errorInfo, videoFormat, videoRoute, audioDelivery, tracks) for the coordinator, which forwards semantic events to `SyncEngine` and updates chrome. The persistent `AetherPlayerView` is bound once and moved across portals.
- **Determinism for tests:** inject `Clock`, UUID generator, sleeper, and a fake `PlaybackHost`/engine transport into `SyncEngine`/`PlaybackCoordinator`. Core logic must compile and pass tests without a network, a server, or real time passing.
- **Logging:** structured `Logger` categories (`auth`, `connection`, `library`, `playback`, `sync`, `downloads`) with a token-redacting formatter; diagnostics export produces a redacted text/JSON report.

### 3.3 Persistence, caching, and credentials

**Storage split:**

| Data | Store | Rationale |
| --- | --- | --- |
| Ed25519 signing key, Plex account JWT/legacy tokens, Home-user account tokens, per-server access tokens | **Keychain** (`kSecAttrAccessibleAfterFirstUnlock`) | Bearer/signing credentials; never in SQLite, logs, URLs, crash reports, or diagnostics |
| Client identifier (UUID), settings, last selected server/user IDs | `UserDefaults` (versioned, tolerant decode like SwifTube) | Non-secret, small; settings blob survives upgrades with defaults for missing keys |
| Library/hub/search/metadata cache | SQLite `cache` table (scope, key, JSON payload, ETag, fetchedAt, expiresAt, lastAccessedAt, byteSize) | Stale-while-revalidate; instant launch; offline browsing; LRU-evictable |
| Watch state mirror | SQLite `watch_state` (normalized, keyed by scope + ratingKey, includes server-confirmed snapshots) | Fast progress bars, watched badges, offline writes, conflict resolution |
| Outbox | SQLite `sync_outbox` | Durable across quit/crash; coalescing; settle/confirmation; retry metadata |
| Local history | SQLite `local_history` (soft-delete tombstones) | Per-playback event log merged with server metadata; independent of server history completeness |
| Search history | SQLite `search_history` | Local only |
| Downloads | SQLite `downloads` + files under the chosen download folder (security-scoped bookmark) | Resume/verify offline files |
| Server connection cache | SQLite `servers` / `server_connections` | Reconnect on LAN when plex.tv is unreachable; remember relay vs local |

**Cache keys:** human-readable namespace + parameters, e.g. `home.hubs|library=all`, `library:1|sort=titleSort:asc|start=0:size=100`, `item:12345|include=...`. Include a schema/version prefix and client-profile version where responses depend on capabilities. Tokens are never part of keys. On Home user switch, scoped entries are invisible by construction.

**Caching policy:**

- **Render cached, then refresh** for Home hubs, library first pages, item metadata, watch state. Show a subtle stale indicator only when refresh fails.
- **TTL guidance:** Home hubs 60 s; library/item/search 5–15 min; playlists 5 min; item details 24 h; negative responses 30 s. On mutation (scrobble, playlist edit, download), invalidate dependent keys (Home hubs, history, item).
- **Offline:** serializers fail into cache reads; mutations enqueue; cached payloads are schema-versioned. A corrupt cache entry is dropped without crashing; migrations run on launch in a transaction.
- **Eviction:** metadata `cache` is LRU-evicted with a configurable budget (default ~250 MB) using `last_accessed_at`/`byte_size`; image disk cache is bounded (default ~1 GB) with periodic pruning; watch state, outbox, local history, and downloads live outside the evictable cache and are removed only by explicit user actions/sign-out.
- **Images:** a dedicated `PlexImagePipeline` actor using `URLSession` + token headers, ImageIO downsampling to target pixel size, `NSCache` memory cache, and a bounded disk cache keyed by URL + artwork version (not token). Artwork paths from Plex are built with the session's token but never persisted with tokens embedded. Grid cells cancel requests with `.task(id:)`. Server-side `/photo/:/transcode` resizing can reduce transfer for grids; high-res art for hero/detail.
- **SQLite reliability:** WAL mode, `synchronous=NORMAL`, foreign keys ON, `busy_timeout`, prepared statements, explicit transactions for outbox mutations. Keep a single writer connection to avoid `SQLITE_BUSY` under sync + download load.

The full proposed schema is in Appendix B.

---

## 4. Plex Integration Architecture

### 4.1 Identity and token model

Five credentials/scopes must never be conflated (the official Plex API OpenAPI v1.2.5 is the contract; see §11.5):

| Item | Lifetime / source | Storage | Used for |
| --- | --- | --- | --- |
| **Client identity** | Install lifetime: stable UUID + Ed25519 signing keypair (`kid`) | Keychain + UserDefaults | `X-Plex-Client-Identifier`; PIN/JWT `iss`/`kid`; device registration. A new identifier raises a new-device alert, so reuse one forever |
| **Plex account JWT** (current recommended auth) | 7 days; Ed25519-signed; refreshable via nonce | Keychain | Created by PIN exchange; sent as `X-Plex-Token` for account and resource calls; refreshed proactively and on 498 |
| **Legacy account token** (fallback only) | Until sign-out/revocation | Keychain | Legacy PIN flow + account calls if JWT endpoints are unavailable/changed; feature-flagged, Phase 0 preference |
| **Home-user account token** | Per managed user; from `POST /api/home/users/{id}/switch` (+ optional PIN) | Keychain per home user | Used to list/exchange resources for that profile. **Not sent directly to PMS**—using it against `/:/timeline` returns 401; it must be exchanged for per-server tokens |
| **Per-server access token** | `accessToken` from `/api/v2/resources` for the active Home user/server | Keychain keyed by `(account, home user, machineId)` | `X-Plex-Token` on every PMS request, SSE/WebSocket, and AetherEngine source headers |

The active **session scope** is `(machineId, homeUserUUID)`. A cache, queue, download, or network response is never used outside its scope. Watch state is per Plex account/user; tokens are per user **and** per server. The account JWT and Home-user account token are never sent to PMS when a server token exists; a shared server's `accessToken` is used only for its target resource.

### 4.2 Authentication and Home-user lifecycle

**Initial sign-in (JWT PIN flow, recommended):**

1. Generate/load the persistent client identifier and Ed25519 keypair; derive `jwk` (`kty: OKP`, `crv: Ed25519`, public `x`, `kid`, `alg: EdDSA`).
2. Create a strong PIN: `POST https://clients.plex.tv/api/v2/pins` with identity headers and body `{"jwk": …, "strong": true}` → `{id, code, …}`.
3. Open `https://app.plex.tv/auth#?clientID={clientIdentifier}&code={code}&context%5Bdevice%5D%5Bproduct%5D=Amberclad` in the user's default browser (no embedded web view); show the code in large monospaced text with Copy and “Open Plex again.” (A 4-character alphanumeric PIN variant uses `https://plex.tv/link/?pin=<code>`; verify which UX the server returns.)
4. Poll `GET https://clients.plex.tv/api/v2/pins/{id}?deviceJWT={signedDeviceJWT}` roughly once per second with bounded backoff. The device JWT is EdDSA-signed with the stored key (`{kid, alg: EdDSA}` header; payload `{aud: "plex.tv", iss: clientIdentifier, iat, exp}`). `authToken` is null until claimed. Handle 498 (expired), 422 (signature/thumbprint), and cancellation/expiry clearly.
5. On success, store the returned 7-day JWT in Keychain. Refresh with `GET https://clients.plex.tv/api/v2/auth/nonce` (nonce valid ~5 minutes, rate-limited—handle 429) then `POST https://clients.plex.tv/api/v2/auth/token` with a device JWT containing `{nonce, aud: "plex.tv", iss: clientIdentifier, iat, exp}` → new `auth_token`; refresh proactively before expiry and on 498/401.
6. Fetch account/profile and Home users (`GET https://plex.tv/api/home/users`, XML; parse with a focused XML reader or request JSON if supported); if the account has Plex Home profiles, present the picker. Selecting a managed user calls `POST https://plex.tv/api/home/users/{userId}/switch` (with `pin` when required by the target user/admin rules) → that user's account token. Then fetch `GET https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1` using the active profile's account token and store each server's returned `accessToken` (per-server token). For the account's own admin profile, resources can come from the account JWT.
7. Probe server candidates using the per-server token, select the active server, load libraries/caches, and enter Home.

**Legacy fallback:** `POST https://plex.tv/api/v2/pins?strong=true` → poll `GET https://plex.tv/api/v2/pins/{id}` → `GET https://plex.tv/api/v2/user` validation. Keep it behind a feature flag only if Phase 0 shows JWT endpoints are blocked/unstable on the target accounts; do not run both flows concurrently.

**Managed-user volatility:** Plex briefly stopped returning managed-user tokens from the switch endpoint in March 2026, then reverted with stated intent to change it later (python-plexapi #1598; Plex forum security thread). The app must treat Home switching and token exchange as fallible, isolate the exchange step, surface re-auth on 401/403, and never assume a cached managed-user token stays valid indefinitely.

**Switching Home user (runtime):**

1. Stop active playback, briefly attempt to flush timeline/scrobble with the old server token, then freeze the old scope's outbox.
2. Close notification streams, cancel scoped tasks and image loads, and clear in-memory scoped models.
3. Acquire the target profile's account token (via switch + PIN if required; online unless a non-protected cached profile token exists), then fetch/exchange resources for that profile to obtain per-server access tokens. Record token expiry; offline switching requires a cached profile token/server token and is blocked for PIN-protected profiles.
4. Rebuild scoped stores with the target profile's per-server tokens, reconnect notifications, and render cached-then-refreshed Home.
5. If the switch fails/cancels after playback was stopped, restore the previous scope and surface the error.

**Sign-out:** confirm; stop playback; best-effort flush with a short timeout; call the sign-out endpoint (`DELETE https://plex.tv/api/v2/users/signout`, community-verified; confirm exact behavior in Phase 0) with the account token if available; delete all Keychain credentials (Ed25519 key, JWTs, profile/server tokens); wipe scoped SQLite rows and downloads per the confirmation choice; reset to onboarding. A local wipe alone does not revoke a stolen token—UI notes how to remove the device in Plex settings.

**Token failure handling:** a 498/401 triggers JWT refresh/re-exchange and one retry; repeated 401/403 parks the affected server/profile (never treat 401 as “no results”), pauses sync, surfaces re-auth, and preserves non-secret outbox/watch data. Refresh failures do not loop infinitely; the account JWT refresh is rate-limited by the nonce endpoint.

### 4.3 Server discovery and connection management

- **Source of servers:** `GET https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1` with the profile's account token. Each resource has `clientIdentifier` (= server `machineIdentifier`), `name`, `accessToken` (per-server token used on PMS calls), `owned`, `ownerId`/`sourceTitle` (shared), `provides` (comma list; filter for `server`), `presence`, `relay`, `httpsRequired`, `dnsRebindingProtection`, `natLoopbackSupported`, `publicAddressMatches`, and `connections[]` with `{address, port, protocol (HTTP/HTTPS), uri, local, relay, IPv6}`. Prefer local → remote → relay, HTTPS → HTTP, IPv4 → IPv6; treat local connections for non-owned/shared servers cautiously (python-plexapi skips them by default) and verify in Phase 0.
- **Probing:** for each server candidate, issue a lightweight authenticated request with the server token and a short timeout (bounded parallelism). `GET /` or `/media/providers` returns `machineIdentifier`/version/owner features; verify the machine ID matches the resource before trusting the response. Measure latency and record success/failure; never send the account JWT to an unverified candidate host—only the per-server token for that resource.
- **Ranking & failover:** prefer healthy local HTTPS, then local HTTP (if allowed), then remote direct HTTPS, then relay; among equal classes prefer lowest recent latency. Remember the winner per `(server, user)`; allow manual override ("Prefer local" / "Prefer remote" / "Allow relay"). On transport errors/timeouts/5xx, mark the connection unhealthy, fail over once for idempotent requests, and re-probe on network-path changes, app activation, and periodically. A 401/403 parks the server until credentials change; other 4xx park for the session; transport failures use exponential backoff (2–60 s). Never treat 401 as an empty library.
- **Relay:** show in Playback Info and Network settings; warn before playback when relay-only (Plex relay has limited bandwidth and will force low-bitrate/transcode for HDR content); respect a user's "Allow relay" off setting. Exact relay URI format/limits are Phase 0 fixtures.
- **Local network privacy and ATS:** include `NSLocalNetworkUsageDescription`; configure ATS narrowly (`NSAllowsLocalNetworking`; no blanket arbitrary loads). Prefer `plex.direct` HTTPS hostnames with valid certificates; exact certificate-trust rules for third-party clients are Phase 0 checks. Treat local HTTP as an explicit fallback; never silently downgrade a remote host.
- **LAN discovery (optional):** GDM `M-SEARCH * HTTP/1.0` to `239.0.0.250:32414` / subnet broadcast:32414 (and HELLO/BYE on 32413) can supplement plex.tv discovery on the LAN; it is optional and not required for 1.0. Server ports: TCP 32400 (required), UDP 32410/32412/32413/32414.
- **Offline/local-only mode:** cache server candidates and tokens so a previously authorized client can reconnect on the LAN even when plex.tv is unreachable; re-probe cached candidates and keep playback/history available. Plex.tv unreachable blocks onboarding and uncached Home-user switches; existing scoped sessions continue on cached data. Note the account JWT expires after 7 days and refreshing it needs the nonce endpoint; per-server `accessToken` lifetime/revocation is a Phase 0 check—if server tokens remain valid, LAN playback works offline beyond JWT expiry, otherwise the UI must explain re-authentication is required. Optional admin diagnostics may read `/myplex/account` remote-access state; it is not required for playback.

### 4.4 Request, decoding, and endpoint conventions

- **Transport:** one `PlexTransport` actor per scope wraps a dedicated `URLSession` (ephemeral, no cookie jar), the active base URL, connection failover, auth-header injection, request logging with token redaction, and typed error mapping (`unauthenticated`, `forbidden`, `notFound`, `relayFailure`, `server`, `transport`, `decoding`).
- **Contract source:** the official **Plex Media Server OpenAPI v1.2.5** (`https://developer.plex.tv/pms/`, fetched 2026-12-24) is the primary contract; community measurements (plx-native on PMS 1.43.x) fill gaps and note where the spec is wrong. Prefer provider-advertised feature keys from `GET /media/providers` (`timeline`, `scrobbleKey`, `unscrobbleKey`) over hard-wiring paths, with the known endpoints as fallback.
- **Identity headers:** every Plex request carries the truthful product identity: `X-Plex-Client-Identifier` (required), `X-Plex-Token` (server token on PMS), `X-Plex-Product`, `X-Plex-Version`, `X-Plex-Platform`, `X-Plex-Platform-Version`, `X-Plex-Device`, `X-Plex-Model`, `X-Plex-Device-Vendor`, `X-Plex-Device-Name`, `X-Plex-Marketplace`, and optionally `X-Plex-Language`. Official clients also send `X-Plex-Provides`/`X-Plex-Device-Screen-Resolution`/`X-Plex-Features: external-media,indirect-media`; their semantics are unverified—do not copy blindly. Never spoof an official Plex client or bundle Plex trademarks/assets. Plex accepts all `X-Plex-*` headers as query parameters too, which is a fallback for AVPlayer/edge requests where headers are hard.
- **Format and quirks:** request `Accept: application/json` on REST (PMS defaults to XML; some legacy endpoints such as `/api/home/users` return XML). `MediaContainer` responses use optional attributes; typed `Codable` DTOs ignore unknown keys and defaults, and a dynamic JSON value type handles variable hubs. For background metadata re-reads send `skipRefresh=1` (measured 138–948 ms vs slower full refresh). **Search errors can return HTML**, and some endpoints return HTMLError pages with 200/4xx—decode failures must be classified, not shown as raw errors. WebSocket/SSE payloads are parsed per Phase 0 captures.
- **Dates/durations/thresholds:** Plex mixes epoch seconds, milliseconds, and human text. Watch thresholds and play behavior are server settings (`LibraryVideoPlayedThreshold` default 90%, `LibraryVideoPlayedAtBehaviour` default 3 = earliest of threshold/first credits marker, `OnDeckWindow` default 16 weeks) read via `/:/settings` or `/:/prefs`; cache the accessible values and fall back to measured defaults if the viewer lacks permission. Encode in `WatchPolicy`, not scattered literals.
- **Endpoint coverage (exact paths/params in Appendix D, Phase 0 fixtures):** account/auth/JWT refresh; resources; Home users/switch; server identity + `/media/providers`; promoted/section/continue-watching hubs; library sections and items (paging requires both Start+Size; sort/filter via server-declared metadata and fail-closed validation); item metadata with `includeMarkers`, `includeChapters`, `includeExtras`, `includeGuids`; children/leaves; related/extras; DOVI stream fields; search (`/hubs/search` mixed `Directory`/`Metadata` results or `/library/search`); collections/playlists; play queues; universal decision/start/stop; subtitle stream selection (`PUT /library/parts/{partId}`) and subtitle search; timeline/scrobble/unscrobble; events/notifications; optional watchlist/downloads/history endpoints.
- **Contract tests:** every endpoint has recorded fixtures (redacted) and a request snapshot test, tagged with the server version. Validate against at least the current stable PMS (1.43.x era) and one older release; tolerate missing fields and newer extra fields.

### 4.5 Client profile and playback decision inputs

The Plex universal transcoder decides Direct Play / Direct Stream / Transcode from the client profile plus request parameters. Amberclad builds that profile from **actual engine capabilities**, not marketing claims:

- playback capabilities (AetherEngine original-part ingest with FFmpeg demux — native loopback remux and software routes — or `Plex server compatible` with MP4/HLS only) and engine version;
- containers and codecs the pipeline can accept/decode (MKV, MP4, MOV, MPEG-TS, etc.; H.264, HEVC Main10, AV1 where supported; audio codecs; PGS/ASS/SRT/VTT subtitles; conversion capabilities);
- max resolution, bit depth, frame rate, HDR formats (HDR10, HLG), Dolby Vision profiles (5, 8.1, 8.4 native; 7 only via client-side P8.1 conversion if enabled); read `Stream.DOVIPresent/DOVIProfile/DOVILevel/DOVIVersion/DOVIBLPresent/DOVIELPresent/DOVIRPUPresent/DOVIBLCompatID` from full metadata for labels/planning (community-measured, full-detail only);
- supported output protocols (direct part URLs for AetherEngine ingest, Plex HLS/fMP4), subtitle modes (sidecar/render/burn-in capability);
- user settings: streaming mode, quality cap, P7/FEL policy, connection location (LAN vs WAN), bandwidth estimate/relay state;
- the per-playback session identifier and play queue item identifier.

The compiled profile is deterministic and versioned (`DeviceProfile.version`), unit-tested as golden strings, and sent as `X-Plex-Client-Profile-Name: generic` plus a URL-encoded `X-Plex-Client-Profile-Extra` whose directives are joined by `+`. **Phase 0b live-verified directive set:** Plex Web 4.162.1 (inspected from the server's own web bundle) sends only `add-transcode-target(...)` and `add-limitation(...)`; `add-direct-play-profile(...)` — though listed in some references — was **ignored by PMS 1.43.6** (decision unchanged) and is never sent by Plex Web, so do not rely on it for direct-play capability. `replace=true` on `add-transcode-target` is accepted in MDE decision requests but causes **HTTP 400 in legacy (no-`hasMDE`) decision requests** (Phase 0b live). **There is no Plex decision parameter or profile axis for Dolby Vision**; `video.dovi.*` limitations are ignored by PMS 1.43.2. HDR10 capability is expressed via `colorTrc`/bit-depth limitations (exact official strings are Phase 0 fixtures). A video *copy* in a remux preserves the DOVI configuration record; a re-encode (including burn-in) does not. Plex decision codes include 1xxx success, 2xxx general / 3xxx direct-play / 4xxx transcode errors; `2000`/`2003` report “DoVi (Profile 5) color space is not supported” for untranscodable DV and `4005` “no conversion profile found” — surface the server's text. **For Dolby Vision sources, the planner never selects Plex video transcode**; it ensures the original is loaded into AetherEngine or delivered by a DV-preserving path verified in Phase 0. If a quality cap, relay, or bandwidth limit would force a video transcode of DV, the planner returns an explicit warning/blocking state and offers an SDR version, original playback, or an explicit opt-in transcode fallback—never a silent DV-to-SDR transcode. If the server rejects or mis-parses a profile, fall back to a conservative profile, log a redacted diagnostic, and surface the reason.

### 4.6 Server-side playback lifecycle

1. **Resolve item + version.** Fetch/have full metadata with `Media` versions, `Part`s, streams, markers, and external IDs. Pick the requested version (or auto-best compatible); keep the decision and version visible in Playback Info.
2. **Create or select the play queue.** `POST /playQueues?type=video&uri=server://{machineId}/com.plexapp.plugins.library/library/metadata/{ratingKey}[&key={episodeRatingKey}][&shuffle=0][&repeat=0][&continuous=1][&onDeck=1]` (identity headers required). For an episode, `continuous=1` returns the rest of the show with full `Media`/`Part` data, so Up Next needs no extra requests. Track `playQueueID`, `playQueueItemID` (true item identity—queues can repeat ratingKeys), `playQueueSelectedItemID/Offset`, `playQueueTotalCount`, `playQueueVersion`, and `playQueueLastAddedItemID` (where Up Next starts). Fall back to a local queue if creation fails.
3. **Choose load source + plan.** Apply the planner decision tree from §5: default is the **original Plex part URL + `httpHeaders`** loaded into AetherEngine (native loopback remux or software path); request a Plex decision only when a Plex HLS/Direct Stream/Transcode source is being considered (non-DV bandwidth caps, PGS burn-in fallback, or explicit opt-in). Never video-transcode DV. Build the decision request with `X-Plex-Client-Profile-Name: generic`, encoded `X-Plex-Client-Profile-Extra`, version/part indices, product identity, session identifier, quality cap, audio channel count, and location (`lan`/`wan` per connection kind).
4. **Request the decision.** `GET /video/:/transcode/universal/decision` with `path` = the raw item key `/library/metadata/{ratingKey}` (**unencoded slashes — percent-encoded `%2F` or a part key both 400 on PMS 1.43.6**), `mediaIndex`, `partIndex`, `protocol=http|hls`, `directPlay`, `directStream`, `directStreamAudio`, `location`, bitrate/resolution caps, and subtitle burn/text mode. **Phase 0b live-verified rules:** `hasMDE=1` requires `mediaIndex` and rejects `partIndex=-1` (use `partIndex=0` or omit; without `hasMDE`, `-1` is fine); directives must not carry `replace=true` in legacy (no-`hasMDE`) mode; and PMS 1.43.6 **rejects Mac-like (`Mac`/`macOS`/`mac`) or `Linux` platforms with 400** on every decision request (Windows/iOS/Android/tvOS accepted) — claim a supported platform for decision calls or skip the decision. Parse the verdict fields: legacy mode returns profile-sensitive `directPlayDecisionCode`/`transcodeDecisionCode`/`generalDecisionCode` with reason text (`3000` = no direct-play profile for the claimed profile; `1001` = "Conversion OK"); MDE mode (`hasMDE=1`) returns `mdeDecisionCode` + a `decision` attribute on `<Part>` (server-delivery decision; profile-insensitive on 1.43.6). Codes: `1xxx` success; `2xxx`/`3xxx` direct-play or general failures such as DV color-space errors; `4xxx` transcode errors. For DV, confirm the path preserves DV metadata; use the engine's original-part path or stop with an explanation. **Do not send `subtitleStreamID` in the decision** (it is ignored); stream selection is stored per user/part with `PUT /library/parts/{partId}?allParts=1&audioStreamID=&subtitleStreamID=` before the decision/start.
5. **Start playback.** Original source: hand the part URL (e.g., `/library/parts/{id}/{stamp}/file.mkv`, byte-range 206 verified) to AetherEngine with `X-Plex-Token`/identity headers via `LoadOptions.httpHeaders` — the engine picks the native loopback or software route and reports it (verified for four titles in Phase 0b). Plex HLS/transcode (non-DV only, or explicit opt-in fallback): start `/video/:/transcode/universal/start.m3u8` (or `.mp4`/`.mkv`) with the same decision params plus the unique `session` UUID and `X-Plex-Session-Identifier`; then load the manifest URL into the same engine. Sessions are header-identified (no registration call). Start at the resume offset (or 0/start over) and emit the first `playing` timeline (`POST /:/timeline`).
6. **Manage the session.** Keep the transcode session ID (if any), engine load/session identifiers, heartbeat timeline reports, and queue item ID in the logical `PlaybackSession`. On engine load failure, stop/clean up the engine session and any server transcode session, then retry per policy.
7. **Switch quality/version.** Preserve logical session ID, playhead, play intent, and scrobble state. Tear down the old engine load and any transcode session; create a new `EngineLoadPlan`; resume at the preserved playhead; report an immediate timeline. If the switch fails, keep the previous stream if still alive or show a retry card with the last good plan.
8. **Finish.** On end/stop/exit: send `stopped` timeline (with `continuing`/`updated` as applicable), confirm completion according to the measured watched rule (threshold playing report vs explicit scrobble—never both), stop any transcode session and the engine session (or dock to mini player without finishing), and advance the queue after the completion intent is recorded.
9. **Error mapping.** Distinguish transport failure, auth failure, missing media/version, unsupported by engine, ingest/remux failure, decision/transcode start failure, engine decode failure, and playback stall. Each error carries actionable retry options (Try Again, Lower Quality, Switch Version, Change Connection, Copy Diagnostics).

### 4.7 Plex Pass, account-tier, and API-drift realities

- **Plex Pass / policy gates (as researched 2026-12-24; reconfirm live; Plex Pass confirmed available on the test server):** free accounts include browsing, playback (software transcode), timeline/watch-state sync, scrobble, play queues, collections, Plex Home managed users, live-TV viewing with a tuner, and remote access to your own server. Plex Pass gates intro/credits **detection** on the server admin and **skipping** on the viewer account (or a Plex Home whose admin has Pass), downloads/sync, hardware transcoding, DVR, trailers/extras, webhooks, and more; a Remote Watch Pass covers remote streaming only. Check the viewer feature flags (`GET https://plex.tv/api/v2/features`) and server `/media/providers` owner features; explain server-returned restrictions instead of showing generic errors. Do not hard-code an entitlement matrix—policies change.
- **Dolby Vision is not a reliable Plex server feature:** Plex Media Server has no Dolby license to transcode/tone-map DV. DV P5 sent to a Plex video transcode produces wrong colors or fails with "DoVi (Profile 5) color space is not supported" (code 2000/2003); P8/P7 may fall back to HDR10/HLG or fail; Plex cannot convert P7 to P8.1. Plex's MKV→MP4/HLS remux copies the video bitstream, but reports show DV presentation failing (TV not switching to DV, black video after direct stream) and some remuxes dropping the RPU entirely. Never rely on Plex to tone-map DV or convert P7; prefer loading the original part into AetherEngine or a DV-preserving path verified in Phase 0.
- **Unofficial/evolving surface:** the official OpenAPI spec (developer.plex.tv/pms/, v1.2.5) covers much of the PMS API but is wrong in places (search response shape, eventsource param, websocket path, subtitle details), and Plex changes account APIs (e.g., the March 2026 managed-user token change, new JWT auth). Keep all paths/params in `PlexKit`; use provider feature keys; validate sort/filter names (unknown filters are silently ignored—fail closed); ship diagnostics with PMS version, decision code/text, and profile version; treat community-measured behavior as fixtures to verify on the test server.
- **No content piracy features:** the client only accesses the user's authorized Plex account/servers; it does not bypass Plex Pass, DRM, or access controls.

---

## 5. Playback Architecture and HDR/Dolby Vision Plan

### 5.1 Persistent surface and the AetherEngine boundary

SwifTube's biggest playback asset is structural: one persistent player surface moved between portal hosts, with playback continuing through every presentation change. Amberclad keeps that principle, but **AetherEngine owns the rendered layer**: inside a persistent `AetherPlayerView` it hosts and swaps between `AVPlayerLayer` on the native route (loopback HLS or remote bypass) and `AVSampleBufferDisplayLayer` on its software decode route (e.g., VC1/TrueHD). Amberclad therefore does **not** create its own `AVPlayerLayer` or `AVPictureInPictureController`; it owns one long-lived `AetherEngine` and one persistent `AetherPlayerView` bound once, and the presentation coordinator moves that view across inline, stage, and mini-player containers.

```
PlayerPresentationCoordinator  (geometry, springs, portal moves, chrome opacity)
            │ moves / masks
            ▼
PlayerSurfaceHost (one NSView container, lives inline → stage → mini)
            └── AetherPlayerView (persistent, bound once to the engine)
                         ▲ engine swaps hosted layer per session/route
PlaybackCoordinator ── PlaybackHost ── AetherEngine
      │                                   ├── native route: AVPlayerLayer
      │                                   │     (loopback fMP4 HLS or remote bypass)
      │                                   └── software route: dav1d/FFmpeg decode
      │                                         + AVSampleBufferDisplayLayer
      ▼
EngineLoadPlan (planner output): source URL + httpHeaders + startPosition/options
      ├── Plex original part URL → AetherEngine ingest/remux (MKV, P7→P8.1, audio/subtitles)
      └── Plex HLS/direct URL → fallback / non-DV bandwidth conversion / explicit opt-in
```

- **`PlaybackHost` (app target)** owns the single long-lived `AetherEngine`, the persistent `AetherPlayerView` bound with `engine.bind(view:)`, and the `PictureInPictureSession(engine:)`. Because the host mounts the bare `AetherPlayerView` (not an `AVPlayerViewController`), it must set `engine.nativeAudioSessionActivationEnabled = true` before the first `load` so the engine activates the audio session at `play()` on the native route. It adapts AetherEngine's Combine-published state into the coordinator's `AsyncStream<PlaybackEvent>`: `$state`, `$playbackPhase`, `$errorInfo`, `$duration`, `$videoFormat`, `$videoRoute`, `$audioDelivery`, `$hasFirstFrameReadyForDisplay`, `$startupProgress`, `$isSeeking/$seekTarget/seekEvents`, `clock.$currentTime`. It exposes `load(_ plan:)`, `play/pause/seek/setRate/stop/reloadAtCurrentPosition`, and track/subtitle operations.
- **`PlaybackPlanner` emits an `EngineLoadPlan`**, not an AVPlayer item: source (`.originalPart`, `.plexHLS`, `.plexDirect`), URL, `httpHeaders` (per-server token + client identity, never logged), `startPosition`, `LoadOptions`, expected media/version/queue metadata, and warnings. **AetherEngine decides the internal route** (native loopback vs remote bypass vs software) and reports it via `$videoRoute`; the planner/UI must never assume AVPlayer is rendering.
- **Native path vs software path:** on the native path AetherEngine remuxes the Plex original with FFmpeg/libdovi and serves fMP4 HLS from its in-app loopback HTTP server to AVPlayer; compatible sources may use remote bypass. On the software path (verified with VC1 + TrueHD) AetherEngine decodes with its own FFmpeg/dav1d stack and draws into its own layer with engine-managed audio decode. Both paths live inside the same `AetherPlayerView`, so portal moves and chrome are renderer-agnostic.
- **Engine-reported truth:** show `$videoFormat` (already clamped to the panel: a DV source on a non-DV display reads `.hdr10`), `$videoRoute`, and `$audioDelivery` (`.streamCopy`, `.bridged`, `.decoded`, `.noAudioInSource`, `.droppedNoPipeline`, etc.) in Playback Info. Gate UI on `$hasFirstFrameReadyForDisplay` rather than AVFoundation readiness so the loading cover never lifts onto a black frame. Classify failures on `$errorInfo` (stable `PlaybackErrorKind` + underlying NSError), never by matching message text.
- **PiP:** use `PictureInPictureSession(engine:)` (one per player screen, retained). It owns the PiP window on both native and software routes, survives episode switches, reports `$isPossible`, exposes `start()`, events, `onRestoreUserInterface`, and `canStartAutomaticallyFromInline` where supported. SwifTube's auto-PiP modes (Off/Space switch/Focus loss/Both), restore-to-player routing, and stop-when-PiP-was-only-UI rules sit on top of the session events. Do not instantiate a second `AVPictureInPictureController` in app code.
- **Now Playing / remote commands:** before `load`, enable the relevant engine opt-ins (`ownsVideoNowPlayingSession`, `ownsVideoNowPlayingCommands`, `ownsSoftwareNowPlaying`, `ownsAudioNowPlaying`) and supply identity/artwork metadata (`setNowPlayingInfo` / external metadata) per the AetherEngine API; alternatively the host can use `$currentAVPlayer` with `MPNowPlayingSession` for custom command wiring. Next/previous follow the play queue, not tabs. Final ownership (engine-owned commands forwarding through coordinator vs `MPNowPlayingSession`) is settled in Phase 3.
- **Subtitles:** native-route subtitles come from engine-native renditions; software-route cues can be exposed/rendered through AetherEngine's APIs (its PiP compositor handles software-route PiP captions). Amberclad's own overlay styling is applied only through the engine's cue/subtitle APIs—never by bypassing the engine's layer with a parallel decoder.
- **`PlaybackCoordinator`** owns the logical `PlaybackSession` (session UUID, scope, item, version, queue item, playhead intent, scrobble state, sync hooks), engine load lifecycle, queue navigation, skip markers, sleep prevention, auto-PiP policy, and failure recovery. Loading a new item, version, or source calls `PlaybackHost.load`; the persistent `AetherPlayerView` never moves or reloads.
- **Prevent sleep:** hold a user-activity assertion while playing (including PiP/detached playback); release on pause/stop/teardown.
- **Recovery:** AetherEngine handles internal rebuffer/reconnect and exposes phases; `PlaybackCoordinator` adds a no-progress watchdog and recovery policy on top: detect a stalled load/playhead, retry with `reloadAtCurrentPosition()` or a fresh `EngineLoadPlan` (alternate source/fallback) with bounded attempts, resume at the last confirmed playhead, and report errors via `errorInfo`. Do not emit zero positions or scrobble during recovery.
- **Presentation coordinator:** port the phase machine (hidden, inline, fullscreen, tracking/settling minimize, mini, tracking/awaiting/settling restore, theater anchor/settling, closing), drop the Shorts states, and keep state transitions, gesture progress, Reduce Motion handling, and spring/geometry math in pure testable types. The moved object is the `AetherPlayerView` container; corner masks apply to that container/layer (Phase 0/5 verify masking works with both engine-hosted layers). Dynamic Theater window shrinking is deferred to P1; inline → mini → theater → full-screen is P0.

### 5.2 Playback planning: source, version, and stream selection

A pure, unit-tested **`PlaybackPlanner`** decides what to load before AetherEngine opens anything. Inputs:

- item metadata + all `Media` versions/parts/streams (including community-measured `DOVI*` stream fields on full detail) + markers;
- Plex server decision response for the candidate profile (when a Plex HLS/transcode source is being considered);
- engine/pipeline capabilities: AetherEngine version/capabilities, software-route coverage, Plex-server-only fallback;
- display state (`AVPlayer.eligibleForHDRPlayback`, OS version for P8.1, EDR headroom, built-in vs external display) and user settings (streaming mode, prefer HDR, version preference, quality cap, P7/FEL policy, audio mode, subtitle preferences);
- connection context (local/remote/relay, estimated bandwidth if known) and session/queue IDs.

Output: a **`PlaybackPlan`** whose executable part is an **`EngineLoadPlan`** — source kind (`originalPart`, `plexHLS`, `plexDirect`), URL, `httpHeaders` (token/identity, never logged), `startPosition`, `LoadOptions`, selected version/part, expected video/audio/subtitle properties, server decision kind + reason, Plex transcode-session parameters (if any), warnings (e.g., "Dolby Vision cannot be transcoded; original required", "Relay connection", "P7→P8.1 conversion; FEL residual dropped", "Subtitles will burn in and force SDR"), and ranked fallback plans. **AetherEngine chooses the internal route** (native loopback, remote bypass, or software) and reports it; the planner does not assume AVPlayer.

**Streaming mode / source selection:**

| Mode (shipped build) | Build behavior |
| --- | --- |
| **Original quality (default)** | Load the Plex original part URL + `httpHeaders` into AetherEngine. Compatible MP4/MOV and MKV/HDR/DV/P7/PGS/lossless-audio sources are handled by AetherEngine's native loopback (remux) or software path. Use a Plex HLS source only when it is verified to preserve video/DV. Never automatically video-transcode DV. |
| **Allow Plex conversion** | For bandwidth caps/relay or files the engine cannot handle, allow a PlexServer HLS source (Direct Stream/Transcode) to be loaded into AetherEngine for **non-DV** content with clear SDR/transcode labels. For DV, video transcode remains blocked unless the user explicitly opts in after Phase 0 proves usable output; audio-only conversion that preserves copied DV video is allowed. |
| **Direct Play only** | Never request any Plex conversion; load only original/direct sources. If bandwidth or a file cannot be handled (including `$audioDelivery == .droppedNoPipeline`), show buffering/warning and let the user choose another version or switch to Allow Plex conversion. Ideal for LAN/HDR purists. |

> **Build-level fallback, not a user mode:** if AetherEngine is not linked (scope renegotiation only), there is no reduced pure-AVPlayer build in 1.0 as planned; the full-DV and downloads requirements depend on AetherEngine. Do not ship a mode whose behavior depends on which frameworks happen to be linked.

**Version selection (`preferHDR`, multi-version items):**

1. Filter versions by AetherEngine/native support, container/codec, and the user's quality/resolution cap. With AetherEngine, nearly all video containers/codecs are eligible for original-part playback (native loopback or software path).
2. On a DV/HDR-capable display with "Prefer HDR/DV" on, prefer original-playable versions in order: Dolby Vision P5/P8.1/P8.4 → Dolby Vision P7 (converted to P8.1 if allowed, else HDR10 base) → HDR10 → HLG → SDR, with resolution/bitrate considered within each tier. Never choose a version that forces a Plex video transcode when a direct-playable version exists, unless the user explicitly picked it.
3. On SDR displays, prefer a direct-playable SDR version when equivalent and bandwidth permits; otherwise load the HDR/DV original (AetherEngine's `$videoFormat` reports the presented range after panel clamping; verify DV P5 on SDR in Phase 0) and label it as tone-mapped. External HDR10 displays receive HDR10-converted output from macOS for DV content; label accordingly.
4. A manual **Versions** pick always wins; it is re-evaluated only if the chosen version cannot be played. The UI states why a version was chosen ("Best compatible · 4K Dolby Vision P8.1") and Playback Info shows the active path.
5. **Quality caps / relay:** for HDR10/SDR, a Plex server HLS source may be loaded into AetherEngine with an explicit SDR/transcode label. For **DV P5**, a Plex video transcode is blocked (Plex cannot tone-map DV); the user must pick a non-DV version, play original, or cancel. For DV P8/P7, default is also to block Plex video transcode; an explicit "Transcode (may fall back to HDR10/SDR or fail)" opt-in is allowed only after Phase 0 proves usable output from the test server. Original-part playback has no local adaptive bitrate reduction: cap modes must either allow a Plex non-DV HLS source or warn.

**Required companion rules:**

- **Token delivery:** API calls and images use headers. Verified: AetherEngine loads remote Plex original URLs with `LoadOptions(httpHeaders:)` carrying `X-Plex-Token`/client headers on every fetch (the probe played four Plex titles this way with tokens absent from logs/URLs). For Plex HLS URLs, pass the same headers to AetherEngine; if an HLS manifest/segment path cannot authenticate via engine headers, use the Phase 0 fallback (per-session loopback token-injecting proxy bound to 127.0.0.1/::1, requiring the sandbox network-server entitlement, or a Plex-accepted query-token URL that is never logged/displayed). Tokens never appear in Playback Info, logs, history, or cached links.
- **Quality/version switch:** preserve logical session and playhead; load a new `EngineLoadPlan` via `PlaybackHost.load` (or `reloadAtCurrentPosition()` when only reloading the same source), cancel/stop the prior Plex transcode session if one was used, resume at the preserved position; emit a fresh timeline; never zero-out saved progress while loading. A replaced load's `CancellationError` is expected, not a failure.
- **Play queue:** create server queues whenever possible; if queue creation fails, run a local queue with the same interface. Auto-next advances after the logical session's completion intent is recorded; preload credits/next-episode only in P1.
- **Recovery:** if the selected plan fails before first frame, try the next plan in order (e.g., original part → alternate connection/version → Plex HLS for non-DV/explicit fallback); stop abandoned transcode sessions; surface the first meaningful `errorInfo` in the failure card and include every attempt in Diagnostics.

---

### 5.3 AetherEngine host behavior and verified playback paths

Amberclad's playback host is thin: one long-lived `AetherEngine` plus one persistent `AetherPlayerView`. The engine owns remuxing, native/software routing, decoding, layers, PiP, audio delivery, and subtitle rendering surfaces; the app owns UI, planning, queue, markers, sync, and policy. Live verified behavior (Phase 0b): all four test titles reached first frame ~1 s and played smoothly; `$videoFormat`, `$videoRoute`, and `$audioDelivery` matched the content (see table in `docs/phase-0/LAB.md`).

- **Ownership and lifecycle.** Create the engine once for the app lifetime (`try AetherEngine()`), set `engine.nativeAudioSessionActivationEnabled = true` (the host mounts the bare `AetherPlayerView`, so nothing else activates the audio session at `play()` on the native route), bind one `AetherPlayerView` via `engine.bind(view:)`, and reuse the engine for every title (`load(url:startPosition:options:)`). `autoplay` defaults to true; `load` can return while state is still `.loading`, so reveal the picture only when `$hasFirstFrameReadyForDisplay` becomes true. A newer `load` replaces the old one; `CancellationError` from a replaced load is not a failure. `stop()` tears down; `reloadAtCurrentPosition()` reopens in the background preserving options/transport.
- **Host-driven EDR/metadata setup is gone.** Do not configure `AVPlayerLayer.preferredDynamicRange`, `appliesPerFrameHDRDisplayMetadata`, or custom PiP controllers in app code; AetherEngine's native path (AVPlayer/VideoToolbox) handles EDR, Dolby Vision metadata, matching and display behavior, and reports the presented format through `$videoFormat` (already clamped to the display). The Apple documentation in §11 explains why the native path works, but the engine is the implementation boundary. `AVPlayer.eligibleForHDRPlayback`/`NSScreen` EDR headroom may still be read for Playback Info/diagnostics.
- **Controls.** `play()`, `pause()`, `togglePlayPause()`, `setRate()` (clamped to `maxSupportedRate`: 2× video, 3× audio-only), `await seek(to:)`, `stop()`. Use `$isSeeking`, `$seekTarget`, and `seekEvents` (`.began`, `.landed`, `.stalled`, `.superseded`, `.rejected` with origin/departure) for scrub and skip behavior; ignore seeks whose landing matters until `.landed`. `clock.$currentTime` ticks at ~10 Hz for the UI; the coordinator derives semantic sync events from it. Frame-step/fine-step (`frameStep`) are evaluated in Phase 3 if desired.
- **State and error classification.** Published `$state` (`.idle`, `.loading`, `.playing`, `.paused`, `.seeking`, `.ended`, `.error(String)`) and `$playbackPhase` (includes `.rebuffering`/`.stalled(reconnecting:)` and rebuffer progress) drive chrome/spinner. `.ended` is terminal until another `load`. Classify failures from `$errorInfo` (`PlaybackErrorKind` + underlying NSError), never by matching message text; surface `PlaybackErrorInfo` in the failure card/Diagnostics.
- **Truth for Playback Info.** `$videoFormat` (`.sdr`, `.hdr10`, `.hdr10Plus`, `.dolbyVision`, `.hlg`), `$videoRoute` (`.remoteBypass`, `.loopback`, `.software`, `.audio`, `.none`), `$audioDelivery` (`.streamCopy`, `.bridged`, `.decoded`, `.noAudioInSource`, `.playerManaged`, `.none`, `.droppedNoPipeline`), `$startupProgress`, `$duration`, `$isAwaitingDisplaySwitch`. Branch UI behavior on route where needed (e.g., subtitles/PiP), and never claim Atmos/TrueHD bitstream or DV when the reported delivery/format does not.
- **Loading sources.** Verified: remote Plex original part URL + `LoadOptions(httpHeaders:)` carrying `X-Plex-Token` and identity headers (also handles 401/403 fallback where AVPlayer bypass cannot authenticate). Local downloaded files use file URLs. Plex HLS/direct-stream/transcode URLs (non-DV fallback/bandwidth caps) load through the same engine; if Plex HLS segment authentication needs extra handling, use the Phase 0 token-delivery fallback rather than bypassing the engine.
- **Subtitles.** Native-route subtitles are engine-native renditions (AVPlayer draws them on `.remoteBypass`; on loopback/software the host/engine renders through AetherEngine's subtitle APIs); PiP captions are engine-managed. Amberclad uses the engine's track/cue APIs for selection/styling/overlay and does not run a parallel subtitle decoder. Phase 0b still to verify actual subtitle APIs/PGS/ASS rendering.
- **PiP / Now Playing / auto-PiP.** Follow §5.1: `PictureInPictureSession(engine:)` and the engine's Now Playing opt-ins; the host owns auto-PiP policy, restore routing, and sleep prevention.
- **Recovery.** AetherEngine handles internal reconnect/rebuffer and reports `.stalled(reconnecting:)`/`.rebuffering`; the coordinator adds a watchdog on top: if playhead does not progress while playback is intended, call `reloadAtCurrentPosition()` or issue a fresh `EngineLoadPlan` (bounded retries), resume at the last confirmed playhead, and only then report playing. Never persist/report transient zero positions or scrobble during recovery. After sleep/wake, revalidate and refresh as above.

### 5.4 Capability verdicts and why client-side conversion exists

Research as of 2026-12-24 (full sources in §11; platform facts to be reconfirmed on the target machine in Phase 0):

| Capability | Verdict | Product consequence |
| --- | --- | --- |
| HDR10 / HLG | AVPlayer/VideoToolbox decode and render as EDR natively; automatic tone mapping on SDR displays; on macOS 26+ the engine's native path configures the high-dynamic-range presentation (verified: `$videoFormat=.hdr10` for HEVC/AV1 loopback in Phase 0b) | Original part loaded into AetherEngine with video copied/stream-copied as the route allows; no custom color pipeline; HDR10+ falls back to HDR10 base |
| Native Dolby Vision P5, P8.1, P8.4 | AVPlayer supports all three; P8.4 is documented by Apple (TN3145: `hvc1`, `dvvC`, HLG/PQ constraints); Dolby's matrix lists P5/P8.4 from iMac Pro (2017)+ and P8.1 from macOS 26.4 + P5; real DV output requires a DV-capable built-in/Pro Display XDR; delivery via fMP4/HLS (AetherEngine's loopback is the documented device-proven route; plain-file `dvh1` playback needs local validation) | Use AVPlayer with HLS/fMP4 Dolby Vision signaling (`dvh1` + `SUPPLEMENTAL-CODECS`/`VIDEO-RANGE` per Apple's HLS authoring spec); never treat P5 as plain HDR10; P8.1 native DV only on macOS 26.4+ (recommended floor) |
| Dolby Vision Profile 7 (MEL/FEL) | **No Apple decoder for dual-layer P7**; AVPlayer ignores the EL/RPU and plays the HDR10 base layer (or fails if the container lacks `dvcC`). Plex cannot convert it | AetherEngine converts P7 RPUs to P8.1 (`dovi_tool`-equivalent, libdovi): MEL conversion is lossless; FEL residual is dropped by default, with optional license-reviewed curve-fold; full FEL dual-layer reconstruction is patent-gated and out of scope |
| Plex and Dolby Vision transcoding/remuxing | Plex has no Dolby license to transcode/tone-map DV; P5 sent to a transcode yields wrong colors or “Color Space Not Supported”; P8/P7 may fall back to HDR10/HLG or fail; Plex cannot convert P7→P8.1. Plex's MKV→MP4/HLS remux copies the video bitstream, but reports show DV presentation failing and some remuxes dropping the RPU | Never request Plex video transcode for DV; plan blocks it with an explanation. Do not trust Plex remux for DV presentation; use the original part loaded into AetherEngine, or a DV-preserving HLS path verified in Phase 0. Plex transcode only for non-DV or explicit fallback |
| MKV and other containers | AVPlayer cannot demux MKV; only MP4/MOV/fMP4/HLS are native | AetherEngine (FFmpeg demux → fMP4/HLS or software decode) is the only way to play MKV/DV/PGS/lossless audio without Plex video re-encode; Plex Direct Stream/remux is the reduced fallback |
| Video codecs | HEVC Main10 hardware; H.264; AV1 Main hardware on M3+/A17 Pro+ (software fallback otherwise); VP9 is not supported by AVFoundation on macOS; AV1 Dolby Vision (P10.x) is not handled natively by AVPlayer (out of 1.0 scope) | Gate AV1 by hardware/OS; transcode VP9/unsupported AV1 via Plex fallback; never advertise P10.x DV |
| Audio: E-AC-3 JOC (Atmos) | Stream-copies through AVPlayer and works: Dolby MAT 2.0 over HDMI where supported, spatial audio on supported outputs | Copy E-AC-3 JOC whenever possible; show “Atmos (E-AC-3 JOC)” only when actually carried; do not transcode it to AAC by default |
| Audio: TrueHD, DTS, DTS-HD MA, FLAC-in-MKV | No third-party bitstream passthrough on any Apple platform; AVPlayer cannot decode TrueHD/DTS inside the native path | AetherEngine decodes to lossless PCM (multichannel where the output route supports it) or re-encodes (e.g., E-AC-3/AAC) / Plex converts audio when streaming. TrueHD Atmos height/object metadata is lost unless a licensed in-app height renderer is added (not 1.0); label “PCM 7.1 / converted”, never “TrueHD bitstream” |
| Subtitles: PGS, ASS, VobSub | AVPlayer cannot render image/styled subtitles | AetherEngine handles subtitle conversion/rendering (PGS/ASS) into native renditions/overlay cues; Plex burn-in is fallback and carries an explicit SDR/loss warning; text SRT/VTT uses Amberclad's overlay for styling |
| Displays | Apple: “Dolby Vision and HLG are converted to HDR10 when viewed on other HDR10-compatible external displays”; true DV on Mac = built-in XDR / Pro Display XDR. “Optimize video streaming while on battery” plays HDR as SDR on battery; Low Power Mode disables DV; PiP/screen capture may be SDR | Playback Info reports actual display/path; no DV badge on HDR10/SDR fallback; Phase 0 records this machine's behavior on built-in, battery, and external displays |
| Remux/playback engine (AetherEngine, chosen) | `github.com/superuser404notfound/AetherEngine` v7.86.0 (2026-12-24), 621★/211 forks/226 open issues, single maintainer (Vincent Herbst); SPM; macOS 14.4+; LGPL-3.0 + App Store/DRM exception (static link, exact-tag source pointer); dynamic LGPL FFmpeg, libdovi MIT, no GPL default; library with no UI. Remote HTTP(S) with per-request headers, MKV → loopback fMP4 HLS or software decode, P5/P8.1/P8.4 native, P7→P8.1, FEL trait off by default, audio streamCopy/bridged/decoded, PGS/ASS, `PictureInPictureSession`, Now Playing opt-ins; sandboxed apps need network.server + network.client | **Chosen engine (approved); live probe played HEVC 4K HDR10, AV1 4K HDR10, AV1 1080p, and VC1/TrueHD software-path titles from Plex original URLs.** Sandbox/PiP/perf/DV gates continue in Phase 0b. Pin 7.86.0, review release diffs, keep notices/source pointer, retain in-house-wrapper or KSPlayer-paid contingency |

**HLS/Dolby Vision signaling:** the engine's loopback output and any Plex-compatible output must use Apple's documented Dolby Vision HLS signaling (per the HLS Authoring Specification): Profile 8.4 uses `hvc1` with `SUPPLEMENTAL-CODECS: dvh1.08.07/db4h` and HLG/PQ constraints from TN3145; Profile 8.1 uses Dolby Vision signaling such as `dvh1` with `SUPPLEMENTAL-CODECS: dvh1.08.06/db1p` and PQ. File-based (non-HLS) DV playback by AVPlayer is not documented and must be device-validated in Phase 0; do not assume an MP4/MOV DV file works just because its codec tag says `dvh1`.

### 5.5 AetherEngine integration and remaining Phase 0b gates

**Chosen and approved: embed AetherEngine `7.86.0` directly via SPM as the playback host.** It is more than a remux helper: it owns ingest, remux/software routing, the rendered layer inside `AetherPlayerView`, PiP (`PictureInPictureSession`), Now Playing opt-ins, audio delivery, and subtitle surfaces. Amberclad wraps it in a thin `PlaybackHost` (§5.1/§5.3) and does not build a separate AVPlayerLayer pipeline.

```
Plex original part URL + X-Plex-Token / client headers
   └─▶ AetherEngine (URLSession/AVIOReader; LoadOptions.httpHeaders on every request)
        native path: FFmpeg demux → stream-copy video → libdovi P7→P8.1 → audio copy/bridge
                     → in-app loopback fMP4 HLS → AVPlayerLayer hosted inside AetherPlayerView
        software path: dav1d/FFmpeg decode + engine audio → AVSampleBufferDisplayLayer (same view)
```

- **Player-visible behavior (verified in `Tools/PlaybackProbe`):** one persistent `AetherPlayerView` bound once; native loopback for HEVC 4K HDR10 and AV1 4K/1080p sources; software route for VC1 + TrueHD; engine-published `$videoFormat` (`.hdr10`/`.sdr`), `$videoRoute` (`.loopback`/`.software`), `$audioDelivery` (`.streamCopy`/`.bridged`/`.decoded`), `$hasFirstFrameReadyForDisplay`, PiP/Now Playing/subtitle APIs. Playback Info reflects these actual values.
- **Remote input:** `LoadOptions.httpHeaders` are sent with every demux/segment fetch and credentials are scoped to the source origin; AVPlayer bypass 401/403 falls back to engine ingest. Verified with real Plex original part URLs + per-server token; tokens stay in memory and never enter logs/Diagnostics.
- **Track/subtitle mapping:** native route copies E-AC-3 JOC when possible and bridges audio AVPlayer cannot take (e.g., Opus 5.1 → bridged, verified); software route decodes TrueHD/unsupported audio (verified `.decoded`). PGS/DVB/DVD images can become native WebVTT renditions (OCR) for PiP/AirPlay, and ASS becomes styled rich-text cues/overlay; Amberclad maps engine tracks + Plex metadata into its menus. Plex metadata remains the display source for titles/languages.
- **Seeking/lifecycle:** use `seek(to:)`, `seekEvents`, `isSeeking`/`seekTarget`, `startPosition` at load, `reloadAtCurrentPosition()`, `stop()`. Phase 0b still verifies long-GOP MKV seek latency, landing events, start-at-offset, and teardown under repeated loads.
- **Failure handling:** classify failures from `$errorInfo`; stale part keys, DV records without RPU, no-audio-pipeline, and route failures fall back to a new `EngineLoadPlan` (alternate version/connection/Plex HLS for non-DV) with an honest Playback Info note.
- **Performance targets:** first frame for a LAN MKV ≤ ~2–3 s (observed ~1 s in the probe), bounded memory/CPU, no full-file copy required, clean teardown. Phase 0b still measures memory/CPU and a long soak on the test machine.

**Options evaluated:**

| Option | Verdict | Why |
| --- | --- | --- |
| **AetherEngine** (chosen) | **Embedded; live Phase 0b harness passed four real Plex titles; sandbox/PiP/perf gate continues** | GitHub 621★/211 forks/226 open issues, v7.86.0 released 2026-12-24, single maintainer (Vincent Herbst), first release 2026-04-12 — young and fast-moving, with real apps shipping on it. SPM only; resolved locally with FFmpegBuild 4.2.2, LibDovi 2.2.0, SMBClient 0.3.1; builds with Xcode 27.3/Swift 6.4; macOS 14.4+; remote HTTP headers; loopback HLS needs network.server + network.client in sandboxed builds. License: LGPL-3.0 + App Store/DRM binary exception (static SPM link; exact-tag source pointer); default deps LGPL FFmpeg dynamic + libdovi MIT; patent-gated traits off by default. Risks: bus factor/single maintainer, 226 open issues, rapid release cadence → pin version 7.86.0, review diffs, keep an in-house wrapper contingency |
| **In-house FFmpeg+libdovi remux wrapper** | Fallback if AetherEngine fails the runtime/sandbox gate or maintainer risk is unacceptable | Same architecture, full control, but significant engineering (AVIO/HTTP headers, demux/mux, fMP4 HLS authoring, Dolby Vision signaling, audio/subtitle handling, seeking, QA) and license work; adds ~2–4 engineer-weeks plus maintenance |
| **KSPlayer (paid LGPL tier)** | Negotiation fallback only; macOS parity unverified | 1,712★, GPL-3.0 by default or paid LGPL tier; paid features list DV P5/P8/P10, dual-layer P7, height layouts, AVPlayer-UX MKV, but the documented DV/Atmos capabilities name tvOS/iOS; no macOS-specific AVPlayer-remux mechanism is documented. Verify with the vendor on macOS before relying on it |
| **Prebuilt AVPlayer + Plex remux/transcode (without AetherEngine)** | **Scope-change only** (contradicts confirmed decisions) | Simple, but no MKV direct play, no P7→P8.1, Plex remux DV presentation unreliable/drops RPUs, PGS burn-in, TrueHD/DTS heights lost, Plex cannot transcode DV; H5–H7 DV delivery may fail even for MP4. Not a 1.0 option under the confirmed requirements |
| **libmpv / VLCKit fallback** | **Not recommended** for primary/Apple fallback | Own renderer bypasses Apple's licensed Dolby Vision display pipeline, Atmos/MAT, Match Content, PiP/AirPlay; mpv 0.42's libplacebo path can render DV-derived HDR internally but its own manual notes it does not send full Dolby Vision metadata; GPL/embedding issues. Local mpv 0.42/libplacebo 7.387 remains a useful lab reference only |

**Reference-only projects (no code reuse):** **Plezy** is a GPL-3.0 Flutter + mpv client (Android/iOS/tvOS/macOS/desktop; strong feature set: multi-server, direct play, DV/HDR options, downloads with offline sync, skip intro/credits, per-title audio/subtitle memory, watch party, etc.) — valuable for API and feature-behavior study, not a Swift implementation source. **Strimr** is a native SwiftUI GPL-3.0 Apple client that documents P7→P8.1 conversion, E-AC-3 JOC stream copy, TrueHD/DTS decode to PCM/DD+, downloads, and platform limits — useful as behavioral evidence, not reusable code in a non-GPL app.

**Phase 0b runtime/sandbox gate (license text, dependency resolution, SPM build, and first live playback are verified; remaining runtime/sandbox gates must pass before release):**
1. **License compliance plan (verified in repo):** AetherEngine is LGPL-3.0 with an App Store/DRM exception; statically linked via SPM, so point source at the exact tag built (`7.86.0`) and publish any engine modifications under LGPL-3.0; FFmpeg is dynamically linked LGPL-2.1+ frameworks (ship license texts/build source links). Leave all six patent-gated traits off unless separately licensed; document status in About/Licenses. Include LibTrueHD/dav1d/zimg/libzvbi/SMBClient notices only if those ship.
2. **Sandbox + app-bundle build (pending):** SPM CLI builds/imports/runs with Xcode 27.3/Swift 6.4; still to verify in an `.app` target: App Sandbox with `network.client` + `network.server`, loopback binding local-only, hardened-runtime re-signing with dynamic FFmpeg frameworks, no helper executable, binary-size/cold-start cost.
3. **Plex remote input (verified in probe):** real Plex original part URLs with `X-Plex-Token`/identity headers through `LoadOptions.httpHeaders` worked for four titles (HEVC HDR10, AV1 HDR10, AV1 SDR, VC1/TrueHD software path); still verify seeks/range behavior, 401/403 fallback, Plex HLS auth if used, and token redaction in app logs.
4. **Media verification on the built-in XDR (partial):** HDR10 native loopback verified for HEVC/AV1 (`$videoFormat=.hdr10`); TrueHD decoded/software route verified; **still to verify:** DV P5/P8.1/P8.4 native and P7→P8.1, HLG, E-AC-3 JOC stream copy, PGS/ASS/SRT subtitles, PiP (`PictureInPictureSession`) on both routes, Now Playing, corner masks on `AetherPlayerView`, seek/cancel/reload stress, first-frame/CPU/memory/teardown budgets.
5. **Maintainer/bus-factor review:** pinned `7.86.0`; record release-diff review/upgrade policy; confirm fallback plan (in-house wrapper or paid KSPlayer after vendor validation) and user acceptance is already recorded in §10.2. If sandbox/media gates fail, take the scope decision before Phase 3; do not hide a failed gate.

### 5.6 Audio, subtitles, markers, and skip behavior

- **Audio.**
  - **E-AC-3 JOC (Dolby Atmos):** stream-copied into the fMP4/HLS output and played natively by AVPlayer; over HDMI it exits as Dolby MAT 2.0 where supported and renders as spatial audio on supported outputs (AirPods/HomePod). This is the only Atmos path that preserves height/object rendering end-to-end in 1.0. The menu labels it "Dolby Atmos (E-AC-3 JOC)" only when actually present and carried.
  - **AAC, AC-3, E-AC-3, MP3, ALAC, multichannel PCM:** handled per the verified engine matrix. AetherEngine copies compatible audio or converts to a playable rendition; Plex server fallback uses audio-only transcode.
  - **TrueHD, DTS, DTS-HD MA, DTS:X, FLAC-in-MKV:** no bitstream passthrough exists for third-party apps on Apple platforms. The engine decodes to multichannel PCM (lossless where the output route accepts the channel count) or converts to E-AC-3/AAC if required; Plex fallback converts server-side. Height/object metadata is lost in conversion; labels say "TrueHD → PCM 7.1" / "DTS-HD MA → PCM" / "Converted", never "TrueHD bitstream". In-app height rendering for TrueHD/DTS is patent/license-gated and out of 1.0 scope.
  - The audio menu lists language, source codec/channels, default flag, and the actual output ("Direct", "Copied E-AC-3 JOC", "→ PCM 7.1", "Transcoded AAC"); audio-only conversion does not lose a copied HDR/DV video stream.
- **Subtitles.**
  - Text formats (SRT/VTT and text tracks delivered by the engine/Plex): rendered by Amberclad's overlay (adapted from SwifTube's WebVTT `CaptionParser` + overlay) using the engine clock, giving consistent styling, forced/default handling, language preference, and size/background settings. Plex-side stream selection for a Plex HLS source uses `PUT /library/parts/{partId}?allParts=1&audioStreamID=&subtitleStreamID=` before the decision; `/decision` ignores subtitle stream IDs. Sidecar text fetch uses `/library/streams/{streamId}.{ext}`; subtitle search uses 2-letter language codes and async candidate install (`GET /library/metadata/{rk}/subtitles?language=xx`, then PUT the candidate key) if that P1 feature is offered.
  - Image/styled formats (PGS, VobSub, ASS): AetherEngine handles them from the original file (PGS/DVB/DVD images to OCR-fed native WebVTT renditions for PiP/AirPlay; ASS as styled rich-text cues or overlay) while keeping video copied—no burn-in needed. A Plex HLS source cannot soft-render PGS/ASS cleanly (PGS never soft-subtitles in Plex HLS; it burns in). The subtitle menu labels the active mode ("Engine native", "Overlay", or "Burn-in"). If burn-in is chosen, it forces Plex video transcode (loses HDR/DV, shows explicit warning/SDR label) and triggers an engine reload preserving session/position. A track is never silently dropped.
  - Subtitle preference stores language + forced/default behavior; auto-enable rules are explicit ("prefer forced subtitles for foreign audio" is P1 if track flags are reliable).
- **Chapters and markers.** Plex `Marker[]` (`includeMarkers=1`: type intro/credits/commercial, start/end ms, final; unsorted, `id` is not identity, coverage uneven) and embedded chapter metadata drive scrub-rail segments/ticks, tooltips, the skip pill, and a Chapters list below the player. Sort markers by start time and model ranges by type+offset, never by `id`. Skip controls honor viewer/server Plex Pass gating for intro/credits. Settings: skip intro Off / Ask / Auto; skip credits Off / Ask / Ask+Next (auto on credits when the next episode is queued, with a brief undo/next banner). "Auto" performs the seek once per marker; "Ask" shows a glass pill button; skip actions seek to the marker end/next boundary and never trigger sync scrobbles by themselves. Markers absent from the server mean the UI stays silent — no guessed 90-second intros. If a credits marker overlaps the end, `WatchPolicy` uses the calibrated server rule from §6.2/Appendix C.4 (earliest of threshold and first credits, by default).
- **Subtitle overlay is not an HDR hazard:** SwiftUI text/chrome overlays remain SDR UI above the video layer, like the player chrome; no full-screen blur/material is applied over the video. Subtitle text is white with a semi-opaque background outside the composited video path, so EDR/DV video is not tone-mapped.

### 5.7 Displays, PiP, and user-facing honesty

- **Display changes.** Observe `AVPlayer.eligibleForHDRPlaybackDidChangeNotification` and screen parameter changes to refresh Playback Info and badges. Do not automatically restart a playing stream when display eligibility changes; auto version selection applies to the next playback. The user can choose a different version from the menu at any time. This avoids disrupting a playing HDR/DV stream when a monitor sleeps or switches modes.
- **SDR / external displays.** AVPlayer automatically tone-maps HDR content on SDR displays; verify the DV Profile 5 SDR-display path specifically in Phase 0. On an external HDR10 display, macOS presents Dolby Vision as HDR10 (not DV); the UI labels it "HDR10 (converted from Dolby Vision on this display)", not "Dolby Vision". Low Power Mode or "Optimize video streaming while on battery" can force SDR on Mac; Playback Info should reflect when EDR is unavailable. Plex/server-side HDR10-to-SDR tone mapping happens only when a transcode is explicitly requested.
- **PiP and screen capture.** System PiP and screen recording may present SDR tone-mapped video; the UI does not claim HDR while the system is compositing it. Playback Info reports the active presentation mode and what is known; Phase 0 records exact behavior for mini player vs PiP vs full-screen vs recording.
- **Honest badges.** Titles advertise every version's format on detail pages, but the active player badge always reflects the **actual path** (e.g., "Direct Play · 4K Dolby Vision P8.1", "Remux · MKV → fMP4 · HDR10 · TrueHD → PCM 7.1", "Plex Transcode · 1080p SDR · Relay"). Pre-play warnings appear for relay-only, quality caps that would force a transcode, DV transcode blocks, P7 FEL residual dropped, HDR10 fallback on non-DV/external displays, subtitle burn-in, and unsupported codec/profile cases.
- **Playback Info / Diagnostics.** Source and route (engine native loopback / remote bypass / software / Plex HLS), decision + server reason, conversion details (input container → fMP4 HLS, P7→P8.1 mode, audio/subtitle conversion), source/output codec and dynamic range, transcode session state, connection kind/host (no secrets), buffer/stall/dropped-frame stats, `eligibleForHDRPlayback`, active screen EDR headroom (`maximumExtendedDynamicRangeColorComponentValue`, `maximumPotentialExtendedDynamicRangeColorComponentValue`), PiP state, plan history, and copy-to-clipboard. This panel is the single source of truth for QA and user support.

### 5.8 Phase 0 experiments for HDR/Dolby Vision

The detailed fixture and hardware matrix is Appendix E. The Phase 0 spike must, at minimum:

1. Play T03–T07 (native HDR10/HLG/DV P5/P8.1/P8.4) through `Tools/PlaybackProbe`/AetherEngine (and, where needed to isolate delivery modes, a raw AVPlayerLayer diagnostic) on the built-in XDR display and an SDR/external display, testing **each delivery mode separately**: (a) DV MP4 via file URL (`dvh1`), (b) local/loopback HLS/fMP4 with Dolby Vision signaling, and (c) Plex HLS of a DV MP4 (does the manifest/segments preserve DV signaling?). Record `$videoFormat`, `$videoRoute`, `$audioDelivery`, `AVPlayer.eligibleForHDRPlayback`, screen EDR headroom, actual display mode (DV vs HDR10), Low Power/battery behavior, and PiP/screen-recording results. **If file-URL and Plex-HLS DV both fail, even a no-remux path has no DV for MP4**—that result feeds the scope decision before Phase 1. (HDR10 via AetherEngine loopback is already verified in Phase 0b for Ray Gunn and Interstellar.)
2. **AetherEngine runtime/sandbox gate:** its license/exception, SPM deps, and default trait set were verified from the repo on 2026-12-24; Phase 0 now pins `7.86.0`, builds it with Xcode 27.3/Swift 6.4 under App Sandbox (`network.client` + `network.server`), and feeds it remote Plex Direct Play original URLs (MKV fixtures T08–T10) using `httpHeaders`. Confirm local loopback fMP4 HLS plays through AVPlayer with true DV (P5, P8.1, P8.4; P7→P8.1 MEL/FEL under the default traits), HDR10/HLG, E-AC-3 JOC stream copy, TrueHD/DTS bridged output, PGS/ASS, seek, cancel, teardown, CPU/memory/startup, and token redaction. Record a go/no-go memo covering single-maintainer/upgrade risk; do not enable patent-gated traits in the shipping build without separate licensing.
3. Compare Plex's own decisions for the same MKV/DV fixtures (Direct Play original, Direct Stream/remux, Transcode) to document exactly what the server preserves or breaks (P5/P8 remux RPU/presentation, P7 base layer, PGS burn-in, audio conversion, Plex Pass gating) and to validate the client profiles. Also test Plex Direct Stream/HLS of a DV MP4 for DV signaling. **This evidence defines the fallback coverage and whether any no-remux path can deliver DV at all.**
4. Test token delivery for Plex direct part URLs, Plex HLS playlists/segments, and engine-ingested originals with the candidate mechanisms (loopback proxy, header options, query tokens). Confirm no token leakage in logs/diagnostics.
5. Measure Plex Web behavior for §6.2/Appendix C: **write-side semantics live-verified 2026-12-24** (`/:/settings` prefs read: threshold=95/behavior=3; threshold `playing` auto-viewCount + double-play-count risk; `stopped` short-position floor; `scrobble`/`unscrobble` latency and side effects incl. the `ignore`d first-report rule; SSE read-only observation). Still open: `sent_unconfirmed` commit-lag settle windows, WebSocket `/:/websockets/notifications` alternative, and `/:/timeline` under a per-server token vs account JWT. Also verified: JWT PIN create/poll/refresh, Home-user switch → `/api/v2/resources` token exchange (Phase 0a).
6. Treat `mpv` 0.42/libplacebo 7.387 as a lab reference only for cross-checking test assets; do not plan shipping integration around it (its manual states per-scene metadata mode does not send full Dolby Vision metadata).

## 6. Watch-State Synchronization Architecture

The user requirement — "full watch state sync" — is treated as a product feature with its own subsystem, not as a few endpoint calls sprinkled through the player. The detailed state machine is Appendix C; this section defines the architecture and the Plex-specific contract.

### 6.1 What is synchronized

- **Playback progress:** resume offset and duration for movies and episodes; transient `playing`/`paused`/`stopped` session state so Plex Web/other clients show the active session and Continue Watching order.
- **Completion:** watched flag and play count, driven by Plex's scrobble semantics; next-up/Continue Watching shelves refresh as a consequence.
- **Explicit state:** mark watched/unwatched for a movie, episode, season, or show; start over/from beginning.
- **Derived UI:** Continue Watching, Next Up, watched badges, progress bars, leaf counts for seasons/shows, local history.
- **Not synchronized:** playback speed, volume, subtitle/audio track choice, player UI toggles, local search history, and presentation state (local settings).

### 6.2 Plex primitives and calibrated semantics

Plex keeps watch state per user on each metadata item and exposes it through item/hub responses; Amberclad treats those fields as server truth and uses playback endpoints to change them. The following semantics come from the official OpenAPI v1.2.5 plus community measurements on PMS 1.43.x; Phase 0 fixtures on the test server confirm the exact behavior before it is frozen in `PlexKit`/`WatchPolicy` (quick reference in Appendix D).

| Primitive | Role in Amberclad | Verified / to-calibrate semantics |
| --- | --- | --- |
| Item/hub watch fields | Read model for progress, watched badges, resume positions, leaf counts | `viewOffset` (ms), `viewCount`, `lastViewedAt`, `viewedLeafCount`/`leafCount`; Continue Watching items/hubs (`/hubs/promoted`, `/hubs/continueWatching/items`) include full `Media[].Part[]`, enabling resume/direct play without extra fetches |
| Timeline (`POST /:/timeline`) | Write model for active session state, resume position, and threshold completion | Query: `key` (metadata path), `ratingKey`, `state` (`stopped`/`buffering`/`playing`/`paused`), `time`/`duration` (ms), `playQueueItemID`, `continuing` (0/1 with `stopped`), `updated` (epoch of the state change), `offline` (0/1 when flushing queued offline reports). Headers: `X-Plex-Client-Identifier`, `X-Plex-Session-Identifier`. Official cadence: every state change + every 10 s on LAN/WAN (20 s cellular). **Phase 0b live-verified (PMS 1.43.6, ep `1142`):** the response is an **acknowledgment XML** — `<MediaContainer size="0" playbackState="progress\|complete\|ignore" skipCount="0" viewCount="N" viewOffset="N\|-1">` (`-1` = cleared) — usable for client reconciliation. Server state machine: a session's **first report past the watched threshold is `ignore`d** (no state change; reproduced twice) — sessions must be established with a realistic position before completion reports count; a position report in an established session is `progress` (**`viewOffset` := reported `time`**, `lastViewedAt` stamped, sub-second commit on LAN); a report past the threshold in an established session is `complete` (**`viewCount` +1, `viewOffset` cleared, `lastViewedAt` = now** — never also scrobble). A `stopped` report at 60 s is dropped (floor confirmed; community 1.43.4 measured 60 s dropped / 120 s kept), and `stopped` at 97% (~1.3 min before the end) was also **not stored** on 1.43.6 — in both a completed-item and an unwatched-item context — while `stopped` at a mid position (50%) **was stored** (ack `progress`, position kept): position persistence is windowed near both ends (end boundary unmeasured). `playing` reports were the reliable position-write path at every sub-threshold position tested (10/42/50%); re-read after writes rather than trusting the ack alone |
| Watched rule | Decides when playback counts as watched | Server settings `LibraryVideoPlayedThreshold` (default 90%) and `LibraryVideoPlayedAtBehaviour` (default 3 = earliest of threshold percent and first credits marker; 0 = threshold only, 1 = final credits marker, 2 = first credits marker), read via `/:/settings` or `/:/prefs`; `OnDeckWindow` (default 16 weeks). **Test server measured 2026-12-24: threshold=95, behaviour=3, OnDeckWindow=16** — and the threshold auto-complete fires via an established-session `playing` report past 95% (`complete` ack; `viewCount` +1, `viewOffset` cleared) without needing the credits marker on this build. `Marker[]` on full detail (`includeMarkers=1`) has `type` (intro/credits/commercial), `startTimeOffset`/`endTimeOffset` (ms), `final`; it is unsorted, `id` is not identity, coverage is uneven (ep `1142` uses `startTimeOffset`, not `startTime`). Mirror the server rule in `WatchPolicy`; fall back to measured defaults if prefs are inaccessible |
| Explicit watched calls | Manual Mark Watched/Unwatched and calibrated completion fallback | `PUT /:/scrobble?identifier=com.plexapp.plugins.library&key={ratingKey}` (GET also answered on 1.43.x) sets watched and **restamps `lastViewedAt`** (moves On Deck) but creates no view history; `PUT /:/unscrobble` clears `viewCount` and keeps history. **Phase 0b live-verified (PMS 1.43.6):** scrobble **also clears `viewOffset`** (watched items carry no position); unscrobble **also clears `lastViewedAt`** (observed `None` after unscrobble — diverges from the "keeps history/lastViewed" community note; do not rely on `lastViewedAt` surviving unscrobble); both answer HTTP 200 with an empty body and are visible in metadata reads within ~0.05 s on LAN. **Do not send a scrobble when the threshold `playing` report already bumped `viewCount`—it would double the play count.** Scrobble/unscrobble emit no push event, so refetch/reconciliation is mandatory |
| Leaf traversal | Bulk mark watched/unwatched for seasons/shows | Expand parent actions into leaf-episode intents (`allLeaves`); update leaf counts optimistically (`viewedLeafCount`/`leafCount`) and reconcile parent metadata after confirmations; use `/library/all?type=1&guid=plex://...` joins only if needed for efficient bulk refresh |
| Server push | Prompt remote-change detection | Primary candidate: SSE `GET /:/eventsource/notifications?filters=playing,timeline` (measured filter param; ping ~every 10 s; no replay; Guest tokens get only `playing`; owner tokens get `timeline` hints; scrobble/unscrobble emit nothing). WebSocket twin: `/:/websockets/notifications` (spec text says `/:/websocket/...`; verify path), with `X-Plex-Provides: pubsub-player` as official clients do. Treat all frames as invalidation hints; reconnect/reload does a full relevant re-read |
| Polling / backstop | Correctness when push is unavailable or silent | Periodic re-read of affected items (`skipRefresh=1`) and hubs while active/visible (target every 10 s; polling-only mode may extend the remote-change SLA to ≤15 s); immediate reconcile on activation, reconnect, manual refresh, and after local writes. Never rely on notifications alone (no replay; scrobble silent) |
| Home-user scoping | Correct attribution and isolation | Every timeline/scrobble/list call uses the active profile's **per-server token** (exchanged from the switched account token via `/api/v2/resources`); state is stored under `(server, home user)`; switch behavior follows §4.2/Appendix C.6 |

**Semantics that are deliberately not assumed:** the write-side timeline/scrobble semantics listed above are now **Phase 0b live-verified** on the test server (user-approved item ep `1142`; full evidence in `docs/phase-0/LAB.md` "Write-side watch state"). Still unmeasured: **multi-device conflict resolution** (last-write-wins by arrival is the community hypothesis, not confirmed), **rewatch play-count behavior** (scrobble on an already-watched item), the exact stopped-floor boundary between 60 s and 120 s on 1.43.6, push events for **remote** changes beyond the read-only SSE observation (owner `timeline` frames from another client were seen; scrobble silence confirmed), and marker coverage uniformity across items. Each remaining item is an explicit Phase 0/6 experiment (S1–S17 in §8.3; fixture library in Appendix E); implementation follows measured behavior rather than folklore.

### 6.3 Components and write path

| Component | Role |
| --- | --- |
| `WatchStateStore` (actor) | Normalized mirror (`watch_state`), scoped reads for UI, transactional writes with outbox rows |
| `SyncOutbox` (inside store) | Durable ordered rows with coalescing, retries, and base snapshots |
| `SyncEngine` (actor, one per active scope) | Applies session/intent events, serializes sends, owns sender loop, SSE/WebSocket hint stream, polling backstop, and reconciliation |
| `PlaybackCoordinator` | Emits semantic session events (start/progress/pause/buffering/seek/stop/end/switch) with engine playhead |
| `LibraryRepository` | Refetches/invalidates hubs, item metadata, seasons, history after sync or remote notifications |
| `SyncStatusModel` (`@Observable`, main actor) | UI projection: pending count, last confirmed time, auth-needed, failed rows, connection mode |

**Write path:** UI/player event → `SyncEngine` intent → single SQLite transaction updates `watch_state` (optimistic, `pending = 1`) and coalesces/creates outbox rows → UI projection updates immediately → sender sends serially → ordinary timeline rows clear on HTTP success, while **threshold-crossing (`may_complete`) timeline rows, scrobble, and unscrobble rows move to `sent_unconfirmed`** and are cleared only after a settle delay + metadata refetch confirms the server applied the change (HTTP 2xx alone is not proof of commit). If a `may_complete` timeline did not auto-complete, an explicit scrobble is enqueued only when the calibrated rule requires it and never when `viewCount` already bumped. If the refetch still shows the base state after settle, the completion-affecting row returns to `pending` for a bounded retry; a different state enters conflict handling. Timeline reports carry `updated`, `offline`, and `continuing` where applicable. See Appendix C.

**Read path:** repositories read scoped cache + mirror → UI renders immediately → stale-while-revalidate network fetch → response merged with pending local intents (pending explicit intent wins until confirmed; active session's playhead is never overwritten) → UI updates.

### 6.4 Session tracking and live reporting

- A logical `PlaybackSession` starts when the user starts playing an item and persists across pause/buffer/seek, mini player, theater/fullscreen, quality/version switches, and engine replacement. It ends on stop, end-of-file, starting a different item without queue transition, user/server switch, or closing the window.
- `SyncEngine` receives semantic events, not periodic raw ticks from the view. Progress events are throttled (in-memory ~1 s, SQLite ~5 s, server heartbeat every 10 s on LAN/WAN per the official cadence, immediate on play/pause/seek/stop/end; cellular 20 s if a metered context is ever added). Timeline requests carry `POST /:/timeline` fields including `updated`/`offline` where applicable and the session/queue identifiers; transport details are in Appendix D.
- Every timeline report carries the item's Plex identifiers needed by the endpoint, correct millisecond time/duration, and queue item/session identifiers when applicable. State changes are strictly ordered by a serial sender per scope. A threshold-crossing `playing` report is flagged `may_complete` and confirmed rather than followed blindly by a scrobble (§C.4).
- `stopped` is always sent before the next item's `playing` for the same queue transition, and before any scrobble for that session. Engine reload/quality switches never emit synthetic zero positions or extra sessions.
- On mini-player exit/navigation, playback continues and reporting continues; nothing about moving the surface affects the sync session.
- On quit/sleep, persistence hooks capture the last playhead and enqueue/send best-effort as described in Appendix C.6.

### 6.5 Known-state confirmations and cache invalidation

- After a threshold `may_complete` timeline, scrobble, or unscrobble acknowledgment/settle, refetch the item (`skipRefresh=1`; for episodes, the parent season/show summary if visible) and confirm the expected `viewCount`/`viewOffset`/leaf-count state. Never send an extra scrobble when the threshold timeline already bumped `viewCount`; update the mirror and hub caches from the confirmed response.
- Invalidate Home hubs, Continue Watching/Next Up, history, and the affected library page's watched badges whenever watched state or ordering changed. Debounce rapid changes; let visible screens refresh in place rather than popping navigation. `scrobble`/`unscrobble` emit no push event, so local confirmation/refetch is the only reliable signal for own writes.
- Local history is an append-only event log (`started`, `stopped`, `completed`, `markedWatched`, `markedUnwatched`) with metadata snapshots so History works offline and immediately; user removals/clear write soft-delete tombstones (`deleted_at`), and rows reconcile with server `lastViewedAt` where available. Local history is not the server's audit log and can be cleared without changing Plex watch state.
- Bulk season/show actions appear as one UI action but are tracked per leaf episode, with progress and partial-failure reporting; no false "all watched" state until confirmed or queued.

### 6.6 Multi-device, multi-user, and failure handling

- **Home-user isolation** and **user/server switching** rules are in §4.2 and Appendix C.6. Every sync query carries `(server_id, user_uuid)`; the outbox sender never runs cross-scope concurrent requests; switching scopes stops the old session first.
- **SSE/WebSocket + polling** detection is defined in Appendix C.5. Remote changes never overwrite an active local session's playhead; they update other keys and refresh hubs.
- **Ambiguous sends** (timeouts, lost responses, crashes) enter reconciliation (`sent_unconfirmed` + settle refetch) before retry; completion-affecting ops use watched/play-count deltas so threshold auto-completion and explicit scrobble can never both increment the count. Timeline and completion sends are serialized, so an older retry cannot overtake a newer state.
- **Failure surfacing:** persistent failures are visible in Settings → Network & Sync and as a small sidebar/status badge; retries are automatic with bounded exponential backoff and jitter. 498/401 triggers JWT refresh or resource-token re-exchange once before parking the scope; auth failures pause rather than drop. Nothing silently discards user-visible explicit actions.
- **Clock changes:** outbox order uses a monotonic sequence; wall-clock time (`updated`, `created_at`) is informational only.

### 6.7 Why not just call the timeline endpoint?

A naive implementation (fire-and-forget timeline requests, a hard-coded 90% scrobble, or treating HTTP 2xx as committed state) fails in practice under real conditions: Plex's own watched rule can auto-complete from a threshold `playing` report (so a naive extra scrobble double-counts plays), completion state commits asynchronously, short stops are dropped by the server, `scrobble`/`unscrobble` emit no push notification, offline playback/Home-user switching need scoped replay, and remote changes can clobber active state. The outbox + settle/confirmation + reconciliation design is the minimum needed to call the sync "full." Its pure policy pieces (watched rule/markers, coalescing, thresholds, conflict resolution, retry schedule) are deterministic and heavily unit-tested before any network integration runs.

---

## 7. Downloads, Security, Privacy, Licensing, and Distribution

### 7.1 Offline downloads and local playback (P0, required for 1.0)

Offline downloads are a **required 1.0 feature** (confirmed by the user; Plex Pass is available). Research and live probing resolved the mechanism:

- **Primary — original-part download (chosen):** authenticated `GET` of the selected version's `Media[].Part[].key` with the active per-server `X-Plex-Token`, using HTTP `Range` for resumable transfer. Live probe on the test server: `Range: bytes=0-1023` → **HTTP 206**, `Content-Range: bytes 0-1023/2883375978` matching `Part.size`, `Accept-Ranges: bytes`, `Content-Type: video/x-matroska`, strong `ETag`. This preserves the original video/audio/subtitle bitstreams (DV/HDR/Atmos, embedded PGS/ASS/SRT) and requires no server transcode. It is the same transport Plezy ships for its downloads (`resolveDownload` → part URL → native Range-resume download → rename; see §11.5). Part keys embed an analysis stamp, so the app **re-resolves the part key from current metadata by `ratingKey` before starting/resuming**; the metadata snapshot stores the version/part index to disambiguate.
- **Optional — official Download-Queue API:** the current PMS OpenAPI v1.2.5 defines a server-transcoded queue: `POST /downloadQueue` (get/create queue per client + user), `POST /downloadQueue/{queueId}/add?keys=/library/metadata/{rk}`, `GET /downloadQueue/{queueId}/items[/{itemId}]` (statuses `deciding|waiting|processing|available|error|expired`, `DecisionResult`, `TranscodeSession.progress/size/speed/complete`), `GET .../items/{itemId}/media` (returns file bytes; while transcoding returns `503` with `Retry-After` to poll), `DELETE .../items/{itemId}`, `POST .../items/{itemId}/restart`. Its output is a **transcoded, bitrate-capped** file (not original; DV P5 is untranscodable), so it is not the main path for quality-focused downloads. Use it only for an optional "Compatible"/smaller download variant after Phase 0/6 validation; legacy `/sync/*` is not in the current spec and is not planned.
- **Entitlement/legality:** the account is Plex Pass; downloads/sync are a Plex Pass feature and `sync`/`allowSync`/`download_certificates` are enabled on the test server. Part-file serving is the server's normal direct-play byte-range endpoint used by authorized clients; amberclad uses only authorized server tokens and never bypasses DRM/licensing. Some items may still be restricted or unavailable for download (e.g., server/licence policy); surface Plex's error text and keep the item playable online.
- **Format and offline playback:** AVPlayer alone cannot play local MKV. With AetherEngine, downloaded original files (including MKV/P7/embedded PGS) play offline through the same engine ingest path (local file URLs; the engine's loopback server still serves the native AVPlayer route, so the sandboxed build needs the network-server entitlement). HDR/DV/audio verification (H1–H18 equivalents) must be repeated for local-file playback, not only network streaming.
- **Subtitle/artwork sidecars:** embedded subtitles live inside the downloaded original and are handled by AetherEngine. External/sidecar subtitles use their stream metadata (Plex's sidecar stream endpoint; confirm exact URL in Phase 0 with an item that has an external subtitle). Artwork is fetched locally/cached from the same resolution as the metadata snapshot so Detail/Downloads render offline.
- **Integrity:** Plex exposes no checksum in part metadata (none found in research); use `Part.size` + `Content-Range` total, validate final byte count, persist ETag/Last-Modified when present, and compute/store a local SHA-256 on completion (verifiable on demand) without claiming server-side verification.
- **Downloads UI:** Download action on movie/episode pages, context menus, and playlist/collection rows with states (not downloaded, queued, downloading %, paused, downloaded, failed with Retry); version chooser (Original default; compatible variants only if the queue API is implemented); Downloads page (active queue, completed list, storage used, pause/resume/cancel, Retry, Reveal in Finder, Delete, Play Offline, Clear Finished); offline badge in Library/Detail/Player; an “Available Offline” filter. Completed downloads survive relaunch; partial files are cleaned up on cancel/failure according to policy.
- **Storage and background behavior:** downloaded originals, engine scratch space, and metadata live under a user-selected download folder (security-scoped bookmark) or the app container by default. Use a background-capable `URLSession` download task with persisted resume data and Range handling (or a custom Range-resuming downloader if background tasks do not cooperate with the bookmark/folder), a single active writer per download, pause/resume/cancel, bounded concurrency, disk-space checks before starting, and atomic temp→final rename. Failures leave actionable errors rather than corrupt files. Manage storage in Settings → Downloads and the Downloads page.
- **Offline metadata and playback state:** persist a per-download snapshot (title, artwork, version/media/part index, current part key resolved at download, duration, streams, chapters/markers, subtitle info, file path, size, downloaded/completed dates, profile/server IDs, hash). Offline Library/Detail/Downloads render from SQLite; offline playback runs the same `PlaybackSession`/`SyncEngine` state machine (local file as source), queues watch-state changes, and flushes them on reconnect (`updated`, `offline=1`) with no duplicate scrobbles. Starting/resuming a download re-resolves part keys from live metadata so analysis stamps never go stale.
- **Entitlement, revocation, and offline truth:** downloaded files remain playable while offline; on reconnect, reconcile access/entitlement and mark restricted/removed items clearly (never silently delete without user consent unless policy requires). If an item becomes unplayable/restricted server-side, explain it in the Downloads UI; do not circumvent DRM or licensing.
- **Verification:** download/complete/pause/resume/cancel/crash-recovery tests, offline launch with no network, file-integrity checks (size/range/SHA-256 where available), offline HDR/DV/audio tests, background/relaunch resume, Plex Pass lapse/server-unreachable behavior, disk-full and permission-denied scenarios, multi-part item handling, stale-part-key re-resolution, and delete/cleanup tests.

### 7.2 Security and privacy

- **Tokens:** account, Home-user, and resource tokens live only in Keychain (`kSecAttrAccessibleAfterFirstUnlock`), never in SQLite, UserDefaults, logs, crash metadata, analytics (none), diagnostics exports, or URLs shown to the user. A `Redactor` runs on all log messages and diagnostics.
- **Transport:** HTTPS with system trust evaluation for remote and `plex.direct` hosts; no certificate-validation bypass. Plain HTTP only for explicit local-network fallback, never auto-selected for a remote address. ATS configured narrowly; local network permission explained in onboarding/settings.
- **Sandbox:** App Sandbox on; `network.client`; `network.server` only for AetherEngine's loopback HLS server (and any local token proxy), bound to loopback and closed with playback; user-selected read/write only where needed. No dynamic code download/execution from third parties; the engine and its FFmpeg frameworks are embedded and reviewed at build time, not installed at runtime.
- **Data minimization:** no accounts/telemetry of our own; no analytics SDKs; no background beaconing. Outbound requests go only to the user's Plex account/server (and optional user-configured endpoints if added later, such as update feed). Logging is opt-in verbose for diagnostics and local only.
- **Household isolation:** all user-generated state and caches are scope-keyed. Sign-out wipes tokens and scoped local data after confirmation; downloads can be removed with the account. Shared image caches do not reveal item identifiers in filenames (or are purged on user switch).
- **Local history privacy:** "Clear local history" removes only local log rows and never changes server watch state; the UI says so. A separate clearly labeled setting controls whether local history is recorded; server sync remains an explicit toggle with a warning if disabled.
- **Diagnostics export:** user-initiated; includes redacted network/playback/sync timeline, server/app versions, engine/profile info, and no tokens, usernames/emails, full URLs with query secrets, or file paths outside the app/downloads. Preview/copy before sharing.

### 7.3 Licensing, attribution, and trademarks

- **SwifTube:** MIT (`Copyright (c) 2026 Avaneesh Inamdar`). Ported generic UI/geometry code and design tokens require preserving the copyright/permission notice in a `NOTICE`/About licenses screen. YouTube-coupled code is not copied.
- **Plezy, Strimr, and other open-source Plex clients:** research/reference only. Plezy is GPL-3.0 (Flutter + mpv); Strimr is GPL-3.0 (native SwiftUI); neither code nor assets may be copied into a non-GPL/proprietary build without changing the project's license and distribution plan. API paths, behavioral findings, and design trade-offs are fine to learn from.
- **AetherEngine (chosen playback host):** verified from its LICENSE/Package.swift (2026-12-24): LGPL-3.0 plus an **App Store / DRM exception** that applies to binary distribution (signing/re-signing, FairPlay-style DRM, redistribution, app-store terms) while **source-code obligations remain**—ship license/notices; publish complete corresponding source of any modifications under LGPL-3.0; do not imply endorsement. Default dependencies are FFmpeg dynamically linked (LGPL-2.1+, no GPL components), libdovi (MIT), dav1d (BSD-2); `LibTrueHD`/DTS:X/dual-layer/FEL still-reshaping/bitstream-clock are **off-by-default traits** that the integrator may enable only with its own patent licensing; `BitstreamMediaClock` is explicitly not for App Store builds. Keep notifications/About license screen, include a written offer/source link as required, keep FFmpeg dynamic, and re-run license review on every version upgrade. AetherEngine links statically through SPM; per its `docs/licensing.md`, closed-source hosts rely on the exception, must point source references at the exact tag built (no floating repo root) and publish any engine modifications under LGPL-3.0, with no separate written offer needed while that source pointer works. FFmpeg frameworks remain dynamically linked with license texts/build source links; LibTrueHD/dav1d/zimg/libzvbi/SMBClient notices are included only if those components/traits ship. Legal counsel should confirm before release.
- **KSPlayer (fallback option):** GPL-3.0 by default (requires open-sourcing your app) or a paid LGPL license; not planned for 1.0 unless AetherEngine fails and macOS behavior is validated with the vendor.
- **libmpv / VLCKit:** not recommended for shipping; mpv's default GPL build and embedding/custom-renderer constraints conflict with the native DV/Atmos/PiP architecture. Any lab use of Homebrew mpv is test-only and not linked into the app.
- **RPU conversion / FEL enhancements / heights:** P7→P8.1 RPU rewriting via libdovi is used by multiple shipping Apple clients; AetherEngine's `DolbyVisionFelCurves`/height traits are patent-gated and stay off unless separately licensed; `DualLayerDolbyVision` is not for distributed apps. Full per-pixel FEL reconstruction and TrueHD/DTS height rendering are out of 1.0 scope.
- **Plex / Dolby marks:** Amberclad is an independent client, not affiliated with or endorsed by Plex or Dolby. Do not bundle Plex logos/artwork or use "Plex" as the app's product name; use a factual compatibility statement ("works with your Plex Media Server") and follow Plex brand guidelines. Format badges like "Dolby Vision" are descriptive; confirm trademark usage/notices and avoid Dolby logos/certification claims without authorization. SwifTube's "YouTube look-alike" branding/icon feature is explicitly not carried over.
- **Test media:** only self-generated encodes or clearly licensed public demo/sample content; no pirated UHD Blu-ray remuxes.

### 7.4 Distribution and release

- **macOS 1.0:** Developer ID signed, hardened runtime, notarized DMG/ZIP; Sparkle auto-update can be added later (not in P0).
- **App Store:** possible only after sandbox, engine/license, and review-policy validation; treat as a separate track. App Store review of third-party video engines and "downloads" must be checked before promising it.
- **Beta:** internal dogfood builds first; external beta via TestFlight (macOS) or signed direct builds once crashes/sync are stable.
- **Versioning:** semantic app version + build; include `X-Plex-Version` as app version; device profile version separately versioned so server-facing behavior changes are explicit and testable.

---

## 8. Verification Strategy

### 8.1 Test layers

| Layer | Scope | How it runs |
| --- | --- | --- |
| **Core unit tests** | `PlexKit` request/response snapshots, decoding, profile builder, decision parser, timeline/scrobble request construction, auth state machine, websocket parsing, connection ranking; `PlaybackKit` planner matrix, marker policy, subtitle parsing, watch policy; `SyncKit` outbox coalescing, backoff, reconciliation, scope isolation; `AmbercladStore` migrations/transactions/cache | `swift test` on `AmbercladCore`; no network, deterministic clock/IDs/sleeper; fixtures in test resources |
| **App logic tests** | Ported pure geometry/transition math, route stack/forward history, sidebar auto-collapse, keyboard mapping, mini-player landing rules, image cache keys | XCTest/Swift Testing in app target |
| **UI tests** | Onboarding, browse, open player, mini player, settings, empty/error/offline states, keyboard navigation, VoiceOver labels | XCUITest with injected mock Plex backend for deterministic runs |
| **Integration tests (opt-in)** | Real Plex test server: JWT auth/refresh, Home-user switch → resource token exchange, resources, hubs, library paging, search, metadata, queue, decision/start/stop, timeline/scrobble/unscrobble, watched-rule prefs, bulk watched, SSE/WebSocket, downloads (P0, Plex Pass), watchlist feasibility | Env-gated test suite (`PLEX_TEST_*`, never committed); runs locally/nightly; recorded fixtures updated deliberately |
| **Manual hardware matrix** | HDR10/HLG/Dolby Vision, SDR tone mapping, audio, subtitles, PiP, display switching, HDR + mini player/theater | Checklist executed on real Macs/displays; diagnostics exported and attached to release notes |
| **Sync end-to-end** | Two Amberclad instances + Plex Web + offline/relay/sleep/crash/user-switch scenarios | Scripted manual pass per beta; automated where APIs permit |

**Plex test lab:** the test server is confirmed at `<test-server>:32400` (PMS `1.43.6.0-redacted`, API `1.2.5`, machine ID `<redacted-machine-id>`, claimed, Plex Web reachable, LAN HTTP identity verified; Plex Pass available). Authentication to the Plex account, test Home users (one PIN-protected), fixture media, and a QA build configuration (alternate bundle ID/container + client-ID override or a second Mac/VM) are the remaining Phase 0a items. Remote/relay scenarios require a non-LAN network path (e.g., cellular hotspot/VPN). Library fixtures cover movies, multi-version movies, shows with multiple seasons/specials, collections, playlists, downloads-eligible items, and the playback fixtures below; add at least one external SDR display and, if available, an HDR10 TV.

### 8.2 Playback and HDR/Dolby Vision verification matrix

Fixtures are defined in Appendix E.1. "XDR" = the test machine's built-in Liquid Retina XDR; "SDR" = an SDR display/mode; "external HDR10" = an HDR10-only display if available. Phase 0 records actual OS/display behavior before these become release gates.

| ID | Fixture / condition | Expected pipeline | Pass criteria |
| --- | --- | --- | --- |
| H1 | T01 SDR H.264/AAC MP4 | AetherEngine (original part) | Plays; `$videoFormat=.sdr`, route reported; baseline start time |
| H2 | T02 SDR H.264/AC-3/SRT+ASS MKV | AetherEngine ingest → loopback HLS | Video stream-copied, audio handled, both subtitle tracks selectable; no Plex transcode; no green/blank frames |
| H3 | T03 HDR10 HEVC MP4 | AetherEngine native (loopback) | Engine `$videoFormat=.hdr10`; EDR active on XDR; Info shows HDR10 + PQ/BT.2020; correct SDR tone-map |
| H4 | T04 HLG HEVC MP4 | AetherEngine native (loopback) | Engine `$videoFormat=.hlg`; HLG EDR on XDR; SDR tone-map correct; Info shows HLG |
| H5 | T05 DV P5 MP4 **and** HLS/fMP4 / Plex HLS | AetherEngine native; delivery-mode matrix | True DV on XDR (DV display mode), `$videoFormat=.dolbyVision`; no green/purple; SDR/external HDR10 behavior correct and labeled; **separately record whether file-URL, loopback HLS, and Plex HLS each deliver DV**; Plex transcode never selected |
| H6 | T06 DV P8.1 MP4 **and** HLS/fMP4 / Plex HLS | AetherEngine native; delivery-mode matrix | Same delivery-mode matrix as H5; true DV on XDR on macOS 26.4+ (confirm on 27.3); pre-26.4 behavior HDR10 and labeled if ever relevant |
| H7 | T07 DV P8.4 (HLG) MP4 **and** HLS/fMP4 | AetherEngine native; delivery-mode matrix | Same delivery-mode matrix; plays as Dolby Vision/HLG per display; `dvvC`/color constraints valid; label accurate |
| H8 | T08 HDR10 MKV + TrueHD 7.1/Atmos + PGS | AetherEngine ingest → native loopback (or software if needed) | Video copied, HDR10 EDR preserved (natural path); `$audioDelivery` decoded/bridged and labeled, never "TrueHD bitstream"; PGS visible without burn-in; Plex HLS fallback warns SDR burn-in/audio conversion |
| H9 | T09 DV P5 and P8.1 MKV + E-AC-3 + PGS | AetherEngine ingest → loopback native | True DV on XDR (`$videoFormat=.dolbyVision`); E-AC-3/JOC `.streamCopy` and labeled if Atmos; PGS works; Plex server remux result recorded for comparison; Plex video transcode blocked |
| H10 | T10 DV P7 MEL and FEL MKV + TrueHD + PGS | AetherEngine ingest with P7→P8.1 | MEL plays as true P8.1 DV (`.dolbyVision`; verified on XDR); FEL residual-dropped (or curve-folded if licensed) labeled; no frame corruption; Plex HLS DV fallback plays HDR10 base only and says so |
| H11 | T11 SDR H.264 MKV + DTS-HD MA + forced SRT | AetherEngine ingest → loopback (or software audio) | Audio decodes/converts without video re-encode; forced subtitle selected; A/V sync within tolerance through seek/rate |
| H12 | T12 HDR10 4K + quality cap/relay | Plex HLS Transcode source (SDR) or SDR version → AetherEngine | Pre-play warning explicit; Info shows Transcode/SDR (or SDR version); no HDR badge; controls remain usable |
| H13 | T05/T06 DV + quality cap/relay | Blocked Plex video transcode → original/SDR version | Player refuses automatic DV transcode with explanation; no bad-color stream starts; choosing an SDR version plays and is labeled; choosing original buffers/warns if bandwidth insufficient |
| H14 | T13 multi-version movie | Planner version picker + engine reload | On XDR, DV version chosen when original-playable; on SDR, equivalent SDR preferred; manual pick wins; reload preserves session/playhead/no duplicate scrobble; labels update |
| H15 | Display change / Low Power / battery mode while playing and before play | AetherEngine/system behavior | No crash or surface loss; Info/badges reflect EDR/DV/HDR10/SDR via `$videoFormat` accurately; no disruptive automatic stream restart mid-playback |
| H16 | HDR/DV playback through mini player, theater, full-screen, PiP, screen recording | Same persistent AetherPlayerView + AetherEngine | Mini/theater/full-screen preserve playback without black flash; `PictureInPictureSession` works on native/software routes; recording behavior recorded and labeled honestly; no SwiftUI material over video |
| H17 | T15 AV1 Main / VP9 edge cases | AetherEngine native loopback, software path, or Plex HLS fallback | No crash; AV1 Main HDR10 verified via loopback (Interstellar); VP9/unsupported codecs handled by engine/fallback; AV1 DV P10.x is not labeled Dolby Vision |
| H18 | Engine load failure/kill/route fallback mid-start or mid-play | AetherEngine errorInfo → recovery/fallback load | Clean cancellation/fallback within startup budget; no orphaned process/local server; session/playhead preserved for retry; Diagnostics explain the failure |

Each HDR/DV pass asserts: no tokens in logs/Info; engine reports expected `$videoFormat`/`$videoRoute`/`$audioDelivery`/`$errorInfo`; HDR/DV uses the native route (software-route HDR behavior recorded separately and not advertised as HDR unless proven); `$hasFirstFrameReadyForDisplay` gates the loading cover; EDR headroom/format diagnostics match the active path; no app-owned AVPlayerLayer or PiP controller bypasses AetherEngine.

### 8.3 Watch-state acceptance matrix

Each scenario is executed against a real Plex Web session and a second Amberclad instance unless noted. "Visible" means the UI/shelf reflects the change without manual refresh.

| ID | Scenario | Pass criteria |
| --- | --- | --- |
| S1 | Start playback on Amberclad | Plex Web dashboard/session list shows the active session within 10 s; Continue Watching includes the item with progress. |
| S2 | Pause, seek, resume, stop mid-item | Server `viewOffset` matches within tolerance (≤ 2 s) after each event; second client and Plex Web resume at that position; no phantom progress while paused/buffering. |
| S3 | Cross the watched rule (server threshold/credits-marker behaviour) and finish | Plex Web marks watched and play count increments exactly once (threshold auto-complete via playing report and explicit scrobble do not both fire); Continue Watching updates/removes appropriately; Next Up advances. |
| S4 | Stop before threshold (including a short stop under ~2 min) | Item stays in progress, not watched; server resume position matches the measured storage rule (short stops may remain local-only and are labeled); Home Continue Watching reflects server truth. |
| S5 | Mark movie/episode/season/show watched and unwatched from Amberclad | Changes appear in Plex Web and second client within 10 s; season/show leaf counts and badges are correct; bulk action partial failures are surfaced; unwatched clears `viewCount` but preserves history. |
| S6 | Mark watched/unwatched on Plex Web | Amberclad Home/History/detail reflect the change within ≤10 s with SSE/WS connected (≤15 s polling-only) and immediately on activation/refresh; active local playback playhead is not clobbered. |
| S7 | Simultaneous playback on two clients, same user, threshold crossing near-simultaneously | Server offset/watch state converges to the measured last-writer behavior; no stale retry overwrites a newer remote position; play count rises once per session effect, not twice. |
| S8 | Offline downloaded playback, then reconnect; remote already watched | Local progress/history recorded offline; queued state converges after reconnect; no duplicate scrobble if the server/another device already marked watched. |
| S9 | Quit or force-crash during playback | Relaunch recovers the last persisted playhead (within a few seconds) and flushes pending state; no duplicate timeline/scrobble effect. |
| S10 | Switch between two Home users (one PIN-protected) | Old playback/scrobble is attributed to the old user; new user's Home/history/queue are isolated; switching back shows the old user's state; no cross-user cache/outbox leakage. |
| S11 | Token revocation/expiry during playback or with pending rows | Playback/sync pauses, re-auth is offered without losing non-secret queued work; after re-auth for the same user, pending state flushes. |
| S12 | Switch between two servers / sign out | No state, downloads, or pending counts cross scopes; sign-out removes credentials and scoped local data after confirmation. |
| S13 | Sleep/wake, Wi-Fi→Ethernet, VPN loss, relay-only | No phantom progress during sleep/disconnect; reconnect resumes/reconciles; relay state is visible; no stale in-flight update clobbers newer state. |
| S14 | Quality/version switch and auto-next mid-playback | One logical session per item; no extra scrobble; playhead preserved across switch; previous item stopped/scrobbled before next item's playing report. |
| S15 | Plex server restart/update or unknown/extra fields | Client reconnects, tolerates unknown JSON, surfaces actionable errors, and does not corrupt outbox/watch mirrors. |
| S16 | Rewatch an already-watched movie/episode from the beginning to completion | Server play count/watched state follows the measured Plex semantics without duplicate scrobbles from the previous session; resume/Continue Watching behavior is correct; local History shows the new play. |
| S17 | Scrobble/unscrobble against lagging server metadata (fault-injected delay or repeated refetch) | Row stays `sent_unconfirmed` through the settle window; no duplicate scrobble is sent before confirmation; if the change is still not applied after settle, a bounded retry occurs; a late remote/observed change is handled by conflict policy. |

**Additional assertions:** request logs prove ordering (serial per scope), no tokens appear in logs/cache/DB/diagnostics, and outbox state after each scenario is empty or contains only rows explained by an intentional offline/failure condition. Automated SyncKit tests mirror each scenario with a fake clock and fake server before the real-server pass.

### 8.4 Performance, accessibility, and security gates

- **Launch/UI:** cached Home interactive < 1.5 s cold, < 0.5 s warm on the test machine; scrolling a 1,000-item poster library at 60 fps without main-thread I/O (Instruments Time Profiler / Hangs / Animation Hitches); image cache bounded and cancellable.
- **Playback:** Direct Play first frame < 1.5 s on LAN; Plex remux/transcode start < 3 s on test server; engine first frame ≤ 2–3 s on LAN with bounded CPU/memory and clean cancellation/cleanup across 50 cycles (no leaked localhost servers/processes); no avoidable dropped frames in a 20-minute 4K HDR run; stable memory; no leaks across 50 mini-player/theater cycles; auto-next without surface recreation/black flash.
- **Sync:** steady-state timeline traffic bounded (≤ 1 heartbeat per 10 s + state events); remote update visible within targets in §1.4; outbox survives 1,000 coalesced offline updates without unbounded growth.
- **Accessibility:** every control has a label/help; keyboard-only path covers browse → play → pause/seek → subtitles/audio → mini/theater/full-screen → back; VoiceOver announces state changes (playing/paused/buffering, skip pills, sync status); Reduce Motion replaces programmatic morphs with cuts while direct gestures remain tracked; color is not the only marker indicator; contrast of secondary text and glass controls is checked on light/dark and over bright video.
- **Security/privacy audit before beta:** grep logs/diagnostics/caches for token patterns; verify Keychain attributes; verify ATS/entitlements; confirm no unredacted URL/title/email leaks in diagnostics; verify sign-out/user-switch data removal; review third-party engine license notices (if any).

---

## 9. Delivery Roadmap

Estimates are **focused engineer-weeks for one senior Apple engineer** (ranges include integration/testing; agent assistance can compress calendar time but not lab/hardware verification). They assume a Plex test server and accounts are available at the start of Phase 0.

| Phase | Effort | Deliverables | Exit gate |
| --- | --- | --- | --- |
| **0a. Lab, fixtures & API/sync capture** | 2–2.5 wks | Plex test server (current stable + prior if feasible), accounts/Home users, QA second-client configuration, fixture media **sourcing starts day 1** (DV/Atmos demo clips have lead time; ffmpeg alone cannot create real DV RPUs); `amberprobe` harness; recorded API fixtures (OpenAPI v1.2.5 + live server); token-delivery spike; JWT PIN/nonce refresh + Home-user switch→resources token exchange; measured watched-rule modes/threshold auto-complete/`stopped` storage floor/commit latency, SSE `filters=playing,timeline` frames, play-queue responses, subtitle PUT selection; **Plex Pass Downloads API/original-part download behavior, headers/ranges/expiry/restrictions and offline metadata needs**; Home-user switch-token lifetime/revocation tests | Lab operational; all API/sync semantics and payloads captured as fixtures; threshold/behaviour/settle-window/stopped-floor values documented; JWT refresh + per-server token exchange verified; token-delivery mechanism chosen; Home-user offline-switch behavior documented; **download mechanism and fallback path documented with Plex Pass fixtures**; no open lab blockers |
| **0b. HDR/DV + remux-engine gate** (partly parallel with 0a) | 1–1.5 wks | AetherEngine `7.86.0` runtime/sandbox gate: SPM build with Xcode 27.3/Swift 6.4; `network.client` + `network.server` loopback under App Sandbox; hardened-runtime FFmpeg frameworks; remote Plex input with `httpHeaders`; **working artifact** on target XDR: real P7 FEL MKV → P7→P8.1 → local fMP4 HLS → AVPlayer real DV; P5/P8.1/P8.4 via HLS and via file URL; Plex Direct Stream/HLS comparison; Atmos copy/TrueHD-DTS bridge; PGS/ASS; PiP/AirPlay; startup/CPU/memory/teardown | Go/no-go memo + working artifact: sandboxed build passes, target DV fixtures (P5, P8.1, P8.4, P7→P8.1; file vs HLS delivery recorded) verified, remote Plex input works, budgets measured, dependency/maintainer risk accepted. License/exception text and default trait set are already verified; remaining gate is runtime/integration/performance. Failure triggers the §10.2 scope renegotiation before Phase 1 |
| **1. Foundation & connect** | 2–2.5 wks | XcodeGen project + core packages; design tokens/glass primitives ported; minimal shell/icon rail/route stack/no-tab top search; Keychain vault, persistent client ID + Ed25519 signing key, JWT PIN sign-in/refresh (+ legacy fallback flag), resource accessToken exchange, discovery/probing, Home user picker/switching, session scoping, onboarding, toasts, logging/redaction | Clean sign-in → server → Home → Home user with JWT refresh and per-server tokens; relaunch restores scope; switching user/server isolates state; 498/expired PIN/managed-switch failure and offline plex.tv handled; unit tests for auth/discovery/scoping pass |
| **2. Browse & library** | 2.5–3 wks | PlexKit endpoints + cache repositories; Home hubs (Continue Watching, Next Up, Recently Added, library rows); Library grids + sort/filter; Movie/Show/Season/Episode pages; Collections/Playlist browse; Search + recent searches; image pipeline; loading/empty/error/offline states | Browse/search/navigate a real 1,000+ item library on LAN and from cache with server disconnected; Home user switch changes data; no placeholder UI; fixtures cover endpoints |
| **3. Playback core + engine integration + sync write path** | 4.5–5.5 wks | `PlaybackCoordinator` + `PlaybackPlanner` + `PlaybackHost`; persistent `AetherPlayerView`/AetherEngine baseline player page; **all load-source kinds** (original part via engine native/software routes incl. P7→P8.1 and audio/subtitles, Plex HLS fallback source, local downloaded files); `PictureInPictureSession`/Now Playing opt-ins; Playback Info from engine-published truth; stall recovery; **`SyncEngine`/outbox as the single timeline/scrobble write path from the first build** (sent-unconfirmed settle logic included); basic mini-player handling | H1–H18 pass at player level on real hardware; P7 FEL→P8.1 true DV verified in-app; no Plex DV transcode; engine teardown clean; S1–S5 basic sync works with outbox/settle logic (threshold auto-watch and scrobble never both fire) and no fire-and-forget writes; daily dogfood build on real library |
| **4. Watch-state sync hardening** | 2–2.5 wks | Reconciliation/conflict rules, sent-unconfirmed settle/recheck, SSE/WebSocket + polling, watched-rule prefs/markers calibration, explicit mark watched/unwatched (episode/season/show), history log, offline queue, quit/sleep/crash hooks, scope switch flush, Sync Status UI, diagnostics, fault-injection tests | S1–S17 matrix passes against Plex Web + second Amberclad/QA client; automated SyncKit tests cover coalescing/reconciliation/settle; no duplicate scrobble in fault-injection runs |
| **5. SwifTube presentation & player polish** | 3–3.5 wks | Port the SwifTube single-surface presentation layer: measured inline↔mini↔theater↔full-screen portal, gestures, chrome/scrubber/markers, Up Next rail, skip pills, text subtitle overlay, Dynamic Theater (P1); display/Low Power/PiP/recording warnings; version/quality edge cases; HDR transitions verified in every presentation state | H1–H18 pass through all presentations (inline/mini/theater/full-screen/PiP) with no HDR flash or black frames; mini/PiP/theater preserve A/V; 50-cycle checkpoint passes; reduce-motion/keyboard paths verified |
| **6. Downloads (P0), settings & feature completeness** | 3.5–4.5 wks | **Downloads/offline (required 1.0 sub-track):** download engine (Plex API or authenticated resumable original fetch), quality/version selection, pause/resume/cancel/retry, storage/bookmarks, progress UI, Downloads page, offline metadata snapshots, local-file playback through the engine, offline sync + entitlement reconciliation, integrity/cleanup tests; History UI; Watchlist (if Phase 0 validates API); playlist management; complete Settings sections; keyboard/menu/Search menu/URL scheme; context menus; accessibility; preload/trickplay/person extras as capacity allows | P0 checklist complete including **all downloads scenarios (offline launch, MKV/P7 local remux, pause/resume/crash recovery, Plex Pass/revocation behavior, storage cleanup)**; every P1 item either done or explicitly deferred with user approval; UI/accessibility tests pass; no dead controls/placeholders |
| **7. Beta hardening & release** | 1.5–2 wks | Instruments/performance fixes; server-version + connection-churn testing; remux/long-session soak; crash/edge bug burn-down; privacy/license audit; notarized signed beta build + release notes/user guide; support diagnostics instructions | S/H matrices green on release candidate; no open P0/P1 crashes or sync corruption; security/licensing sign-off; 1.0 release candidate approved |

**Totals:** Summing the listed ranges gives **22.0–27.5 engineer-weeks**; because Phase 0b is partly parallel with 0a, elapsed time may be ~0.5–1 week less—plan for **roughly 22–28 weeks** for the recommended AetherEngine + downloads 1.0, assuming the Phase 0b gate passes. A daily-driver build with full DV/MKV playback and hardened sync (through Phase 4) is realistic around **14–17.5 engineer-weeks**; the required downloads sub-track lands in Phase 6 before 1.0. If AetherEngine fails and an in-house FFmpeg+libdovi wrapper is chosen, add **+2–4 engineer-weeks** in Phase 3. Downloads are required, not optional; Watchlist remains the only feature that can be dropped if its account API proves unavailable.

**Sequencing rules:**

- **Full DV is critical-path, not a late option.** Phase 0b must produce a working P7 FEL→P8.1→DV artifact before Phase 1 UI investment; the engine integration lands in Phase 3 alongside the first real player, not in a late hardening phase. There is no "skip the engine work and call it done" exit when full DV is a hard requirement—failure is a scope renegotiation, not a silent downgrade.
- **Sync from day one.** `SyncEngine`/outbox is the only write path in Phase 3; Phase 4 adds edge cases, SSE/WebSocket/polling, watched-rule/marker calibration, bulk actions, and fault injection. No fire-and-forget timeline calls are ever shipped, even in alpha.
- Phase 0a and 0b overlap; fixture acquisition starts on day one. Phase 1 starts only after the Phase 0b go/no-go, because Xcode target/architecture and scope depend on it.
- Phase 5 presents the same persistent `AetherPlayerView` (engine-hosted layer) through SwifTube's portal/mini/theater transitions; re-run HDR checks in every presentation state, not only inline.
- Phase 6's **downloads sub-track is P0 and required in 1.0** (Plex Pass confirmed available); its API/mechanism is validated in Phase 0 and its UI/data model must not be cut. Optional P1 extras (watchlist, playlist editing, person page, Dynamic Theater, preload, trickplay) are pulled in only after P0 exit and must not delay downloads or the AetherEngine playback core.

---

## 10. Risks, Open Questions, and Decisions Needed

### 10.1 Risk register

| # | Risk | Likelihood / impact | Mitigation / gate |
| --- | --- | --- | --- |
| R1 | Apple has no Profile 7 decoder, Plex cannot legally transcode DV, and macOS true DV is limited to DV-capable built-in/Pro Display XDR (external HDR10 displays get HDR10) | High / High | AetherEngine with P7→P8.1 conversion (MEL lossless; FEL policy explicit); never send DV to Plex transcode; honest display/fallback labeling; Phase 0 hardware matrix; user scope decision if native DV paths fail |
| R2 | Plex server/client-profile APIs are undocumented or change between PMS versions; decisions/remux behavior differ from expectations | High / High | Typed `PlexKit` boundary, golden fixtures, multi-version tests, tolerant decoding, capability probes, diagnostics with decision reason; no fake assumptions |
| R3 | Watch-state races, duplicate scrobbles, stale timeline overwriting remote state, Home-user leakage | Medium / High | Dedicated `SyncEngine` + outbox + reconciliation design (Appendix C); deterministic tests; S1–S17 real-server matrix; scope-keyed storage invariants |
| R4 | Token delivery to Plex part-URL/HLS inputs breaks headers on segments, or query tokens leak | Medium / High | Phase 0 spike of loopback token-injecting proxy vs header options; `MediaRequestBuilder` encapsulation; redaction tests; never log/display tokens |
| R5 | Plex Pass/account gating and account-API changes (new JWT auth rollout, March 2026 managed-user token change) block expected features | Medium / Medium | Plex Pass is confirmed available; verify live with viewer feature flags + `/media/providers` owner features on the test account; feature-gate and explain in UI; downloads are required and Phase 0 resolves their exact API; watchlist remains P1 feasibility; JWT-first auth with legacy fallback, token refresh, 401/403 resilience, and fixtures for both flows |
| R6 | AetherEngine dependency risk: young project (first release April 2026), single maintainer, 226 open issues, rapid release cadence, Swift 6.4/Xcode 27 requirement, sandbox/loopback/hardened-runtime integration complexity | Medium / High | License/exception and default dependencies verified; Phase 0b runtime/sandbox/performance gate; pin version 7.86.0, review release diffs, keep notices/source obligations, keep network.server loopback-only; retain in-house FFmpeg+libdovi wrapper or paid KSPlayer contingency; explicit user approval for the dependency |
| R7 | SwifTube-style presentation coordinator + HDR surface port causes regressions (HDR flash, PiP layer loss, geometry bugs) | Medium / Medium | Port pure geometry/transition models with tests; trim Shorts/tabs; keep the single persistent `AetherPlayerView`/engine and never bypass its hosted layer; build core mini/theater first; defer dynamic theater window shrink to P1; HDR checks in every transition test |
| R8 | MKV/P7/PGS/TrueHD/DTS/DV-profile coverage gaps or audio-quality overclaims | High / Medium | AetherEngine loopback remux (video stream-copied) or software decode; explicit P7/FEL/audio/subtitle policies; labels reflect actual output; Plex server fallback with warnings; Playback Info explains every conversion; H1–H18 matrix |
| R9 | Remaining lab gaps: authenticated Plex account/Plex Pass sign-in, test fixtures/Home users, legal DV/Atmos sample acquisition lead time, external HDR display availability | Medium / Medium | Test server and Plex Web confirmed reachable; Phase 0a generates a Plex sign-in PIN for the user and captures fixtures with the Plex Pass account; source fixtures immediately; use legal public demo clips/own encodes; mark hardware-specific gates as blocked, not "passed" |
| R10 | Large libraries/4K HDR performance or remux memory/CPU/startup regressions | Medium / Medium | Paging, lazy grids, image downsampling/cache, off-main SQLite, remux startup/cancel budgets, Instruments gates, memory/CPU soak tests |
| R11 | Trademark/licensing/patent issues (Plex branding, Dolby marks, AetherEngine/FFmpeg LGPL, libdovi, FEL height rendering patents, SwifTube/Plezy/Strimr licenses) | Medium / High | Attribution/NOTICE, no Plex assets/name, no GPL code copy, actual license-file audit, FEL curve-fold/height rendering disabled unless licensed, legal review before beta/marketing |
| R12 | Scope creep (music/photos/iOS/tvOS/multi-window/casting/DVR) delays 1.0 | Medium / Medium | Explicit non-goals §1.2; P0/P1/P2 gates; pull P1 extras only after P0 exit |
| R13 | Platform floor choice (macOS 26.4+ vs 15+) alienates users or complicates DV support | Medium / Medium | Recommend macOS 26.4+ for guaranteed Liquid Glass + P8.1 DV; if older support is required, gate P8.1 DV by OS and budget extra test/fallback work; decide before Phase 1 |
| R14 | P8.1/DV behavior differs from the current Dolby/Apple matrix (P8.1 OS floor, external display conversion, Low Power/battery SDR) | Medium / Medium | Phase 0 tests on macOS 27.3 XDR + SDR/external display + battery settings; capability gates in profile; labels from observed state, not assumptions |

### 10.2 Confirmed decisions (user, 2026-12-24)

| # | Decision | Resolution | Impact on plan |
| --- | --- | --- | --- |
| 1 | SwifTube reference | **Confirmed:** local macOS SwifTube 2.2.0 project | `SWIFTTUBE-ANALYSIS.md` is the UI/design basis; no adjustment for the closed-source iOS SwiftTube app |
| 2 | Platform / OS floor | **Confirmed:** macOS-first; **macOS 26.4+**, Apple silicon | Liquid Glass everywhere; no pre-26.4 matte fallback or P8.1 OS gating required; iOS/tvOS remain out of 1.0 |
| 3 | Dolby Vision scope | **Confirmed:** §1.3 contract — native P5/P8.1/P8.4; P7→P8.1 with MEL lossless and FEL residual dropped by default; no Plex DV transcode; honest HDR10/external-display labels; full FEL reconstruction out of 1.0 | AetherEngine default traits stay off; no separate Dolby/DTS licensing track assumed |
| 4 | Playback host (AetherEngine) | **Confirmed:** AetherEngine approved, subject to the Phase 0b runtime/sandbox/performance gate | Include AetherEngine SPM dependency, `network.client` + `network.server`, LGPL notices/source obligations, pinned version 7.86.0, in-house fallback only if the gate fails |
| 5 | Plex Pass & offline downloads | **Confirmed:** Plex Pass is available; **offline downloads are required in 1.0** | Downloads move to **P0** (scope, feature matrix, success criteria, §7.1, Phase 0a + Phase 6 required sub-track); no "ship without downloads" gate; Watchlist is the only P1 feature that may be dropped if its API is unverified |
| 6 | Distribution | **Confirmed:** Developer ID–notarized direct distribution | No Mac App Store requirement; sandbox + hardened runtime + notarization; LGPL source/notice obligations still apply for AetherEngine/dynamic FFmpeg; App Store/DRM exception not relied upon |
| 7 | Name | **Confirmed:** **Amberclad** | Bundle identifier still to be chosen before Phase 1 project generation |
| 8 | Test server | **Confirmed:** `<test-server>:32400`, Plex Web accessible; Plex Pass available | PMS 1.43.6.0-redacted, API 1.2.5, machine ID `<redacted-machine-id>`, claimed; LAN HTTP verified; Plex account/Plex Pass sign-in needed for authenticated fixtures (probe will generate a PIN) |

### 10.3 Remaining items to settle in Phase 0/1

1. **Signing team (bundle ID decided 2026-12-24):** bundle identifier is **`com.amberclad.app`**; Phase 0b harness builds are unsigned/ad-hoc for now (user-approved). The Apple developer team ID is needed before Phase 1 project generation/notarized builds; notarial credentials configured later.
2. **Plex account authorization (completed 2026-12-24):** `amberprobe login` completed the JWT PIN flow for the Plex Pass account; probe state is owner-only at `~/.local/share/amberclad-probe/state.json`. Four Home profiles exist (Owner admin, User A, User B, Guest); admin→User A switch and per-server token exchange were verified read-only, including distinct watch state. Still needed for tests: a non-admin switch/PIN matrix and a chosen restricted/Guest test case (no changes made to existing profiles).
3. **Test library contents and fixture media (partly done):** test-server libraries and sample items are confirmed and captured as fixtures (Movies 347, TV 346, Music 0; HDR10 HEVC/AV1 4K, VC1/TrueHD, AV1/Opus, PGS/SRT, markers, chapters, extras). A 2026-12-24 full inventory scan proved the server holds **zero Dolby Vision items** (347 movies + 346 shows + 15,429 episodes; only "dovi" substring hits were person names). **Sourcing researched and acquisition approved in full (①+②+③+④) 2026-12-24; user then ordered the agent to download everything.** Status: Jellyfin P5/P8.1/P8.4 6/6 downloaded + checksum/DOVI verified (video-only patterns); FATE 6/6 verified (real-P8.4 `dv84.mov`, genuine dual-layer P7 `el=1`); **Wayback dvtest jackpot — archived real MakeMKV P7-FEL/P7-MEL/P8.1 + P5 Amaze MKVs close the former "no legal P7 MEL/FEL" gap; Amaze verified as 4K60 P5 with real E-AC-3 JOC Atmos bed and played end-to-end through AetherEngine (`dolbyVision` format, loopback, JOC streamCopy)**; Dolby kit zips are fingerprint-blocked direct but its official `24fps.zip` (Patterns Of Nature P5/P8.1/P8.4, all DD+JOC) is archived on Wayback and downloading. Remaining dvtest files + `24fps.zip`: downloads left running but **all fixture verification/server-upload/matrix work DEFERRED 2026-12-25 by user decision** ("mark the testing as to be completed later; continue building the UI"). DTS and external sidecar subtitle fixtures remain separate gaps. Exact URLs/checksums: `docs/phase-0/fixture-acquisition.md`; verification gate: `Tools/verify-dv-fixtures.sh` (DOVI record + checksums + per-frame RPU — no DOVI record = not DV).
4. **Lab extras:** whether an external HDR10 display/TV and a non-LAN network path (for remote/relay tests) are available; Home-user test profiles can be created on the test server if the account permits.
5. **Downloads API verification (resolved 2026-12-24):** primary mechanism chosen and probe-verified — authenticated original-part download with Range resume (HTTP 206, `Content-Range` matches `Part.size`, ETag, `Accept-Ranges`); the official `/downloadQueue` API (OpenAPI v1.2.5) is documented as the optional server-transcoded "Compatible" variant. Remaining: exercise `/downloadQueue` live when implementing Phase 6, and re-resolve part keys by ratingKey before resume.
6. **Watchlist API** (Phase 0/2): confirm whether a current account watchlist API is usable; if not, hide the P1 Watchlist surfaces rather than shipping dead UI.
7. **AetherEngine notices/attribution** reviewed before beta; include `LICENSE`/third-party notices and source-offer link in About/Licenses.

---

## 11. References

All web sources were consulted on **2026-12-24** unless stated. Community-reported items are labeled; platform/API behavior is still to be reconfirmed on the target machine in Phase 0.

**Research confidence.** High: Apple documentation/SDK headers (HDR eligibility, metadata, EDR, TN3145), the core Dolby Vision profile matrix (five, 8.1, 8.4; no P7 decoder) corroborated across Apple/Dolby/industry sources, and Plex's inability to transcode/dolby-tone-map DV. Medium: the exact macOS/iOS 26.4 OS floor for native P8.1 DV (Dolby's matrix is a JS-rendered page; its full HTML was fetched, but device validation is still needed), Low Power/battery side effects, current Plex entitlement/remote-streaming policies, and Plex's DV-remux behavior (community reports, not staff contract). AetherEngine's LGPL-3.0 + App Store/DRM exception, dependencies, and capabilities were verified from the repo; its runtime/sandbox/performance behavior and single-maintainer/young-project risk remain Phase 0 gates. Unknown/to be measured: file-based (non-HLS) DV playback in AVPlayer, actual behavior of Plex's MKV→HLS remux for DV, remaining AetherEngine behavior on this Mac (sandboxed app, PiP/Now Playing, subtitles, DV/P7 fixtures — HDR10/SDR playback of four Plex titles is already verified in Phase 0b), and this Mac's exact external-display/battery/PiP behavior. Wherever a claim drives an implementation decision, it appears as a Phase 0 gate in §9/Appendix E.

### 11.1 Project inputs (local, authoritative for SwifTube)

- **SwifTube 2.2.0** — local checkout, commit `fe9035d646a7e522f4c2a73d1aace49149d30a4a` (`Release SwifTube 2.2.0`, 2026-12-24), MIT. Primary files: `README.md`, `project.yml`, `docs/swiftube/*.png`, `SwifTube/App/Theme.swift`, `AppSettings.swift`, `AppState.swift`, `Tabs.swift`, `SwifTubeApp.swift`, `Views/SidebarView.swift`, `Views/Home/HomeView.swift`, `Views/Components/{Components,VideoCard}.swift`, `Views/Watch/WatchView.swift`, `Views/Library/LibraryViews.swift`, `Views/Settings/SettingsView.swift`, `Player/PlayerController.swift`, `Player/PlayerSurface.swift`, `Player/PlayerSurfacePortal.swift`, `Player/PlayerPresentationCoordinator.swift`, `Services/LibraryStore.swift`, `SwifTubeTests/SwifTubeTests.swift`. Details in [`SWIFTTUBE-ANALYSIS.md`](SWIFTTUBE-ANALYSIS.md).
- **Name disambiguation (not the basis of this plan):** iOS closed-source "SwiftTube" — <https://swifttube.guillevc.dev> and <https://github.com/guillevc/swifttube> (feedback/issues repo; source not public).
- **Local test-machine facts (2026-12-24):** macOS 27.3 (26C62), Xcode 27.3, MacBook Pro (Apple silicon) with Liquid Retina XDR; XcodeGen 2.49.1; FFmpeg 9.1 (libx265, libsvtav1, libvpx-vp9, VideoToolbox); Homebrew mpv 0.42.0 with libplacebo 7.387.0; `mpv(1)` manual statements on `--target-colorspace-hint-mode=source-dynamic` (“does not send full HDR10+ or Dolby Vision metadata, but uses that information to produce HDR10 with per-scene luminance values”) and DV metadata handling.
- **Apple SDK headers inspected locally (macOS 27.3 SDK):** `AVPlayer.h` (`eligibleForHDRPlayback`, `AVPlayerHDRMode` unavailable on macOS), `AVPlayerItem.h` (`appliesPerFrameHDRDisplayMetadata`, default YES), `CoreMedia/CMFormatDescription.h` (`kCMVideoCodecType_DolbyVisionHEVC = 'dvh1'`), `NSScreen.h` (extended dynamic range headroom values).

### 11.2 Apple documentation and platform guidance

- `AVPlayer.eligibleForHDRPlayback` — <https://developer.apple.com/documentation/avfoundation/avplayer/eligibleforhdrplayback>
- `AVPlayer.eligibleForHDRPlaybackDidChangeNotification` — <https://developer.apple.com/documentation/avfoundation/avplayer/eligibleforhdrplaybackdidchangenotification>
- `AVPlayerItem.appliesPerFrameHDRDisplayMetadata` — <https://developer.apple.com/documentation/avfoundation/avplayeritem/appliesperframehdrdisplaymetadata>
- `AVPlayerLayer` — <https://developer.apple.com/documentation/avfoundation/avplayerlayer>
- `AVPictureInPictureController` — <https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller>
- **TN3145: HDR video metadata (Dolby Vision Profile 8.4)** — <https://developer.apple.com/documentation/technotes/tn3145-hdr-video-metadata>
- **Displaying HDR content in a Metal layer** (macOS custom HDR rendering; system tone mapping) — <https://developer.apple.com/documentation/metal/displaying-hdr-content-in-a-metal-layer>
- **Apple Support 102205 — Play HDR video on Mac** (Dolby Vision vs external HDR10 displays; battery/power optimization; published 2026-03-10 per research) — <https://support.apple.com/en-us/102205>
- **Apple Support 102339 — HDR and format matching on Apple TV 4K** (Match Dynamic Range; published 2026-11-12 per research) — <https://support.apple.com/en-us/102339>
- **Apple Support 106336 — Dolby Vision Profile 8.1 on Apple TV 4K** (tvOS 17 per research) — <https://support.apple.com/en-us/106336>
- **Apple HLS Authoring Specification** (Dolby Vision `SUPPLEMENTAL-CODECS`/`VIDEO-RANGE`, fMP4/HLS rules) — <https://developer.apple.com/documentation/http-live-streaming/hls-authoring-specification-for-apple-devices>
- **Apple TV 4K technical specifications** (Dolby Vision, audio formats, AV1) — <https://www.apple.com/apple-tv-4k/specs/>

### 11.3 Dolby Vision, playback, and Plex behavior sources

- **AetherEngine** — <https://github.com/superuser404notfound/AetherEngine> (repository, `LICENSE`, `Package.swift`, `docs/installation.md`, `docs/guide.md`, `docs/api.md`, README; v7.86.0, 2026-12-24; copyright 2026 Vincent Herbst). Key evidence: LGPL-3.0 plus “APP STORE / DRM EXCEPTION” (binary distribution path only; source obligations remain); SPM; macOS 14.4+/iOS/tvOS 17.4+/visionOS/Catalyst; Swift 6.4/Xcode 27; remote HTTP(S) via `URLSession`/AVIOReader with `LoadOptions.httpHeaders`; loopback fMP4 HLS requiring `network.server` + `network.client` in sandboxed apps; six off-by-default patent-gated traits; FFmpeg LGPL-2.1+ dynamic frameworks, libdovi MIT, dav1d BSD-2. Related issues: #363 (auth fallback), #1310 (DV record without RPU → base-layer fallback; “reproduces on the Mac”), #1144 (AV1 on tvOS). Maturity at access: 621 stars, 211 forks, 226 open issues, created 2026-04-12, single maintainer, release 7.86.0 on 2026-12-24.
- **KSPlayer** — <https://github.com/kingslay/KSPlayer> (GPL-3.0 by default; paid LGPL tier; paid feature list includes DV/Atmos/P7/height layouts with tvOS/iOS emphasis; macOS parity not documented — negotiation fallback only).
- **Dolby Vision Profile Support on Apple** — Dolby (documentation.plata.dolby.com; JS-rendered matrix, full HTML consulted 2026-12-24): Mac P5/P8.4 from iMac Pro (2017); P8.1 from macOS 26.4 + P5; Apple TV 4K P8.1 from tvOS 17; AV1-DV P10.x requires hardware AV1 and newer OS. Reconfirm P8.1 on the target Mac in Phase 0.
- **Plex and Dolby Vision (community/staff evidence, to validate in Phase 0):** Plex staff statement that Plex has no Dolby license to transcode/tone-map DV — <https://forums.plex.tv/t/841630>; DV 8.1 MKV direct-play/direct-stream report — <https://forums.plex.tv/t/944822>; Plex tvOS client profile/remux observations in Rivulet issue #45 — <https://github.com/l984-451/Rivulet/issues/45>. These are community sources, not a Plex contract; Phase 0 records actual behavior on the test server.
- **mpv** — local Homebrew mpv 0.42.0 / libplacebo 7.387.0 manual, plus release notes <https://github.com/mpv-player/mpv/releases> (used only as lab reference; not a shipping dependency).

### 11.4 Open-source projects reviewed

- **Plezy** — <https://github.com/edde746/plezy> (GPL-3.0; Flutter + mpv; research/reference only).
- **Strimr** — <https://github.com/wunax/strimr> (GPL-3.0; native SwiftUI Apple client; research/reference only).
- **AetherEngine** — <https://github.com/superuser404notfound/AetherEngine> (LGPL-3.0 + App Store/DRM binary exception; SPM; no built-in UI; license verified; runtime/sandbox gate pending in Phase 0 — see §11.3).
- **KSPlayer** — <https://github.com/kingslay/KSPlayer> (GPL-3.0 or paid LGPL; paid feature tier emphasizes DV/Atmos/P7/height layouts on tvOS/iOS; macOS parity undocumented; negotiation fallback only — see §11.3).

### 11.5 Plex API sources

- **Plex Media Server OpenAPI v1.2.5** (official; fetched 2026-12-24; 5.4 MB page extracted) — <https://developer.plex.tv/pms/>. Primary contract for timeline (`POST /:/timeline`), scrobble/unscrobble, play queues, universal decision/start, hubs/search/sections/metadata, profile augmentations (verified directive set and quirks in §4.5), eventsource. Known spec errors noted in Appendix D (search response shape, eventsource param example, websocket path, subtitle details).
- **Plex Pro Week '25 — API/JWT announcement** — <https://www.plex.tv/blog/plex-pro-week-25-api-unlocked/> (Ed25519 device JWT flow, 7-day tokens, nonce refresh, 498/422/429).
- **plx-native — PMS API reference (community, live-measured on PMS 1.43.x, Jul–Dec 2026)** — <https://github.com/plxnative/plx-native/blob/main/docs/pms-api.md> (timeline thresholds/storage, hubs, search traps, DOVI fields, subtitle PUT selection, profile behavior, SSE/WS, sorting/filtering, artwork).
- **python-plexapi** — <https://python-plexapi.readthedocs.io/en/stable/_modules/plexapi/myplex.html> (resources, GDM, `markPlayed`/`markUnplayed`, `switchHomeUser`, signout), plus issue #1598 on the March 2026 managed-user token change/revert — <https://github.com/pushingkarmaorg/python-plexapi/issues/1598>.
- **Plex forums** — managed-user session attribution via public API (2026-03-08): <https://forums.plex.tv/t/third-party-app-managed-user-session-attribution-via-public-api/936928>; security thread on managed-user tokens: <https://forums.plex.tv/t/information-related-to-security-vulnerabilities/935164>.
- **Other open-source implementations consulted:** dart_plex playback/streaming/account docs — <https://pub.dev/documentation/dart_plex/latest/dart_plex/PlexPlaybackApi-class.html>; rust `plex-api` transcode source — <https://docs.rs/plex-api/latest/src/plex_api/server/transcode/mod.rs.html>; plex-for-kodi (official Plex repo) — <https://github.com/plexinc/plex-for-kodi>; ether (Go) — <https://github.com/braedonsaunders/ether>; Plezy source tree — <https://github.com/edde746/plezy>.
- **Plex support articles** — Skip TV Show Intros: <https://support.plex.tv/articles/skip-content/>; Credits Detection: <https://support.plex.tv/articles/credits-detection/>; Plex Pass Feature Overview: <https://support.plex.tv/articles/201751006-plex-pass-feature-overview/>; Network ports: <https://support.plex.tv/articles/201543147-what-network-ports-do-i-need-to-allow-through-my-firewall/>.
- **Offline downloads research (2026-12-25):** OpenAPI v1.2.5 Download-Queue endpoints (`/downloadQueue`, `/downloadQueue/{id}/add`, `/items`, `/decision`, `/media`, `DELETE`, `/restart`) — <https://developer.plex.tv/pms/>; Plezy direct original-part download + Range-resume design (reference only; GPL-3.0) — `lib/media/download_resolution.dart`, `lib/media/media_server_client.dart`, `lib/services/download_manager_service.dart`, `lib/utils/media_server_http_client.dart` in <https://github.com/edde746/plezy>; legacy `/sync` listing (community, not in current spec) at <https://plexapi.dev/api-reference/sync/list-sync-items>; live probe evidence in `docs/phase-0/LAB.md`.

**Confidence:** Contract items [O] come from OpenAPI v1.2.5 and Plex's own articles/blog; [C] items come from live community measurements on PMS 1.43.x (plx-native) and open-source clients, corroborated across at least two implementations where possible. Everything marked “Phase 0” in Appendix D is a fixture to capture on the actual test server and target account tiers; none of it has been exercised by an app yet.

---

## Appendix A. Design Tokens to Port from SwifTube

These are the concrete, reusable values from SwifTube's `Theme.swift`, cards, sidebar, chips, and player surface. Generic files may be ported with the MIT notice (`Copyright (c) 2026 Avaneesh Inamdar`); anything coupled to `AppState`, YouTube models, or `PlayerController` should be reimplemented against Amberclad's own types.

| Token / component | Value / behavior | Amberclad use |
| --- | --- | --- |
| Dark background | `#000000`; elevated `#1C1C21`; selected `#1C1C21`; border `#26262B`; hairline white 7% | True-black Home/Library/Player pages and Settings |
| Light background | `#FFFFFF`; elevated `#EFEFF2`; selected `#ECECF0`; border `#E2E2E7`; hairline black 7% | Same layouts in Light mode |
| Text | Primary `#F5F5F7` / `#18181B`; secondary `#A1A1AA` / `#52525B`; tertiary `#71717A` | Titles, metadata, notes |
| Accents | Stream Red `#FF1744`, Pink `#FF3B8D`, Purple `#A855F7`, Blue `#3B82F6` (default), Teal `#14B8A6`, Green `#22C55E`, Amber `#F59E0B` | User-selectable accent (same seven, new palette name) |
| Semantic | danger `#FF453A`, success `#30D158`, warning `#FFD60A` | Sync errors, confirmations, HDR warnings |
| Radii | Card 14 pt; thumbnail 11 pt; mini/inline player 14 pt; root viewport 17 pt; pill capsule | Same hierarchy |
| Typography | Page title 26 pt heavy (settings 25); section header 16 pt bold; card title 14.5 pt semibold; row title 16 pt semibold / related 13.5; metadata 12 pt; chip 13 pt semibold; sidebar 13.5 pt | Same scale; posters use 13.5–14 pt |
| Spacing | Page horizontal 26 pt; section gap 20–26 pt; card internal 10 pt; grid spacing 22/26 pt; settings form max 840 pt; settings rail 218 pt | Same |
| Sidebar | 80 pt icons-only (40 pt buttons, 15 pt semibold SF Symbols); 204 pt expanded; selected = neutral glass + accent icon/text + 9 pt radius | Home, Search, Watchlist, libraries; avatar/Settings bottom |
| Glass helper | `.glassEffect` / `GlassEffectContainer` on macOS 26+; explicit solid/border/shadow fallback on 15–25 | Everything floating: chips, pills, controls capsule, hover labels, mini-player chrome |
| ChipButton | Capsule, 14×8 pt padding, 13 pt semibold; selected neutral glass + accent text; non-interactive glass inside scrollers | Home/library/filter chips |
| Text/state views | Loading spinner + secondary label; ErrorState (icon 34 light, title 17 bold, message 13 up to 460 pt, accent Try Again); EmptyState (36 light icon, 17 bold title, 13 message, optional accent action) | All feature screens |
| Card overlay | Duration badge: 11 pt bold white, 6×3 padding, 5 pt radius, black 78%; progress bar 4 pt, track white 28%, accent fill; hover scale 1.012 + 46 pt play circle | Posters/landscape cards (progress, duration, 4K/DV badge) |
| Soft scroll edges | 28 pt mask gradient fading at over-scrolled edges via `onScrollGeometryChange` | Chips, sidebar, grids, settings |
| Scroll position memory | Per-route scroll offset; no tabs, so keyed by route + active scope | Home/Library/Search/History return positions |
| Player chrome | Scrub rail stacked 4 pt above glass 17 pt-radius controls capsule; icons ~12.5–17 pt; white overlay controls independent of accent; `ViewThatFits` collapses volume/less-used controls | Player page, mini player, full-screen |
| Player motion | Measured frame/corner interpolation with spring solver; inline corners 14 pt; theater bottom radius 17 pt; Reduce Motion collapses programmatic transitions to instant state changes while gesture tracking stays direct | Inline ↔ mini ↔ theater ↔ full-screen |

> **Addendum (2026-12-28):** Home shelf rows are now full-bleed to the window edges with persistent 28 pt soft edge fades on a static mask (not `onScrollGeometryChange`): the trailing fade is always visible, and the leading fade sits over the 28 pt content gutter so it appears only when the row is scrolled right. This supersedes the "Soft scroll edges" row above for Home shelves.
>
> **Addendum 2 (2026-12-28):** The shelf leading fade is removed. The left sidebar is now a near-black within-window Liquid Glass panel (`NSVisualEffectView` `.hudWindow`, fixed `.active` state, linear pedestal removal so black backgrounds stay black) floating over the content layer; Home's horizontal category rows scroll underneath it. Sidebar visual values are identical whether the window is focused or unfocused. Non-Home routes keep a leading sidebar-width inset; the floating sidebar width is published as `AppState.sidebarWidth`.
>
> **Addendum 3 (2026-12-28):** Supersedes Addendum 2's frosted backdrop material. The floating sidebar now uses a clear Liquid Glass sheen over the content layer: a SwiftUI sibling above `ContentArea` blends `plusLighter` white 10% in light mode (crisp additive transmission, white backgrounds stay pure white so the rail is invisible over blank space) or `overlay` white 45% in dark mode (lifts content behind the rail while pure black stays black), with a transparent input shield blocking click-through in the blank rail. Sidebar visual values remain identical focused or unfocused; Addendum 2's geometry and inset contract still applies.
>
> **Addendum 4 (2026-12-28):** Supersedes Addendum 3's additive sheen. The sidebar backdrop is again an actual within-window Liquid Glass material (`NSGlassEffectView`, fixed subdued rendering so focused/unfocused values match) with a color matrix mapping blank rail pixels to pure window background (light gray floor -> pure white, dark floor -> black) while real blurred/refracted content stays visible behind the rail. A transparent input shield still blocks click-through in blank rail areas.
>
> **Addendum 5 (2026-12-28):** Supersedes the `NSGlassEffectView` backdrop in Addendum 4: its edge refraction left a visible gray vignette along the window edge, so blank rail whites never matched the page exactly. The backdrop is now `NSVisualEffectView` (`.hudWindow`, `.withinWindow`, fixed `.active` state) with a per-channel `CIColorMatrix` removing the material's gray floor — blank rail pixels measure exactly `(255,255,255)` in light mode and black in dark mode across the full width, while blurred Home rows remain visible behind the rail and focused/unfocused pixels match exactly.
>
> **Addendum 6 (2026-12-28):** Supersedes the trailing soft fade in Addendum 1: all edge fades are removed from Home shelves. Horizontal rows stay full-window but clip cleanly at the window edges with no mask; the sidebar blur remains the only edge treatment.
>
> **Addendum 7 (2026-12-29):** Watchlist tab added below Home. Live-verified account-scoped Plex Discover API (`discover.provider.plex.tv` list/add/remove; admin and managed-profile tokens); Discover `ratingKey` derived from the item `guid` path segment and matched to active-server movie/show items via a GUID index; unmatched items show "Not on this server" and remain removable. Per-profile cache lives in SQLite schema v3 (`watchlist_cache`), offline cached rows are read-only. Detail action row and PosterCard context menus toggle Add/Remove Watchlist; Watchlist header has Plex-style sort options (Added At, Title, Release Date, Audience Rating, Critic Rating, Available At, with direction toggle) and a persisted grid-size slider. Wire-shape fixture and notes live in `docs/watchlist/fixtures/`.
>
> **Addendum 8 (2026-12-29):** Player bottom chrome restyled from SwiftTube's inspected `PlayerSurface.swift` reference (`PlayerChrome` / `PlayerControlsBar` / `PlayerIconButton` / `PlayerScrubBar`): full-width scrub rail above a 17pt-radius Liquid Glass control capsule, 32×32 icon buttons with 15pt semibold glyphs (17pt play/pause), 30pt menu labels, 8pt/4pt capsule padding, 4pt spacing, and 14pt horizontal/bottom + 26pt top outer insets (no 980pt max width). Scrub rail adopts SwiftTube's 12pt glass rail, 4/6pt track, 8pt tinted glass played capsule with gradient stroke, 11/14pt thumb, 1.5pt chapter ticks, segment capsules for Amberclad markers, and 12pt tooltip; Amberclad's existing button set is unchanged (no SwiftTube-only controls ported).
>
> **Addendum 9 (2026-12-29):** Clicking anywhere in the video viewport toggles play/pause (inline 16:9 frame and full-screen stage; chrome/cards consume their own clicks). Window traffic lights hide while the player route is on screen and reveal when the pointer enters the top-left title-bar band (`TopAreaHoverMonitor` remains active on the player route), restoring on non-player routes. Icon-button hover now brightens the glyph instead of drawing a rounded gray hover tile (user-reported gray glow beside play).
>
> **Addendum 10 (2026-12-29):** Player scrubber polish: engine-resident range underlines moved inside the 12pt glass scrub rail (nothing renders below the bar); immediate custom tooltip pills added above every bottom-chrome control (clearing the scrub rail) and below the top-bar Back button; hovering/dragging the scrubber now shows a 192×108 video still card with timestamp/chapter strip sourced from AetherEngine `scrubThumbnail` with an owned `FrameExtractor` nearest-keyframe fallback for positions outside the resident window.
>
> **Addendum 11 (2026-12-29):** Chrome hover polish: Play/Pause, Back 10s and Forward 10s have no tooltips; the remaining control/menu button tooltips stay. All chrome buttons/menu glyphs and the top-bar Back chevron highlight in the app accent color on hover (active toggles also use accent), with no gray hover tile.
>
> **Addendum 12 (2026-12-29):** Scrub previews honor AetherEngine's `supportsCacheBackedStills` contract (DV P5 shows time-only), convert item→source time via `presentationAxisMap` for the keyframe-extractor fallback, and release preview decoders on scrub end; stale stills are hidden while a new bucket loads or across item changes. Top-bar Back tooltip is leading-aligned below the button; text-only scrub tooltip sits clear of the rail with single 10pt horizontal padding.
>
> **Addendum 13 (2026-12-29):** Removed the extra engine-resident seekable-range underline from the scrubber entirely; the buffered fill inside the rail is the single buffer line and nothing renders below the scrub bar. Text-only scrub tooltip uses the constant 260pt pill cap and is positioned around its clamped frame width so it follows the pointer (no bar-width frame).
>
> **Addendum 14 (2026-12-29):** Scrub preview card follows the pointer continuously: the last decoded still for the current item remains in the 192×136 card while the next 0.5s bucket decodes (and across hover-exit so re-entry starts with a card), instead of collapsing to the text pill between buckets; stills never carry across an item/session change. Supersedes Addendum 12's clause that stale stills are hidden while a new bucket loads for the same item.
>
> **Addendum 15 (2026-12-29):** Scrub preview loading is now a coalescing loop (`ScrubPreviewLoader`): one fetch stays in flight while the newest 0.5s target is recorded, and the newest target starts immediately when the fetch returns (55ms debounce removed, no cancel-per-move). Previews keep updating during continuous mouse movement at decode speed instead of only after movement stops.
>
> **Addendum 16 (2026-12-29):** Dynamic Theater aspect-ratio lock icon is white when On and accent orange when Off, with a short tooltip reading only "Aspect Ratio Lock: On" or "Aspect Ratio Lock: Off".
>
> **Addendum 17 (2026-12-29):** Player chrome hides the Full-screen Stage button while windowed; it appears only in native window full screen or while the stage itself is active (as the exit control).
>
> **Addendum 18 (2026-12-29):** Removed the mini-player button from the player chrome in windowed and full-screen modes; mini-player behaviour and the `I` shortcut are unchanged.
>
> **Addendum 19 (2026-12-29):** Playback Info moved from its standalone chrome icon into the More menu (first item: Playback Info, then Copy Diagnostics, then Stop & Back); ⌘I shortcut unchanged.
>
> **Addendum 20 (2026-12-29):** Skip Intro / Skip Credits / Next Episode pill and the skip-undo banner are clamped above the bottom chrome's scrub rail so the player controls never cover them; bottom clearance uses shared `PlayerChromeMetrics` (rail top + 12pt), while tall letterboxed windows still anchor inside the hero rect.
>
> **Addendum 21 (2026-12-29):** On the Finished card, Next Episode now uses the same glass capsule style as Play Again and Back (no solid accent rounded rectangle).
>
> **Addendum 22 (2026-12-29):** Finished-card buttons with a resolved next episode are ordered Back, Play Again, Next Episode (Next Episode and Back swapped); all three share the same glass capsule style.
>
> **Addendum 23 (2026-12-29):** Player chrome's hit shape now ends at the scrub-rail top (the 26pt top pad is outside `.contentShape`/`.onTapGesture`), so the clamped skip pill/undo banner remain clickable through their full height while chrome is visible.
>
> **Addendum 24 (2026-12-29):** App icon replaced with the user-supplied 2026-12-29 mark (inverted amber hexagon stack + white chevron on dark squircle), cropped full-bleed and regenerated into all ten macOS sizes; README icon cache-busted to `?v=6`.

---

## Appendix B. Proposed Local Schema (SQLite, WAL)

Secrets never appear in this database. Tokens live in Keychain; rows reference logical scopes.

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;

CREATE TABLE home_users (
    user_uuid       TEXT PRIMARY KEY,
    plex_id         INTEGER,
    title           TEXT NOT NULL,
    thumb           TEXT,
    has_password    INTEGER NOT NULL DEFAULT 0,
    restricted      INTEGER NOT NULL DEFAULT 0,
    admin           INTEGER NOT NULL DEFAULT 0,
    guest           INTEGER NOT NULL DEFAULT 0,
    updated_at      INTEGER NOT NULL
);

CREATE TABLE servers (
    machine_id      TEXT PRIMARY KEY,
    name            TEXT NOT NULL,
    owned           INTEGER NOT NULL DEFAULT 0,
    home            INTEGER NOT NULL DEFAULT 0,
    source_title    TEXT,
    last_user_uuid  TEXT,
    last_uri        TEXT,
    last_kind       TEXT,              -- local_https | local_http | remote | relay
    updated_at      INTEGER NOT NULL
);

CREATE TABLE server_connections (
    machine_id      TEXT NOT NULL,
    uri             TEXT NOT NULL,
    local           INTEGER NOT NULL DEFAULT 0,
    relay           INTEGER NOT NULL DEFAULT 0,
    ipv6            INTEGER NOT NULL DEFAULT 0,
    protocol        TEXT NOT NULL,
    last_ok_at      INTEGER,
    last_latency_ms INTEGER,
    last_failure_at INTEGER,
    PRIMARY KEY (machine_id, uri)
);

CREATE TABLE libraries (
    server_id       TEXT NOT NULL,
    section_key     TEXT NOT NULL,
    title           TEXT NOT NULL,
    type            TEXT NOT NULL,     -- movie | show | artist | photo
    agent           TEXT,
    language        TEXT,
    hidden          INTEGER NOT NULL DEFAULT 0,
    sort_order      INTEGER NOT NULL DEFAULT 0,
    updated_at      INTEGER NOT NULL,
    PRIMARY KEY (server_id, section_key)
);

CREATE TABLE watch_state (
    server_id             TEXT NOT NULL,
    user_uuid             TEXT NOT NULL,
    rating_key            TEXT NOT NULL,
    metadata_key          TEXT,            -- server metadata path used by timeline "key"
    media_type            TEXT NOT NULL,  -- movie | episode | season | show
    grandparent_key       TEXT,
    parent_key            TEXT,
    position_ms           INTEGER NOT NULL DEFAULT 0,
    duration_ms           INTEGER NOT NULL DEFAULT 0,
    watched               INTEGER NOT NULL DEFAULT 0,
    play_count            INTEGER NOT NULL DEFAULT 0,
    last_viewed_at        INTEGER,
    server_updated_at     INTEGER,
    server_watched        INTEGER,         -- last confirmed server values for scrobble dedupe
    server_play_count     INTEGER,
    local_updated_at      INTEGER NOT NULL,
    source                TEXT NOT NULL,   -- server | localPlayback | explicitAction
    pending               INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (server_id, user_uuid, rating_key)
);
CREATE INDEX idx_watch_recent
    ON watch_state(server_id, user_uuid, last_viewed_at DESC);

CREATE TABLE sync_outbox (
    seq                   INTEGER PRIMARY KEY AUTOINCREMENT,
    id                    TEXT NOT NULL UNIQUE,
    server_id             TEXT NOT NULL,
    user_uuid             TEXT NOT NULL,
    rating_key            TEXT NOT NULL,
    metadata_key          TEXT,
    kind                  TEXT NOT NULL,   -- timeline | scrobble | unscrobble
    state                 TEXT,            -- playing | paused | stopped | buffering (timeline)
    position_ms           INTEGER,
    duration_ms           INTEGER,
    session_key           TEXT,
    queue_item_id         TEXT,
    event_epoch           INTEGER,         -- "updated": when the playback state/event occurred
    offline               INTEGER NOT NULL DEFAULT 0, -- 1 when flushing queued offline reports
    may_complete          INTEGER NOT NULL DEFAULT 0, -- timeline playing past watched rule may bump viewCount
    base_server_updated_at INTEGER,
    base_watched          INTEGER,
    base_play_count       INTEGER,
    explicit              INTEGER NOT NULL DEFAULT 0,
    status                TEXT NOT NULL DEFAULT 'pending', -- pending | sent_unconfirmed | failed
    created_at            INTEGER NOT NULL,
    updated_at            INTEGER NOT NULL,
    attempts              INTEGER NOT NULL DEFAULT 0,
    next_attempt_at       INTEGER,
    sent_at               INTEGER,
    settle_after          INTEGER,          -- earliest time to refetch server state after 2xx
    confirmed_at          INTEGER,
    last_error            TEXT
);
CREATE INDEX idx_outbox_scope
    ON sync_outbox(server_id, user_uuid, seq);

CREATE TABLE cache (
    server_id   TEXT NOT NULL,
    user_uuid   TEXT NOT NULL,
    cache_key   TEXT NOT NULL,
    payload     BLOB NOT NULL,
    etag        TEXT,
    fetched_at  INTEGER NOT NULL,
    expires_at  INTEGER,
    last_accessed_at INTEGER NOT NULL,
    byte_size   INTEGER NOT NULL,
    PRIMARY KEY (server_id, user_uuid, cache_key)
);
CREATE INDEX idx_cache_lru ON cache(last_accessed_at);

CREATE TABLE local_history (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id    TEXT,
    server_id     TEXT NOT NULL,
    user_uuid     TEXT NOT NULL,
    rating_key    TEXT NOT NULL,
    media_type    TEXT NOT NULL,
    title         TEXT,
    series_title  TEXT,
    episode_code  TEXT,
    artwork_key   TEXT,
    position_ms   INTEGER,
    duration_ms   INTEGER,
    event         TEXT NOT NULL,       -- started | stopped | completed | markedWatched | markedUnwatched
    occurred_at   INTEGER NOT NULL,
    deleted_at    INTEGER              -- soft-delete tombstone for Remove/Clear local history
);
CREATE INDEX idx_history_scope
    ON local_history(server_id, user_uuid, occurred_at DESC);

-- search_history is local-only (never synced to Plex); scoped per profile for household privacy
CREATE TABLE search_history (
    server_id   TEXT NOT NULL,
    user_uuid   TEXT NOT NULL,
    query       TEXT NOT NULL,
    searched_at INTEGER NOT NULL,
    PRIMARY KEY (server_id, user_uuid, query)
);

CREATE TABLE downloads (
    id              TEXT PRIMARY KEY,
    server_id       TEXT NOT NULL,
    user_uuid       TEXT NOT NULL,
    rating_key      TEXT NOT NULL,
    media_index     INTEGER NOT NULL DEFAULT 0,
    part_index      INTEGER NOT NULL DEFAULT 0,
    title           TEXT NOT NULL,
    episode_code    TEXT,
    quality_label   TEXT,
    file_path       TEXT,
    bookmark        BLOB,               -- security-scoped bookmark for the download folder
    bytes_total     INTEGER,
    bytes_received  INTEGER NOT NULL DEFAULT 0,
    state           TEXT NOT NULL,      -- queued | downloading | paused | completed | failed | cancelled
    error           TEXT,
    metadata_json   BLOB,               -- snapshot needed for offline UI
    manifest_json   BLOB,               -- tracks/subtitles/versions for offline playback
    created_at      INTEGER NOT NULL,
    updated_at      INTEGER NOT NULL,
    completed_at    INTEGER,
    last_played_at  INTEGER
);
CREATE INDEX idx_downloads_scope
    ON downloads(server_id, user_uuid);
```

**Invariants enforced in code and tests**

- Every `watch_state`, `sync_outbox`, `cache`, `local_history`, and `downloads` query includes both `server_id` and `user_uuid`; no unscoped read/write API exists.
- Outbox and watch-state mutations for one key happen in a single transaction.
- At most one outbox row per key is sent at a time; unsent `timeline` rows coalesce to the latest state, while `sent_unconfirmed` rows are never overwritten—new intents queue behind them. Conflicting unsent explicit intents collapse to the latest only when no server-visible effect is in flight.
- `watch_state.pending = 1` iff there is at least one unconfirmed outbox row (`pending` or `sent_unconfirmed`) for the key.
- `sync_outbox.seq` gives a monotonic, clock-jump-proof order within a scope; `created_at` is informational.
- `server_*` columns hold the last confirmed server values for ambiguous-send reconciliation and are updated only from server responses.

---

## Appendix C. Watch-Sync State Machine (Detailed)

### C.1 Logical playback session

```
Idle
  └─ start(item, queueItem) ─▶ Preparing (queue + decision + engine load)
        ├─ failure ─▶ Failed ── retry/switch quality/version ─▶ Preparing
        └─ ready ─▶ Playing
Playing ⇄ Paused
Playing ⇄ Buffering        (engine waiting; no forward progress reported)
Playing/Paused ─ seek ─▶ same state, immediate timeline
Playing ─ reaches watched rule ─▶ mark threshold timeline may_complete (confirmed via refetch;
                                   explicit scrobble only if server did not auto-complete)
Playing ─ ended ─▶ Ended (timeline stopped; completion if not already satisfied; advance queue)
Any active state ─ stop/quit/close window/user switch ─▶ Stopped
```

- **Mini player does not stop playback.** Only an explicit stop, closing the window, switching user/server, or ending playback terminates the session.
- **Clock source:** position always comes from the active engine's playhead at the moment of the event, never from wall-clock extrapolation across pauses/buffering/seek.
- **Session ID:** one UUID per logical playback session; quality/version switches that preserve the item and position keep the session ID and scrobble state. Starting a new item creates a new session.
- **Quality/version switch:** engine reload preserves session ID, play intent, playhead, and scrobble state; emit an immediate timeline at the new playhead once the new stream is ready. Never emit transient zero positions.
- **Persisted playhead:** local `watch_state` is updated in memory (~1 s throttle) and SQLite (~5 s throttle), and synchronously on pause/seek/stop/quit. On next launch, resume position is clamped to `[0, duration − 1 s]`; server value wins when no pending local mutation exists, except that a local short-stop resume shorter than Plex's server storage floor (~1–2 min) may remain local-only and is labeled as such.
- **Heartbeat:** start a `playing` timeline immediately at playback start, send on every state change/seek, and every 10 s while playing on LAN/WAN (20 s when cellular/expensive is ever applicable), per the official cadence. Never send timeline reports for transient zero positions during engine/pipeline reloads.

### C.2 Outbox lifecycle

```
record(op):
  - coalesce with existing unsent rows for same key (see rules)
  - persist watch_state mirror + outbox row in one transaction (pending = 1)

sender loop (serial per scope):
  - pick next due row (status pending or sent_unconfirmed with settle_after <= now, lowest seq)
  - if kind is explicit or may_complete and this is a retry after an ambiguous outcome → reconcile first
  - pending row → send (timeline = POST /:/timeline; scrobble/unscrobble = PUT /:/scrobble|/unscrobble)
      timeline 2xx, may_complete = 0 → remove row; if no rows remain, pending = 0
      timeline 2xx, may_complete = 1 → status = sent_unconfirmed; settle_after = now + settle;
                                        refetch confirms whether the server bumped viewCount
      scrobble/unscrobble 2xx → status = sent_unconfirmed,
                                 settle_after = now + settleWindow (calibrated in Phase 0)
                                 (do NOT delete on HTTP 2xx; server metadata may lag)
      network/5xx/429 → attempts += 1; next_attempt_at = now + backoff(attempts) + jitter
      401/403/498 → pause sender, refresh/exchange token or mark needsAuth; keep rows
      404/410 → drop row, surface "Item no longer exists on this server"
      other 4xx → status = failed, surface in Sync Status with Retry/Discard
  - sent_unconfirmed row, settle_after reached → refetch item state (skipRefresh=1):
      satisfies intended effect (watched bumped / watched cleared / stopped offset stored)
          → confirmed_at = now; delete row; update mirror + hubs
      still matches base (change not applied) →
          if kind was timeline may_complete or explicit → status = pending; retry (bounded)
      differs in another way (remote device changed state) → conflict policy (§C.3); never blindly resend
```

For `may_complete` timeline reports, the "intended effect" is the server's own watched-rule application (viewCount bumped / viewOffset cleared). Only when the server did **not** apply it after settle does the client enqueue an explicit `scrobble` (per calibrated Phase 0 rule), and only if the server's rule calls for it—preventing double viewCount. All flushed offline reports include `offline=1` and the original `updated` epoch.

**Coalescing rules**

| Existing row | Incoming row | Result |
| --- | --- | --- |
| `timeline` (same key/session) | newer `timeline` | Replace payload with latest; keep original `seq` |
| `timeline` | `scrobble` / `unscrobble` | Keep both; explicit intent is ordered after the latest timeline |
| `scrobble` (unsent) | `unscrobble` | Replace with `unscrobble` (or remove both if original state was unwatched and no server side effect occurred) |
| `unscrobble` (unsent) | `scrobble` | Replace with `scrobble` |
| `scrobble` (already sent or ambiguous) | `unscrobble` | Keep both: send the unscrobble; never drop a reversal of a server-visible effect |
| `scrobble`/`unscrobble` (`sent_unconfirmed`) | same or opposite explicit intent | Preserve the in-flight row; queue the newer intent behind it so ordering is deterministic; the settle/confirm result decides whether the later intent is a no-op or must be sent |
| any explicit row | newer explicit row of same kind | Replace/dedupe; update base snapshot |
| passive timeline from an old session | new session start for the same key | Drop old unsent timeline; start fresh |
| `timeline` with `may_complete = 0` | newer timeline past the watched rule for the same key | Replace payload; set `may_complete = 1` |
| `timeline` with `may_complete = 1` (pending or sent_unconfirmed) | any later timeline/stop for the same key | Preserve ordering: the may_complete report is settled/confirmed first; later rows queue behind it and do not trigger another completion while the session's completion effect is already satisfied |
| explicit `scrobble` pending/sent_unconfirmed | threshold-crossing timeline for same session | Do not enqueue automatic completion again; explicit intent wins and the timeline remains a progress report |

Passive progress while offline never accumulates: only the latest state for the active session remains.

### C.3 Reconciliation rules

Run on reconnect, app activation, after any ambiguous send, when a `sent_unconfirmed` row reaches `settle_after`, after receiving a remote notification for a key, and on a slow background tick for keys with pending work.

1. Fetch current server metadata for each pending/`sent_unconfirmed`/failed key (or affected hub item with `viewOffset`, `viewCount`, `lastViewedAt`). A `sent_unconfirmed` row is checked before any resend; the settle window (measured in Phase 0; likely at least 1–2 s, longer if PMS metadata commits lazily) prevents treating a still-lagging response as a failure or a duplicate trigger.
2. **Completion-affecting rows pending or sent-unconfirmed (`scrobble`, `unscrobble`, or `timeline` with `may_complete = 1`):** if server state already reflects the intended effect (watched/play-count delta for scrobble; `viewCount` bump + `viewOffset` cleared for a threshold timeline; cleared `viewCount` for unscrobble), confirm and delete. If the row is `pending` and the server has not changed since `base_*`, send it. If the row is `sent_unconfirmed` and the server still matches base after the settle window, move it back to `pending` and retry with a bounded attempt counter (for a `may_complete` timeline, a confirmed no-op completion after retries may enqueue a single explicit `scrobble` only if Phase 0's calibrated rule says the server requires it; never if `viewCount` already bumped). If the server changed to a different state after the base (another device acted later), apply the conflict policy:
   - An explicit local intent created after the observed remote change wins.
   - Otherwise keep the server state and move the local row to a visible conflict (Retry/Discard) rather than silently overwriting.
3. **Passive timeline pending, no active local session for the key:** if server state changed since `base_server_updated_at` (or a remote notification was observed after the row was created), drop the stale passive row and accept server state. Otherwise send the latest timeline.
4. **Passive timeline pending, active local session:** the local engine owns the playhead; keep sending its latest timeline. Remote changes for the same key do not overwrite the active playhead; they are considered after the local session ends.
5. **No pending work:** accept server state as truth (position, watched, play count, last viewed) and update the mirror. Never overwrite the engine's active playhead.
6. Refresh Home hubs when reconciliation changed watched state, play count, or last-viewed ordering.

### C.4 Completion ("watched") rule and scrobble semantics

- **Server-defined rule, not a hard-coded 90%.** Plex exposes `LibraryVideoPlayedThreshold` (default 90%) and `LibraryVideoPlayedAtBehaviour` (default 3 = earliest of threshold percent and first credits marker; 0 = threshold only, 1 = final credits marker, 2 = first credits marker) through `/:/settings` or `/:/prefs`, along with `OnDeckWindow` (default 16 weeks). `WatchPolicy` reads/caches these per scope (falling back to the documented defaults if the viewer lacks permission) and combines them with the sorted `Marker[]` for the item. **Test server measured 2026-12-24: threshold=95, behaviour=3, OnDeckWindow=16**, and the behaviour-3 rule auto-completes from an established-session `playing` report past 95% without any credits marker involvement on this build. Remaining calibration on the test server: alternate threshold/marker modes, short clips, seeks across the threshold, end-of-file.
- **Two completion paths must never both fire.** Community measurements on PMS 1.43.x show a `playing` timeline report past the watched rule can itself bump `viewCount` and clear `viewOffset`; `PUT /:/scrobble` also marks watched (and restamps `lastViewedAt`, moving On Deck) without creating history. **Live-verified 2026-12-24 (PMS 1.43.6):** in an established session, a past-threshold `playing` report returns ack `playbackState="complete"` with `viewCount` +1 and `viewOffset` cleared — but a session's **first report past the threshold is acked `ignore` and changes nothing** (reproduced twice), so a client that only ever sends one completion-shaped report can silently fail to complete. The ack XML's `playbackState`/`viewCount`/`viewOffset` fields are therefore a first-class reconciliation signal, and the settle-delay refetch below remains mandatory. The client marks a threshold-crossing `playing` timeline report as `may_complete = 1` and holds it in `sent_unconfirmed` until a settle-delay refetch shows whether the server applied the change. If `viewCount` bumped, the session is complete and **no scrobble is sent**. Only if the server did not apply it after settle (e.g. the `ignore` case — retry with an established-session report first, then at most one explicit `scrobble`) does the outbox enqueue an explicit completion. This prevents double play counts.
- **Manual actions:** Mark Watched from menus/buttons always enqueues an explicit `scrobble` (or bulk leaf scrobbles) when the item is not already confirmed watched; Mark Unwatched enqueues `unscrobble` and cancels any unsent automatic completion for that key. **Live-verified 2026-12-24:** scrobble also clears `viewOffset` (a watched item carries no position) and unscrobble also clears `lastViewedAt` — diverging from the community "keeps history/lastViewed" note, so `lastViewedAt` must not be assumed to survive unscrobble. After acknowledgment, refetch and confirm; if the server change is silently ignored, return to `pending` with a bounded retry. Mark Watched on an already-watched item is reconciled as a no-op unless Phase 0 measures an intended restamp; Mark Unwatched is similarly deduped. Sent-unconfirmed/ambiguous cases reconcile before retrying so a prior success is not duplicated.
- **Stopped-report quirks:** a `stopped` timeline near either end of the item is silently dropped by PMS: under roughly 1–2 minutes at the start (community: 60 s dropped, 120 s kept; **live-confirmed 2026-12-24: `stopped`@60 s dropped, prior position kept**), and at 97% (~1.3 min before the end) `stopped` did not store a position on 1.43.6 — observed in both a completed-item and an unwatched-item context — while `stopped` at a mid position (50%) **was** stored (ack `playbackState="progress"`, position kept). The end boundary is unmeasured; `playing` reports were the reliable position-write path at every sub-threshold position tested. The local mirror keeps the short resume position for this Mac, but the UI must not promise cross-device Continue Watching for very short or very late stops. Reports always include `updated` (event epoch) and, when flushed from the offline queue, `offline = 1`.
- **Latency:** on the LAN test server, timeline/scrobble/unscrobble effects were visible in metadata reads within ~0.05 s (commit is effectively synchronous with the HTTP response on LAN). The settle window and confirmation refetch remain mandatory for ambiguity (timeouts, lost responses, remote lag) — HTTP 2xx alone is never treated as committed state.
- **Session semantics:** one logical session completes at most once while playing past the rule (or at end-of-file when the calibrated rule requires it). Seeking backward after crossing does not retract completion; marking unwatched is the explicit reversal. Rewatching an already-watched item follows the measured Plex play-count semantics (S16); an ambiguous send is confirmed by observed state, never blindly retried.
- **Shows/seasons:** bulk actions expand to leaf episodes and enqueue per-leaf intents; local watched counts update optimistically from leaf counts and reconcile from parent metadata (`viewedLeafCount`, `leafCount`). Partial failures remain visible and retryable.

### C.5 Remote change detection

- **Server push (invalidation hints only):** primary transport SSE `GET /:/eventsource/notifications?filters=playing,timeline` (measured filter param; official spec description says `filters`, example says `filter`; ping ~10 s; no replay; Guest tokens receive only `playing`; owner tokens receive `timeline` entries `{identifier, sectionID, itemID, type, state, metadataState, updatedAt}`). WebSocket twin `GET /:/websockets/notifications` (verify exact path; official clients send `X-Plex-Provides: pubsub-player`) is the fallback/alternative. Use the active profile's per-server token; connect for each active scope; reconnect with exponential backoff; ignore echoes from this client's own session.
- **No replay and silent events:** reconnect triggers a full relevant re-read; **scrobble/unscrobble emit no push event**, so periodic and post-write refetch are mandatory. Do not send unfiltered notification streams (activity noise is huge); only `playing,timeline` (plus future event types proven useful).
- **On notification:** debounce bursts (500–1,000 ms); re-read affected item(s) (`skipRefresh=1`); refresh Home hubs when watched state or recently played changed; never overwrite an active local session's playhead.
- **Polling backstop:** when push is unavailable or unhealthy, re-read the relevant hub/item state every **10 s** while the app is active and Home/History/Player is visible (8–10 s), pausing when occluded. Polling-only mode changes the remote-change SLA to ≤15 s; with SSE/WS connected, target ≤10 s (and writes confirmed within ~5 s of server commit). Always refresh immediately on app activation, network reconnect, and entering Home/History.
- **Manual Refresh (⌘R):** bypass cache TTLs for the current route and reconcile pending watch-state keys.

### C.6 Offline, termination, and edge cases

- **Offline playback of downloads:** the same session state machine runs locally; outbox rows persist under the scope. On reconnect, reconcile ambiguous sends before replaying, then flush with `offline=1&updated=<event epoch>` (official sync-client params) and `continuing` where applicable. When connectivity returns, the server item may have changed version/duration, but timeline still carries local position/duration for the same rating key.
- **Quit/sleep:** termination hooks synchronously record the latest playhead and best-effort enqueue/send `stopped` plus completion logic. If termination is immediate, the outbox survives; next launch reconciles. On sleep, pause or record the paused position; never report phantom progress.
- **Crash:** last persisted mirror and outbox survive; next launch shows pending sync, reconciles, and resumes from the latest confirmed position.
- **User/server switch:** stop playback, attempt a short bounded flush for the old scope, leave unflushed rows tagged to the old scope, tear down SSE/WS and scoped tasks, then switch profile token → re-fetch resources → activate the new scope. Pending counts are never shown for the wrong scope.
- **Token expiry/revocation:** 498/401 triggers JWT refresh or Home-user resource token re-exchange and one retry; repeated failure parks the scope, pauses sync, and surfaces re-auth; unsent rows remain. After re-authentication for the same account/user, flushing resumes automatically.
- **Server unreachable / relay-only:** queue writes locally with "Waiting for server"; surface actionable errors; never drop rows on timeouts — mark ambiguous and reconcile. Relay adds latency, so batch/coalesce reports while preserving event order.
- **Clock skew:** order work with the outbox `seq` and a monotonic clock, not wall-clock timestamps; a system clock jump must not reorder rows.

---

## Appendix D. Plex Endpoint & Protocol Quick Reference

**Status (researched 2026-12-24):** the official **Plex Media Server OpenAPI v1.2.5** (`https://developer.plex.tv/pms/`) is the primary contract [O]; community live measurements on PMS 1.43.x (plx-native) and open-source clients fill gaps [C]. Items marked Phase 0/U still require fixtures on the actual test server and target accounts. The spec is known to be wrong in places (noted inline). Nothing here is an official Plex third-party support guarantee. Never include tokens in logs, diagnostics, or cached URLs.

### D.1 Account, JWT auth, resources, and Home users

Current contract: **Plex Media Server OpenAPI v1.2.5** (`https://developer.plex.tv/pms/`, fetched 2026-12-24) [O]; JWT auth via Plex Pro Week '25 API announcement [O]; community-measured details on PMS 1.43.x [C]. Confirm with Phase 0 fixtures; Plex changes account APIs.

| Step | Request (verified) | Notes / Phase 0 checks |
| --- | --- | --- |
| Create PIN (current) | `POST https://clients.plex.tv/api/v2/pins` — headers `X-Plex-Client-Identifier`, `X-Plex-Product`, `X-Plex-Version`; JSON body `{"jwk":{"kty":"OKP","crv":"Ed25519","x":"<base64url public key>","kid":"<key id>","alg":"EdDSA"},"strong":true}` | Strong pins last longer; response `{id, code, …}` [O]. Store private key + `kid` in Keychain |
| Authorize in browser | `https://app.plex.tv/auth#?clientID={clientIdentifier}&code={pinCode}&context%5Bdevice%5D%5Bproduct%5D=Amberclad` (4-character alphanumeric PIN UX: `https://plex.tv/link/?pin=<code>`) | Default browser; no in-app web view. URL-encode parameters |
| Poll / exchange PIN | `GET https://clients.plex.tv/api/v2/pins/{pinID}?deviceJWT={signedJWT}` | `deviceJWT` EdDSA header `{kid, alg:"EdDSA"}`; payload `{aud:"plex.tv", iss:<clientIdentifier>, iat, exp}`; response `authToken` = 7-day JWT, null until claimed. Poll ~1/s with backoff; handle **498** expired and **422** signature/thumbprint [O] |
| Refresh JWT | `GET https://clients.plex.tv/api/v2/auth/nonce` (`X-Plex-Client-Identifier`) → `{"nonce":…}`; then `POST https://clients.plex.tv/api/v2/auth/token` body `{"jwt":"<device JWT>"}` with payload `{nonce, scope:"username,email,friendly_name,restricted,anonymous,joinedAt", aud:"plex.tv", iss:<clientIdentifier>, iat, exp}` | Nonce valid ~5 min, rate-limited (**429**); response `{auth_token}` new 7-day JWT [O]. Refresh proactively and on 498 |
| Legacy PIN (fallback) | `POST https://plex.tv/api/v2/pins?strong=true` → poll `GET https://plex.tv/api/v2/pins/{pinID}` with `code` | Legacy flow still supported [O]; validate via `GET https://plex.tv/api/v2/user` (200 valid, 401 invalid; other = error, not invalid). Feature-flag only if JWT fails on target accounts |
| Account profile | `GET https://plex.tv/api/v2/user` (account token/JWT) | Account UUID/id, username, title, email, thumb |
| Resources | `GET https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1` with the active profile's account token | Filter `provides` for `server`; fields `clientIdentifier` (= machineIdentifier), `name`, `accessToken` (per-server token), `owned`, `ownerId`/`sourceTitle`, `presence`, `relay`, `httpsRequired`, `dnsRebindingProtection`, `natLoopbackSupported`, `publicAddressMatches`, `connections[] {address, port, protocol, uri, local, relay, IPv6}` [O+C] |
| Home users | `GET https://plex.tv/api/home/users` (account/admin token; XML response) | List users with IDs/names/thumbs; PIN/restricted flags per docs [C] |
| Switch Home user | `POST https://plex.tv/api/home/users/{userId}/switch` with optional `pin` | Returns that user's account token. **Then re-fetch `/api/v2/resources` with the switched account token** to get per-server `accessToken`; using the switched account token directly on `/:/timeline` returns 401 (forum, 2026-03-08). PIN rules observed: admin→home-user needs no PIN; non-admin switching requires the target user's PIN [C]. API volatility: March 2026 managed-user token outage/revert, python-plexapi #1598; re-verify on target version |
| Sign-out | `DELETE https://plex.tv/api/v2/users/signout` | Invalidates account token (python-plexapi/rust-plex-api expect 204) [C]; always wipe local Keychain/SQLite state; document Plex device removal |

**Plex-provided features for gating:** `GET https://plex.tv/api/v2/features` with the viewer's token lists strings such as `pass`, `intro-markers`, `credits-markers` [C]; server `/` or `/media/providers` returns `ownerFeatures` and `myPlexSubscription` [O]. Use these to gate skip-intro/credits UI, downloads, etc.

### D.2 Identity headers and session identifiers

| Header | Value / use |
| --- | --- |
| `X-Plex-Product` | `Amberclad` (truthful; never impersonate Plex clients) |
| `X-Plex-Version` | App marketing/build version |
| `X-Plex-Client-Identifier` | Persistent UUID; required on every PMS request; must match PIN/JWT `iss` and session tracking |
| `X-Plex-Platform` / `X-Plex-Platform-Version` | `macOS` / OS version |
| `X-Plex-Device` / `X-Plex-Device-Name` / `X-Plex-Model` / `X-Plex-Device-Vendor` / `X-Plex-Marketplace` | `Mac`, host name, hardware model, `Apple`, marketplace [O header list] |
| `X-Plex-Language` | App/account language |
| `X-Plex-Token` | Per-server `accessToken` on PMS requests/SSE/AetherEngine; account JWT on plex.tv calls. All `X-Plex-*` headers can also be sent as query params if an AVPlayer/URLSession edge requires it—never log either form |
| `X-Plex-Session-Identifier` | Unique per playback session (timeline/decision/start correlation) |
| `X-Plex-Client-Profile-Name` | `generic` for clean-slate custom profiles |
| `X-Plex-Client-Profile-Extra` | URL-encoded directives joined by `+`; profile **pending Phase 0 capture/validation** (never copy an official client's private profile string) |
| `X-Plex-Provides` / `X-Plex-Device-Screen-Resolution` / `X-Plex-Features` | Official clients send variants (e.g., `pubsub-player`, `external-media,indirect-media`); semantics unverified—Phase 0 decides |
| `Accept: application/json` | Requested for REST; PMS defaults to XML. Search/HTML error pages must be classified explicitly |

### D.3 Server catalog, browsing, and metadata

| Domain | Request (verified) | Notes |
| --- | --- | --- |
| Identity/features | `GET /` or `GET /media/providers` | `machineIdentifier`, `friendlyName`, `ownerFeatures` (e.g., `pass`, `sync`), `myPlexSubscription`, transcode capabilities [O]. Verify machine ID before trusting candidate |
| Library sections | `GET /library/sections` | `Directory[] {key, type: movie|show|artist|photo, title, uuid}`; select by `type`, never hard-coded keys [O] |
| Section contents | `GET /library/sections/{id}/all` | Paging headers `X-Plex-Container-Start` **and** `-Size` (both required; Size alone ignored); `Start=0&Size=0` = count probe. `includeMeta=1` returns declared `Sort[]/Filter[]`; sort `key:asc|desc`; filters `unwatched=1`, `unwatchedLeaves=1`; unknown filters silently ignored—fail closed [C] |
| Collections/playlists | `GET /library/sections/{id}/collections`, `GET /playlists/all` (candidates) | Note ratingKey-space collections vs collection filter tag IDs; verify playlist item/edit endpoints in Phase 0 |
| Hubs | `GET /hubs/promoted?count=12`, `GET /hubs/sections/{id}?count=12`, `GET /hubs/continueWatching/items` (paged, `lastViewedAt` desc) | Items embed full `Media[].Part[]`; empty hubs dropped; `movie.inprogress.N`/`tv.inprogress.N`; genre/actor hubIdentifiers rotate—never key UI state on them [C] |
| Item detail | `GET /library/metadata/{ratingKey}?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1` | Full `Media`/`Part`/`Stream`/`Marker`/roles/genres; background re-reads use `skipRefresh=1` (measured 138–948 ms) [C] |
| Children / leaves | `GET /library/metadata/{ratingKey}/children`, `/allLeaves` | Seasons/episodes; show leaves for bulk watched actions; leaf counts on seasons |
| Related/extras | `GET /library/metadata/{ratingKey}/related` (and extras via includeExtras) | Candidate details; verify paging |
| Search | `GET /hubs/search?query=&limit=&sectionId=&includeCollections=1`; alternative `GET /library/search?searchTypes=movies,tv,people,music` | **`/hubs/search`: people/collections in `Directory[]`, everything else in `Metadata[]`**; `sectionId` re-ranks, never filters; `limit` per hub (default 3, `0`→500); blank query 400, 1-char empty; errors may be HTML; people repeat per section—dedupe `tagKey`, sum `count` [C] |
| Related metadata | `GET /library/all?type=1&guid=plex://movie/<hex>,…` | Primary-guid join for bulk refresh, ~40/request; optional [C] |
| Artwork | `GET /photo/:/transcode?width=&height=&minSize=1&url={urlencoded}&format=png` | Sizes: poster/grid/backdrop; raw thumbs are full-size (~1.3 MB)—use server resizing for grids [C] |
| Markers | `Marker[]` on item detail with `includeMarkers=1` | `{type: intro|credits|commercial, startTimeOffset, endTimeOffset (ms), final}`; unsorted; `id` not identity; uneven coverage [C] |
| Streams / DOVI | `Media[].Part[].Stream[]` | streamType 1=video, 2=audio, 3=subtitle; codec/language/displayTitle/channels; full-detail-only community fields `DOVIPresent`, `DOVIProfile (5/7/8)`, `DOVILevel`, `DOVIVersion`, `DOVIBLPresent`, `DOVIELPresent`, `DOVIRPUPresent`, `DOVIBLCompatID` (0/1=HDR10, 2=SDR, 4=HLG, 6 on P7) [C] |
| Provider features | `GET /media/providers` | Official direction: consume provider features (`timeline`, `scrobbleKey`, `unscrobbleKey`, etc.) rather than hard-wiring paths; use known endpoints as fallback [O] |

### D.4 Playback: queue, decision, stream start/stop

| Step | Request (candidate) | Notes / Phase 0 checks |
| --- | --- | --- |
| Create play queue | `POST /playQueues?type=video&uri=server://{machineId}/com.plexapp.plugins.library/library/metadata/{ratingKey}[&key={episodeRatingKey}][&shuffle=0][&repeat=0][&continuous=1][&onDeck=1]` | `X-Plex-Client-Identifier` required even with empty body. Response: `playQueueID`, `playQueueSelectedItemID/Offset`, `playQueueTotalCount`, `playQueueVersion`, `playQueueLastAddedItemID` (Up Next start), items with `playQueueItemID` (true identity). Continuous episode queue embeds full `Media`/`Part` keys [O] |
| Fetch queue | `GET /playQueues/{playQueueID}` | Centered window; `playQueueVersion` is a cheap refresh check; queue available only to owning account [O/C] |
| Decision | `GET /video/:/transcode/universal/decision` with `path` = raw item key `/library/metadata/{rk}` (**unencoded slashes; `%2F` or part keys → 400**), `mediaIndex`, `partIndex` (with `hasMDE=1`: `-1` → 400, use `0`/omit; without: `-1` = server chooses), `protocol=http\|hls`, `offset`, `directPlay`, `directStream`, `directStreamAudio`, `location=lan\|wan`, resolution/bitrate caps, `mediaBufferSize`, `subtitles`, `subtitleSize`, `audioBoost`, `audioChannelCount`, etc.; headers `X-Plex-Client-Identifier`, `X-Plex-Client-Profile-Name: generic`, encoded `X-Plex-Client-Profile-Extra`, `X-Plex-Session-Identifier`. **Phase 0b live (PMS 1.43.6):** Mac-like (`Mac`/`macOS`/`mac`) or `Linux` `X-Plex-Platform` → 400 on every decision request (Windows/iOS/Android/tvOS → 200); `replace=true` in directives → 400 in legacy mode. Verdict fields: legacy = `directPlayDecisionCode`/`transcodeDecisionCode`/`generalDecisionCode` (profile-sensitive; `3000` no direct-play profile, `1001` conversion OK observed on all four probe titles); MDE (`hasMDE=1`) = `mdeDecisionCode` + `Part decision=` (profile-insensitive on 1.43.6). Codes: 1xxx ok; 2xxx general; 3xxx direct-play; 4xxx transcode errors. `2000/2003` = “DoVi (Profile 5) color space is not supported”; `4005` = no conversion profile. **No DV profile/decision parameter**; use DOVI stream fields + AetherEngine original-part playback. `/decision` ignores `subtitleStreamID` [O/C + Phase 0b live] |
| Stream selection | `PUT /library/parts/{partId}?allParts=1&audioStreamID=&subtitleStreamID=` | Per-user stream selection before decision/start; verify side effects (e.g., `subtitleStreamID=0`) on test server [C] |
| Direct Play original | `Media[].Part[].key` (e.g., `/library/parts/{id}/{stamp}/file.mkv`) + `X-Plex-Token` | Supports byte ranges (206 verified) → AetherEngine seeks; feed URL + token/client headers via `LoadOptions.httpHeaders` |
| Plex HLS start | `GET /video/:/transcode/universal/start.m3u8` (or `start.mp4`/`start.mkv`) + same decision params + `session=<uuid>` | Manifest for Direct Stream/Transcode; no explicit session registration call—headers are the identity; include `X-Plex-Session-Identifier` [C] |
| Transcode stop | `GET /video/:/transcode/universal/stop?session={session}` (candidate) | Stop on switch/exit/failure; verify response/timeouts; timeline `state=stopped&continuing=0` frees server sessions/tuners [C] |
| Subtitles (Plex path) | Select stream via `PUT /library/parts/{partId}`; soft WebVTT requires a subtitle target (`add-transcode-target(type=subtitleProfile&context=all&protocol=hls&container=webvtt&subtitleCodec=webvtt)`); sidecar fetch `GET /library/streams/{streamId}.{ext}`; search `GET /library/metadata/{rk}/subtitles?language=xx` (2-letter codes; 3-letter can 500), `PUT .../subtitles?key={candidate}` async | PGS never soft-subtitles in Plex HLS (burns in or unavailable). AetherEngine path handles PGS/ASS directly from the original; Plex selection only for the Plex HLS fallback source [C] |
| Sessions display | `GET /status/sessions` (+ `/history`) | Optional QA/diagnostics; verify visibility [C] |

### D.5 Watch state and notifications

| Step | Request (candidate) | Notes / Phase 0 checks |
| --- | --- | --- |
| Timeline report | `POST /:/timeline` with `key`, `ratingKey`, `state` (`stopped\|buffering\|playing\|paused`), `time` (ms), `duration` (ms), `playQueueItemID`, `continuing` (0/1 with stopped), `updated` (epoch of state change), `offline` (0/1 for queued flush); headers `X-Plex-Client-Identifier`, `X-Plex-Session-Identifier` [O] | Official cadence: state changes + every 10 s LAN/WAN, 20 s cellular. **Live-verified 2026-12-24 (PMS 1.43.6, ep `1142`):** response is an ack XML (`playbackState="progress\|complete\|ignore"`, `viewCount`, `viewOffset`, `-1` = cleared); a session's **first report past the threshold is `ignore`d** (reproduced ×2 — establish sessions at a realistic position); established-session progress report → `viewOffset` := `time`, `lastViewedAt` stamped, sub-second commit on LAN; established-session report past threshold → `complete` (`viewCount` +1, `viewOffset` cleared, restamped); `stopped`@60 s dropped; `stopped`@97% not stored (completed and unwatched contexts) but `stopped`@50% stored — position-window drop near both ends, end boundary unmeasured; `playing` = reliable sub-threshold position path. See §6.2/Appendix C and LAB.md |
| Watched prefs | `GET /:/settings` or `/:/prefs` | `LibraryVideoPlayedThreshold` (default 90), `LibraryVideoPlayedAtBehaviour` (default 3 = earliest threshold/first credits marker; 0 threshold, 1 final credits, 2 first credits), `OnDeckWindow` (default 16 weeks); fallback defaults if not accessible [O/C]. **Test server measured 2026-12-24: threshold=95, behaviour=3, OnDeckWindow=16** [live] |
| Mark played | `PUT /:/scrobble?identifier=com.plexapp.plugins.library&key={ratingKey}` (GET also answered on 1.43.x) | Sets watched, **restamps `lastViewedAt`**, creates no view history; emits no push event [O/C]. **Live-verified 2026-12-24:** also **clears `viewOffset`**; HTTP 200 empty body; visible in metadata reads within ~0.05 s on LAN [live]. Never send if a threshold `playing` report already bumped `viewCount`. Bulk show/season = leaf episodes |
| Mark unplayed | `PUT /:/unscrobble?identifier=com.plexapp.plugins.library&key={ratingKey}` (GET also answered) | Clears `viewCount`; emits no push event [O/C]. **Live-verified 2026-12-24:** also clears `lastViewedAt` (diverges from the "keeps history" community note — do not rely on it surviving unscrobble); HTTP 200 empty body, ~0.05 s visibility on LAN [live]. Parent/leaf (show/season) behavior still to verify |
| Metadata refetch | `GET /library/metadata/{ratingKey}?skipRefresh=1` after watched/unwatched/timeline | Confirm `viewOffset`, `viewCount`, `lastViewedAt`, `viewedLeafCount`; `skipRefresh=1` is much faster for background re-reads [C] |
| Server push (SSE) | `GET /:/eventsource/notifications?filters=playing,timeline` with per-server token | Measured param `filters` (spec description matches; spec example says `filter`); ping ~10 s; no replay; Guest token gets `playing` only; owner gets `timeline` `TimelineEntry {identifier, sectionID, itemID, type, state, metadataState, updatedAt}`; scrobble/unscrobble emit nothing; reconnect → full re-read; unfiltered streams are noisy [C] |
| Server push (WebSocket) | `/:/websockets/notifications` (spec text says `/:/websocket/...`; verify); `X-Plex-Provides: pubsub-player` per official clients | Fallback/alternative transport; Phase 0 captures path, framing (XML/JSON), auth, reconnect; never sole source of truth [U] |
| Polling backstop | Re-read hubs/affected items (`skipRefresh=1`) | 8–10 s while active/visible; pause when occluded; immediate on activation/reconnect/manual refresh; target SLA ≤10 s push / ≤15 s polling-only |
| Progress-only fallback (candidate) | `GET /:/progress?key={rk}&identifier=com.plexapp.plugins.library&time={ms}&state=stopped` | Community alternative not in current spec; `time=0` ignored—Phase 0 only if needed [U] |

### D.6 Feasibility-gated surfaces

| Surface | Candidate approach | Risk / gate |
| --- | --- | --- |
| Watchlist | Plex account metadata-provider API (separate `metadata.provider.plex.tv` host, token-scoped) or server playlists fallback | Not covered by the PMS OpenAPI; Phase 0 must verify current endpoints/auth; not required for 1.0 if unverified |
| Downloads | **Primary (chosen):** authenticated Range-resumable GET of `Media[].Part[].key` with per-server token → original bytes, preserving DV/HDR/Atmos and embedded subtitles; live probe returned 206 + Content-Range + ETag on the test server. **Optional variant:** official Download-Queue API from OpenAPI v1.2.5: `POST /downloadQueue` → queue, `POST /downloadQueue/{id}/add?keys=/library/metadata/{rk}` (repeatable), `GET /downloadQueue/{id}/items[/{itemId}]` (statuses deciding/waiting/processing/available/error/expired; DecisionResult; TranscodeSession progress/size/speed/complete), `GET /downloadQueue/{id}/items/{itemId}/media` (file bytes; 503 + `Retry-After` while transcoding), `DELETE /downloadQueue/{id}/items/{itemId}`, `POST /downloadQueue/{id}/items/{itemId}/restart`; outputs a transcoded, bitrate-capped file, so not the primary quality path | Plex Pass feature (`sync`/`allowSync`/`download_certificates` enabled on test server); no `/sync/*` paths in current spec; re-resolve part keys by ratingKey before resuming (analysis stamp); sidecar subtitles via sidecar stream endpoint (embedded subtitles live in the original and are handled by AetherEngine); Plex exposes no checksum in part metadata (store local SHA-256) |
| History import | Server `/status/sessions/history` or recently-viewed endpoints if accessible; otherwise merge `lastViewedAt` from library/hub data with local event log | Verify exact endpoint/entitlement in Phase 0; never claim complete server history if unavailable; keep local event log |
| Intro/credits markers | `Marker[]` in item detail; detection requires Plex Pass on the server admin; **skipping** requires Plex Pass on the viewer or a Plex Home whose admin has Pass | Gate skip UI on markers + viewer feature flags (`intro-markers`, `credits-markers`); never fake markers |
| Plex Pass / Remote Watch Pass | Free: browsing, playback with software transcode, timeline/watch sync, scrobble, play queues, collections, Plex Home managed users, live-TV viewing, remote access to own server. Plex Pass: skip intro/credits, downloads/sync, hardware transcoding, DVR, trailers/extras, webhooks, bandwidth limits, etc.; Remote Watch Pass covers remote streaming only | Verify live against `GET https://plex.tv/api/v2/features`, `/media/providers` `ownerFeatures`/`myPlexSubscription`; explain restrictions from server responses; no bypass |

### D.7 Plex findings incorporated into design

- **Dolby Vision:** Plex Media Server cannot transcode or tone-map DV; never route DV P5 (or any DV stream) through Plex video transcode. P7 must be handled client-side (P8.1 conversion) or played as its HDR10 base layer with a label; Plex cannot convert P7→P8.1.
- **Original part + AetherEngine:** the preferred DV/MKV path is the Plex original part URL consumed by AetherEngine (native loopback remux or software route); Plex Direct Stream/Transcode remains the fallback for non-DV content and explicit degraded modes.
- **Auth/session:** Ed25519-signed JWT account auth with PIN exchange/refresh, Home-user switch via the legacy account endpoint, per-server `accessToken` exchange, persistent client identifier, truthful identity headers, and per-session identifiers are prerequisites for playback, sync, and dashboard behavior. JWT auth is the recommended current flow; legacy PIN/token stays a fallback.
- **Sync:** completion is governed by Plex's watched rule (threshold/credits prefs) and may auto-complete from a threshold `playing` timeline report; explicit `scrobble`/`unscrobble` cover manual/edge cases. Serially ordered timeline writes, settle/confirmation refetch, SSE/WS hints plus polling backstop, and per-server tokens are required for full fidelity. Exact thresholds, settle latency, field names, and SSE/WS payloads are Phase 0 fixtures, not assumptions.

---

## Appendix E. Playback Test Media and Hardware Matrix

### E.1 Fixture library (self-produced or clearly licensed demo content only)

| ID | Container | Video | Audio | Subtitles | Purpose |
| --- | --- | --- | --- | --- | --- |
| T01 | MP4 | H.264 1080p SDR 8-bit | AAC stereo | none | Baseline Direct Play; first-frame timing |
| T02 | MKV | H.264 1080p SDR 8-bit | AC-3 5.1 | SRT + ASS | AetherEngine loopback remux / Plex HLS fallback; text subtitle overlay; ASS styling/fallback |
| T03 | MP4 | HEVC Main10 4K HDR10 (PQ/BT.2020, static metadata) | E-AC-3 5.1 | none | Native HDR10 Direct Play; EDR; SDR-display tone mapping |
| T04 | MP4 | HEVC Main10 4K HLG | AAC stereo | none | Native HLG Direct Play; tone mapping |
| T05 | MP4 | HEVC Dolby Vision Profile 5 | E-AC-3 5.1 | none | Native DV P5 Direct Play; no green/purple; SDR/external-display behavior |
| T06 | MP4 | HEVC Dolby Vision Profile 8.1 | E-AC-3 5.1 | none | Native DV P8.1 Direct Play; verify OS/display requirement |
| T07 | MP4 | HEVC Dolby Vision Profile 8.4 (HLG; TN3145 constraints) | AAC stereo | none | Native DV P8.4 Direct Play; Apple HLS/color signaling |
| T08 | MKV | HEVC Main10 4K HDR10 | TrueHD 7.1 (Atmos if licensed sample) | PGS | AetherEngine native loopback: HDR preserved, TrueHD→PCM/converted, PGS; compare Plex fallback |
| T09 | MKV | HEVC Dolby Vision P5 and P8.1 (separate files) | E-AC-3 5.1 (JOC if available) | PGS | Critical test: engine preserves true DV/Atmos; Plex remux comparison; no Plex video transcode |
| T10 | MKV | HEVC Dolby Vision Profile 7 (MEL and FEL if available) | TrueHD 7.1 | PGS | Critical test: client P7→P8.1 conversion (MEL lossless; FEL policy); Plex fallback is HDR10 base only |
| T11 | MKV | H.264 1080p SDR | DTS-HD MA 5.1 | SRT forced | AetherEngine: audio decode/conversion with video copy; forced subtitle behavior |
| T12 | MP4 | HEVC Main10 4K HDR10 (high bitrate) | TrueHD/Atmos | none | Quality cap/relay/forced Plex transcode; pre-play SDR warning; tone mapping |
| T13 | Multi-version set | 4K DV MP4 + 1080p SDR MP4 + 1080p H.264 MKV | mixed | mixed | Version picker, auto version selection on HDR vs SDR displays, quality/version switch preserving session |
| T14 | Show set | 3+ episodes, 2 seasons, intro/credits markers, long and short episodes | mixed | mixed | Auto-next, queue, markers, leaf counts, scrobble thresholds |
| T15 | MP4/MKV | AV1 Main 4K HDR10 (if hardware decode supported); VP9 test | AAC/E-AC-3 | none | Optional codec coverage; hardware direct or Plex transcode; VP9/AV1-DV not mislabeled |

**Fixture preparation:** ffmpeg (installed: 9.1 with libx265, libsvtav1, libvpx-vp9, VideoToolbox) can generate HDR10/HLG/AV1/SDR/audio/subtitle fixtures. Dolby Vision requires a licensed/legal sample or DV bitstream + RPU tooling (e.g., `dovi_tool`, installed only for test preparation if needed); do not fabricate or claim DV compliance without verifying `dvcC`/`dvvC`, profile, codec tag (`dvh1`/`dvhe`), and color metadata. Record each fixture's `ffprobe`/MediaInfo output in the test corpus.

### E.2 Hardware and display matrix

| Environment | Use |
| --- | --- |
| **MacBook Pro (Apple silicon) + built-in Liquid Retina XDR (target dev machine)** | Primary HDR10/HLG/Dolby Vision checks; EDR headroom; mini/theater/full-screen; PiP; performance/memory |
| **SDR external display (or XDR in SDR mode / Reference mode comparisons)** | HDR→SDR automatic tone mapping; display-change notifications; version auto-selection preference |
| **HDR10 TV via HDMI (if available)** | Verify external-display behavior: current Apple support says Dolby Vision is converted to HDR10 on HDR10-compatible external displays; record actual result; optional if unavailable |
| **Low Power Mode / battery settings** | Verify when macOS disables HDR/DV playback and how Playback Info badges respond |
| **System screen recording / QuickTime capture** | Observe PiP/recording tone-map behavior; not a substitute for visual HDR checks |
| **Plex Web + second Amberclad/QA client (alternate bundle ID/container + client ID, or second Mac/VM)** | Watch sync, remote updates, scrobbles, active sessions, JWT auth refresh |
| **Plex test accounts (Plex Pass confirmed for `Owner`; other Home profiles: User A, User B, Guest; non-LAN path)** | Entitlement gating (skip markers, downloads, hardware transcode), Home isolation, downloads (P0), watchlist feasibility, relay/remote behavior |

### E.3 Assertions per playback run

1. Playback Info reports the expected source and route (engine native loopback / remote bypass / software / Plex HLS), decision kind, source and output container/codec/bit depth, dynamic range label, audio source and output, subtitle mode, and connection kind.
2. `AVPlayer.eligibleForHDRPlayback` is true on the XDR display; EDR headroom diagnostics show > 1 when HDR is active; the engine's native path presents HDR/DV correctly (no app-owned `AVPlayerLayer` configuration, no `AVVideoComposition`, no parallel decoder); `$videoFormat`/`$videoRoute`/`$audioDelivery` match the expected path.
3. On DV-capable displays, Dolby Vision content is presented as Dolby Vision (display switches; RPU applied), not merely “not green”; on external HDR10 displays it is labeled HDR10-converted; on SDR displays tone mapping is correct and no DV badge is claimed.
4. Dolby Vision P5 never shows green/purple; P7 conversion uses P8.1 signaling and labels MEL/FEL policy; Plex fallback of P7 is never labeled Dolby Vision; Plex transcode of DV is blocked or explicitly opt-in with tested results.
5. Remuxed streams keep video stream-copied; E-AC-3 JOC is copied/labeled accurately; TrueHD/DTS decode/convert labels are accurate; PGS/ASS render without burn-in where supported; fallback burn-in warns about SDR/transcode.
6. Resume, ±10 s, scrub, quality/version switch, auto-next, mini player, theater, full-screen, PiP, display changes, and Low Power changes do not crash, blank the surface, drop HDR unexpectedly, or corrupt watch state. Quality/version switches emit no spurious zero-position timeline reports.
7. No overlay/material/dimming is composited over the video while HDR is active; chrome floats in its own bars/capsules. Mini player and theater preserve continuous HDR playback; PiP/recording behavior is documented.
8. Engine loads cancel/clean up within budget, survive seeking/restart stress, and never leak loopback servers/processes. Playback Info/diagnostics contain no tokens or secrets; exported logs redact query strings.
9. For each DV fixture, record separate pass/fail evidence for **file URL (`dvh1` MP4), local HLS from the engine loopback, and Plex Direct Stream/HLS**; only modes that demonstrably produce real DV may be enabled in the planner. If none of the no-remux modes produce DV, any no-engine fallback build would have no DV and the user must be told before choosing it.

### E.4 Phase 0 HDR/DV decision tree

```
For each fixture T03–T10/T12:
  ├─ Load the Plex original part URL into AetherEngine (7.86.0) with httpHeaders:
  │    ├─ native route (loopback remux or remote bypass) plays with desired
  │    │    DV/HDR/audio/subtitles → PASS for this fixture (record delivery mode)
  │    ├─ software route plays (VC1/TrueHD-class sources) → PASS with route recorded;
  │    │    HDR on the software route is only claimed if $videoFormat proves it
  │    └─ engine fails/unavailable →
  │         evaluate a Plex HLS fallback source (non-DV only):
  │           ├─ Direct Stream/remux works → PASS with reduced coverage + labels
  │           ├─ DV: record what Plex preserves; NEVER transcode P5; P7 base HDR10 only;
  │           │      label fallback; surface gap to user scope decision
  │           └─ Plex cannot deliver usable output → document limitation/refuse
  └─ Audio/subtitle variants are verified along the same source path.
```

**Exit gate:** Phase 0 produces a filled capability matrix naming every fixture, the chosen pipeline and fallback, actual HDR/DV display behavior, audio/subtitle results, and either PASS or an explicit scope decision. The AetherEngine runtime/sandbox/dependency-risk memo is a go/no-go input (license and default traits already verified). No HDR/DV claim may move into implementation without that evidence.
