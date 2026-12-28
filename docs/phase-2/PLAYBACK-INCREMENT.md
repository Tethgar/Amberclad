# Phase 2 — Playback Increment (2026-12-25)

Phase 2 replaces the six "Playback host arrives in the next increment" toasts with real
playback hosted by one long-lived `AetherEngine`, one persistent `AetherPlayerView`, and one
`PictureInPictureSession`, backed by pure `PlaybackKit` planning/badge logic and a `SyncKit`
watch-state tracker. The app plays Plex original parts (including MKV/HDR/Dolby Vision ingest and
the software decode route), shows truthful engine-derived badges and Playback Info, syncs
watch state via `/:/timeline` + scrobble fallback, and owns PiP and macOS Now Playing through the
engine.

**Docs in this phase:** [`GATE.md`](GATE.md) (Step 0 gate evidence), [`SMOKE.md`](SMOKE.md)
(human-run live matrix), this file, `fixtures/` (recorded decision XML + sample timeline/prefs),
`scripts/smoke-watch-state.py` (ep 1142 capture/restore helper).

---

## 1. What landed, by step

### Step 0 — Gate: AetherEngine in the sandboxed, hardened app
- `project.yml` adds SPM package **AetherEngine 7.86.0** (`FFmpegBuild 4.2.2`, `LibDovi 2.2.0`,
  `LibTrueHD 3.2.1`, `SMBClient 0.3.1`) and product `AetherEngine`.
- `Amberclad/Playback/PlaybackHost.swift` is the single `@MainActor` owner of the engine, the
  persistent `AetherPlayerView` (bound once) and `PictureInPictureSession`; opt-ins
  (`nativeAudioSessionActivationEnabled`, `ownsVideoNowPlayingSession/Commands`,
  `ownsSoftwareNowPlaying`) are set before the first `load`; Combine publishers are bridged to a
  `Sendable` `AsyncStream<PlaybackEvent>`.
- `Amberclad/Playback/PlaybackGate.swift` (`#if DEBUG` only) provides the env-triggered gate
  (`AMBERCLAD_PLAYBACK_GATE=1`) that loaded Ray Gunn `20082` inside the signed, sandboxed app.
- Result: **PASS** on build, launch, first frame (≈1 s), 11.71 s playback, clean teardown,
  auto-embedded team-signed frameworks, no sandbox denials, no library-validation faults.
  **Deviation:** the engine's loopback HLS listener binds `0.0.0.0:<ephemeral>` instead of
  `127.0.0.1` — see §3 and §6. Evidence: `GATE.md`, `gate-evidence/step0-gate-stdout.log`.

### Step 1 — PlexKit: models and token-safe transport
- `PlexModels.swift`: `PlexMarker` (tolerant of `startTimeOffset` and legacy `startTime`,
  `final` flag), `PlexChapter`, `marker`/`chapter` on `PlexMetadata` (via
  `includeMarkers=1&includeChapters=1`); DOVI/colour/display fields on `PlexStream` with computed
  `isDolbyVision` / `dolbyVisionProfile` (`DOVIProfile` 5/7/8/10; P8 split by `DOVIBLCompatID`
  1 → 8.1, 4 → 8.4).
- `PlexServerClient`: **`X-Plex-Token` removed from every query string** (header-only through
  `PlexIdentity.headers(token:)`); added `rawURL(path:query:)`, `fullItem(ratingKey:)` (fresh
  analysis stamps, no `skipRefresh`) and `playbackRequest(forPartKey:) -> PlexPlaybackSource`
  (part URL without query token; headers + `Accept: */*`).
- `PlexPlaybackRequests.swift`: `PlexPlaybackSource` (redacted descriptions/mirror),
  `PlexDecisionParams`, `PlexDecisionMode`, `PlexDecisionResponse`,
  `PlexPlaybackRequestBuilder` (decision URL/headers, `profileExtra(hasMDE:)`, transcode
  `start.m3u8` and `stop` URLs, strict percent-encoding for `X-Plex-Client-Profile-Extra`),
  `PlexDecisionXMLParser`, and `PlexServerClient.decision(...)`, `.transcodeSource(...)`,
  `.stopTranscode(sessionID:)`.
  - The decision endpoint's platform whitelist quirk is handled with a **request-scoped**
    `X-Plex-Platform: Windows` (+ plausible version), `X-Plex-Client-Profile-Name: generic`,
    `X-Plex-Session-Identifier`; all other calls keep the honest Mac identity.
  - `replace=true` only in MDE profile-extra; legacy profile-extra is the probe-verified directive
    set; `path=/library/metadata/{rk}` stays byte-exact (unencoded slashes); `hasMDE=1` only with
    `mediaIndex`/`partIndex` (never `-1`).
  - The decision verdict is returned for 4xx (callers map it), 401/498 still throw `.tokenExpired`.
- `PlexTimeline.swift`: `TimelineReport` (Codable; `key`, `ratingKey`, `state`, `time`, `duration`,
  `continuing?`, `updated`, `offline`, optional `playQueueItemID` — **omitted this phase**),
  `TimelineAck` (`progress`/`complete`/`ignore`/`unknown`), XML+JSON ack parser (handles
  `viewOffset=-1`), `PlexServerPrefs` + tolerant JSON/XML parser (defaults 90 / 3 / 16),
  `sendTimeline(_:sessionID:clientIdentifier:)` and `serverPrefs()`.
- Fixtures: `docs/phase-2/fixtures/decision-ray-gunn-{legacy,mde}.xml` (live-captured, sanitized),
  sample timeline acks and prefs (`timeline-ack-*.xml`, `prefs-sample.{xml,json}`).

### Step 2 — PlaybackKit (pure planner / badges / decisions / markers)
- `PlaybackModels.swift`: `RedactedHeaders` (count-only descriptions, custom mirror),
  `PlaybackSource` (`.originalPart`, `.plexHLS`, `.plexDirect`, `.localFile`), `PlaybackWarning`,
  `EngineLoadPlan` (includes `preferHDR10BaseLayer`), `PlanLabels`, `PlaybackPlan`,
  `SourcePolicy`, `P7Policy`, `P7PolicyOutcome`, `PlaybackSettings`, `PlaybackLaunch`,
  `PlaybackPlanInput`.
- `MediaFacts.swift`: `ExpectedMediaFacts.project(item, mediaIndex:, partIndex:)` — container,
  codecs, bit depth, width/height, **`videoResolution` (preferred in `resolutionLabel`; 4K scope
  films like 3840×1594 report "4K")**, dynamic range, DV profile + enhancement layer, audio
  codec/channels/profile/layout, E-AC-3 JOC / TrueHD / lossless detection.
- `PlaybackDecisionContract.swift`: legacy (`1xxx` ok, `2000`/`2003` DV colour-space blocked,
  `3xxx`/`4xxx` errors) and MDE (`mdeDecisionCode` + `<Part decision>`) mapping →
  `DecisionOutcome` (`directPlay`, `directStream`, `transcode`, `blocked(.dolbyVisionCannotTranscode)`,
  `error(text)`).
- `PlaybackPlanner.swift`: `.originalOnly` (shipped default; original part URL, resume offset or
  From Beginning, never calls decision), `.directOnly`, `.allowPlexConversion` (non-DV only:
  builds Plex HLS direct-stream/transcode plan with a fresh session UUID, ranked original
  fallback; DV + any transcode verdict → `blocked(.dolbyVisionCannotTranscode)` keeping the
  original and never adding an HLS fallback). Ranked fallbacks: alternate connection base URL,
  alternate part/version, non-DV HLS (only in the experimental mode). P7 policies:
  `.convertToP81` default label `"Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)"`
  (Plex does not publish MEL vs FEL; unknown P7 is treated conservatively as FEL-dropped — MEL
  gives `"…(MEL lossless)"`); `.hdr10Base` sets `preferHDR10BaseLayer` (host maps it to
  `LoadOptions.dolbyVisionHandling = .baseLayerOnlyForProfile7`) with label
  `"HDR10 base layer — Dolby Vision enhancement layer not used"`.
  `PlaybackPlanner.localFile(url:settings:startPosition:)` is the downloads/offline seam: empty
  headers, user language preferences, `.localFile` source, already tested.
- `PlaybackBadges.swift`: `PlaybackBadges.compute(plan:engineFormat:route:audioDelivery:isPiP:)`.
  Truth rules:
  - engine `.dolbyVision` on a DV plan → `Dolby Vision (Profile 5 / 8.1 / 8.4 / …)` or
    `Dolby Vision P8.1 (from P7 …)`; on a non-DV plan → engine truth `Dolby Vision`.
  - engine `.hdr10` on a DV plan → `HDR10 fallback — Dolby Vision not presented` (unintentional),
    **except** when the plan's P7 policy is explicitly `.hdr10Base` → intentional
    `"Dolby Vision P7 → HDR10 base layer (enhancement layer not used)"`.
  - engine `.sdr`/`.hlg`/`.hdr10Plus` on a DV plan → `<format> fallback — Dolby Vision not presented`;
    never a positive Dolby Vision claim.
  - audio: `E-AC-3 JOC + streamCopy` → `Dolby Atmos (E-AC-3 JOC)`; `decoded + TrueHD` →
    `TrueHD → PCM`; `bridged` → `<codec> bridged`; `droppedNoPipeline` → `No audio — video only`;
    `playerManaged` → no badge; `streamCopy` → `<codec> stream copy`.
  - source: `Direct Play · Original` / `Local File` / `Plex Direct Stream · HLS` /
    `Plex Transcode · HLS`; `Playing in Picture in Picture` when PiP is active.
- `PlaybackMarkers.swift`: markers sorted by start offset (never by Plex's shared `id`), tolerant
  of `startTimeOffset`/`startTime`, chapters, `activeMarker(atMs:)`, `skipTargetMs(for:durationMs:)`.
- `PlaybackEvents.swift`: `PlaybackEvent` / `Engine*` mapped enums, `PlaybackFailure` (headline
  from engine `kind`, never message text), `PiPEvent`, and the `PlaybackEngineHost` protocol for
  testable coordinator logic.

### Step 3 — SyncKit: watch policy + tracker
- `WatchPolicy.swift`: threshold from `PlexServerPrefs` (default 90 / behaviour 3), completion
  rule `isPastThreshold(timeMs:durationMs:markers:)` (threshold percent floor + credits marker
  when behaviour selects it).
- `PlaybackSyncTracker.swift`: pure, clock-injected, event-sourced tracker emitting plain-data
  `SyncCommand`s (`.timeline(TimelineReport)`, `.scrobble`, `.refetch`; Codable for the future
  outbox). Rules implemented and tested:
  - first emitted report is always a `playing` report at the current position; never a
    `stopped`/completion-shaped first report;
  - first report past threshold acked `ignore` → `.refetch` → `.scrobble` **only if** `viewCount`
    did not increase; a bumped count completes without scrobbling;
  - threshold-crossing `playing` report (`mayComplete`): ack `complete` → `.refetch` confirm,
    never scrobble; ack `progress` past threshold → `.refetch`, scrobble only if count unchanged;
    one completion per logical session (further reports suppressed after completion);
  - immediate reports on play/pause/seek (and stop), 10 s heartbeat while playing only, nothing
    during buffering/recovery, never a report at time 0;
  - `ended`: final `playing` report at/past threshold, else `stopped`;
  - `stopped` mid-item sends `continuing=true` below threshold, `continuing=false` at/after
    threshold (live verification item in SMOKE §12);
  - every command tagged `(serverID, userID)`; scope change freezes the tracker and drops pending
    reports.

### Steps 4–6 — App: host, coordinator, sync service, UI, route, entry points
- `Amberclad/Playback/PlaybackHost.swift`: engine/view/PiP ownership, event bridge, sleep
  assertion while playing, `load(_ plan:)` mapping `LoadOptions(httpHeaders:)`,
  `preferredAudioLanguages`/`preferredSubtitleLanguages`, `audioSourceStreamIndex`,
  `dolbyVisionHandling` for `.hdr10Base`, superseded-load `CancellationError` handling,
  `reloadAtCurrentPosition`, `seek(to:exact:)`, `stop(finalTeardown:)`, `attachSurface(to:)`,
  `setNowPlayingInfo`, audio-track list, snapshot.
- `Amberclad/Playback/PlayerSurfaceHost.swift`: `NSViewRepresentable` hosting the one persistent
  `AetherPlayerView`; no app-owned `AVPlayerLayer` or `AVPictureInPictureController`.
- `Amberclad/Playback/WatchSyncService.swift` (actor): owns the tracker per session, sends
  timeline reports (one transport retry in memory while alive), applies acks back into the
  tracker, executes `.refetch` (metadata item) and `.scrobble` (`setWatched`), updates a
  `SyncStatus` snapshot, and calls back to AppState on watch-state changes. Stale generations are
  dropped. Durable outbox remains Phase 4.
- `Amberclad/Playback/PlaybackCoordinator.swift` (`@MainActor @Observable`): resolves `fullItem`,
  server prefs, optional decision (only `.allowPlexConversion` + non-DV), builds the plan,
  starts Now Playing identity (artwork fetched asynchronously), starts sync, loads the primary
  candidate and walks ranked fallbacks on load errors/engine errors, bounded stall watchdog
  (`reloadAtCurrentPosition()` once → one fresh plan → failure card), maps engine events to UI
  snapshot + badges + diagnostics, sends semantic sync events (ordered chain), seeks/skips/audio
  track/PiP, `stop(reason:)` stops the engine immediately and flushes the final `stopped` report
  in the background, `stopForScopeChange()`, `terminating()`.
- `NowPlayingMetadata.swift` (title/episode line/year, duration, video media type, pre-decoded
  artwork), `PlaybackDiagnostics.swift` (text report: item, plan, engine truth, failure, sync,
  recent events — host/path only, headers redacted, no tokens), `PlaybackCoordinator.copyDiagnostics()`.
- `AppState.swift`: `Route.player(PlaybackLaunch)`, `play(ratingKey:startFromBeginning:)`,
  `playback` coordinator, `watchStateRevision` bumped on playback finish/watch-state refetch
  (`playbackDidFinish`, `playbackDidDetectWatchStateChange`), `pop()`/`selectTopLevel` stop
  playback when leaving the player (player route is never pushed onto the forward stack),
  `selectServer`/`resetSession` call `playback.stopForScopeChange()` first, scope
  (`serverID`, `account.id`), connection locality, persisted source-policy preference,
  `playbackSettings(connectionLocal:)` (defaults `.originalOnly` + `.convertToP81`).
- `AmbercladApp.swift`: `PlaybackCommands` menu (Play/Pause ⌘P, Picture in Picture ⇧⌘P,
  Playback Info ⌘I, Stop Playback ⌘.) and `willTerminateNotification` → `playback.terminating()`.
- Entry points: `DetailView.swift` (Play/Resume, From Beginning, episode-row context menu; shows
  no Play/Mark Watched button on show pages), `Components.swift` (`PosterCard`, `ContinueCard`
  context menus), `SearchView.swift` (result context menu). `DetailView` re-loads on
  `watchStateRevision`. Settings gained a **Playback** card:
  "Original file only" (default) vs "Allow Plex HLS conversion (experimental)".
- `RootView.swift`: renders `PlayerPage(launch:)` for `.player`, hides the sidebar and the
  floating Back overlay while the player is on top, runs the DEBUG gate when the session is ready.
- Player UI (`Amberclad/Views/Player/`):
  - `PlayerPage.swift`: black 16:9-fitted persistent surface; black loading cover with startup
    stage + progress only until `firstFrameReady` (removed, not faded); top bar (Back, title,
    subtitle, badges); ended card (Play Again / Back); failure card; keyboard shortcuts
    (Space/K/P play-pause, ←/→ ±5 s, J/L ±10 s, F full-screen, Esc exit full screen / back);
    native window full-screen via `toggleFullScreen`; PiP restore handler.
  - `PlayerChrome.swift`: glass capsule with `ScrubBar`, play/pause, ±10 s, elapsed/total,
    audio-track menu, PiP button (gated on engine `$isPossible`), Playback Info, full-screen
    button, More menu (Copy Diagnostics, Stop & Back).
  - `ScrubBar.swift`: played/buffered fractions, marker ticks (amber intro, white credits),
    drag preview with seek on release.
  - `PlaybackFailureCard.swift`: headline from engine classification, redacted message, plan
    warnings, DV explanation, Try Again, Switch Version / Lower Quality (only when ranked
    fallbacks exist), Copy Diagnostics, Back.
  - `PlaybackInfoSheet.swift`: badges + monospaced diagnostics report, Copy Diagnostics.

---

## 2. Decisions applied

1. Back / ⌘[ from the player **stops playback** (`stop(reason: .userExited)` → final stopped
   timeline + `stop(finalTeardown: true)`). No mini player (Phase 3).
2. Subtitle cue overlay deferred to Phase 3; audio-track selection ships; engine-native PiP
   captions come with PiP.
3. Native window full-screen ships (F / Esc / chrome button + PiP informational restore handler).
4. Original-part playback is the default; Plex HLS plumbing (decision client, transcode start/stop
   URL builders, planner branch, settings toggle marked experimental) is tested but **off by
   default** until a live `start.m3u8` smoke passes. DV is never sent to a Plex video transcode
   in any mode. P7 default label is the P7→P8.1 (MEL lossless; FEL residual dropped) label; the
   `.hdr10Base` policy is wired in planner + host (`LoadOptions.dolbyVisionHandling =
   .baseLayerOnlyForProfile7`) and unit-tested but **unexposed in Settings** for Phase 2.
5. `X-Plex-Token` removed from every `PlexServerClient` query string; header-only transport with
   snapshot tests. Play-queue ids omitted from timeline reports this phase.
6. Watch-state sync: explicit scrobble only after an `ignore` ack + refetch confirms no
   `viewCount` bump; threshold `complete` ack → refetch, never scrobble; one completion per
   session.
7. `continuing` on `stopped` sent as `true` below threshold / `false` at/after threshold — marked
   for live verification in SMOKE §12.
8. HDR10-base badge truthfulness: explicit `.hdr10Base` + engine `.hdr10` →
   `"Dolby Vision P7 → HDR10 base layer (enhancement layer not used)"`; the
   `"HDR10 fallback — Dolby Vision not presented"` wording is reserved for unintentional HDR10
   on a DV plan.
9. Resolution labels prefer Plex `videoResolution` ("4k") over decoded height (scope 4K masters
   like 3840×1594 show 4K), with the height heuristic as fallback.

---

## 3. Deviations from the plan

| Deviation | Reason / status |
| --- | --- |
| **Engine listener is wildcard (`0.0.0.0:<ephemeral>`), not loopback-only.** | Engine behaviour (`HLSLocalServer.bindAndListen` binds `0.0.0.0` for AirPlay, with a random 128-bit path token and a 24-connection non-loopback cap). Accepted by the human for Phase 2; not patched. App entitlements unchanged. Checked in SMOKE §11; follow-up in §6. |
| **P7 MEL/FEL cannot be read from Plex.** | Plex exposes `DOVIProfile=7` but not the enhancement-layer type; `ExpectedMediaFacts` represents `profile7(enhancement: .unknown)`, and the planner applies the conservative `"…FEL residual dropped"` label. Unit tests cover explicit `.mel` (lossless label) and `.fel` facts. |
| **Decision endpoint platform claim.** | `X-Plex-Platform: Windows` (+ version 10) only on the decision request (PMS 1.43.6 rejects Mac/Linux values with HTTP 400). Everything else keeps `Mac`. Decision is only requested in the experimental `.allowPlexConversion` mode for non-DV items. |
| **`PlaybackPlanner.plan(input:)` throws `PlaybackPlanningError.noPlayablePart`** instead of returning a plan for items with no media. | Cleaner failure surfacing (failure card) for non-playable metadata; plan Step 2 wrote `plan(input:) -> PlaybackPlan` without specifying error handling. |
| **Show pages no longer show a Play button.** | Shows have no media of their own; playback entry points are movies/episodes (Detail, episode rows, Home/Library/Search menus). Matches the Phase 1 removal of show-page Mark Watched. |
| **Coordinator adds an end-of-item "Finished" card (Play Again / Back).** | Engine `.ended` is terminal; the plan listed `.ended` → relaunch via `load` but no UI; a minimal replay affordance keeps the player route usable. |
| **`.hdr10Base` switch wired although the default stays `.convertToP81`.** | The checkout exposes `LoadOptions.dolbyVisionHandling = .baseLayerOnlyForProfile7`; wired in planner (`preferHDR10BaseLayer`) and host, unit-tested labels/badges, but no Settings exposure. Revisit in Phase 3 with DV fixtures (decision 2). |
| **Playback tests live in three new files plus a share of the original targets.** | No change to existing 13 PlexKit tests (all still pass); the snapshot test for scrobble still passes with query-token removal (it asserts headers + query params identifier/key). |
| **Sync status `continuing` semantics not live-verified.** | Server interpretation of `continuing` on `stopped` is unmeasured; SMOKE §12 records actual behaviour. |

---

## 4. Deferred (by scope)

- **Subtitle cue overlay** rendering (engine emits cues; host overlay is Phase 3). Audio-track
  selection ships; subtitle tracks are only counted in diagnostics.
- **Mini player / theater / presentation state machine**, hover-revealed auto-hiding chrome.
- **Play queues / autoplay-next / Up Next rail / `playQueueItemID`** in timeline.
- **Playback Info full panel polish** (the sheet ships the complete diagnostics text + badges;
  richer per-field UI can follow).
- **Downloads/offline playback** (only the `.localFile` planner seam + unit test exist) and the
  **durable SQLite outbox** (sync retries are in-memory only; commands are Codable for the outbox).
- **Home-user switching** (scope is the signed-in account; `homeUsers` still only listed in Settings).
- **Trickplay, chapters rail, skip-intro/credits buttons** (markers are modelled, sorted, and
  rendered as scrub ticks + skip targets are computed; no skip button UI yet).
- **DV live matrix** (P5/P8.1/P8.4/P7-MEL/FEL) — no DV fixtures on the server; covered by unit
  tests with synthetic facts and recorded legacy/MDE decision XML.
- **`.hdr10Base` user setting** (wired internally, unexposed; Phase 3).
- **Plex HLS conversion enablement** (plumbing + tests only; gated behind the experimental setting
  until a live `start.m3u8` smoke proves auth headers reach segments and the engine plays them).

---

## 5. Open items / risks

1. **Engine listener binds `0.0.0.0`** (accepted for Phase 2). Mitigations in place from the
   engine: ephemeral port, 128-bit random per-session path token prefix on every endpoint,
   non-loopback connection count capped at 24, non-loopback peers only served for AirPlay-style
   fetches. **Phase 3 follow-up:** investigate an engine option or upstream change to bind
   loopback unless AirPlay is in use (or a host-controlled bind address), and add a sandboxed
   listener test to the gate. `GATE.md` keeps the deviation note; SMOKE §11 verifies token-less
   paths are rejected and the listener closes on stop.
2. **`continuing` flag on `stopped`** — live verification in SMOKE §12 (below and at/after
   threshold). Decide after measurement whether to keep `true`/`false` or omit the field.
3. **Plex HLS transcode still gated** — `.allowPlexConversion` + decision client exist and are
   unit-tested; needs a live `start.m3u8` smoke (segment auth, duration/seek, teardown `stop`)
   before the setting can be promoted. On 4xx/denied segments the planner must keep the original
   as primary (already ranked) and the UI must not claim a transcode route.
4. **P7 `.hdr10Base`** — engine switch verified in the checkout
   (`LoadOptions.dolbyVisionHandling = .baseLayerOnlyForProfile7`) but not live-verified against
   DV fixtures; unexposed. Revisit in Phase 3.
5. **First-frame timing on software route / 4K HDR**: GATE measured 1 s for Ray Gunn; live smoke
   should record Interstellar (AV1) and Clone Wars (VC1) timings.
6. **Upstream engine pin**: AetherEngine 7.86.0 with default traits (no patent-gated traits
   enabled). Any engine bump re-runs the Step 0 gate.
7. **Watch-state smoke writes to ep 1142** — pre-state observed on 2026-12-25 is `viewCount=1`,
   `viewOffset=None` (ep 1142 was scrobbled after the Phase 0 test); SMOKE §0.2/§8 records and
   restores that shape (`--view-count 1`, default) or the canonical Phase 0 unwatched shape
   (`--view-count 0`).

---

## 6. Verification summary

| Check | Result |
| --- | --- |
| `cd Packages/AmbercladCore && swift test` | **69 tests, 0 failures** — `PlexKitTests` 26 (13 original + 13 new), `PlaybackKitTests` 23, `SyncKitTests` 20 (counts include the §8 verifier-follow-up regression tests). |
| `xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug -destination 'platform=macOS,arch=arm64' build` | **BUILD SUCCEEDED**, zero warnings in app/core sources (only the tool's `appintentsmetadataprocessor` metadata notice). |
| Step 0 gate (sandboxed DEBUG app, AetherEngine in-app load of `20082`) | **PASS** except the accepted wildcard-listener deviation; see `GATE.md`. The gate was re-run after the §7 crash fix and again after the §8 verifier fixes (now a two-session run with the artwork probe): `GATE PASS … artworkProbe=true secondSession=true`. |
| Live smoke matrix | **Not run by the agent** (human-run checklist in `SMOKE.md`); no timeline/scrobble writes were issued by the gate or tests. |
| Signing / entitlements | Unchanged: Manual "Apple Development", team `<redacted-team-id>`, hardened runtime; entitlements `app-sandbox`, `network.client`, `network.server` only. No `disable-library-validation`. |

### Token-safety evidence (unit tests)
- Every `PlexServerClient` request (item, fullItem, probe, sections, timeline, prefs, decision)
  carries `X-Plex-Token` **only** in headers; query strings never contain `X-Plex-Token` or the
  token value.
- `PlexPlaybackSource`, `RedactedHeaders`, `EngineLoadPlan`, `PlaybackPlan`, `PlanLabels`, and
  diagnostics descriptions/mirrors are count-only/redacted; tests stringify each with
  `String(describing:)`, `String(reflecting:)`, and `Mirror` and assert the token never appears.
- `PlaybackDiagnostics` prints host + path only (no query), no header values.

### File map

- **Core package:** `Packages/AmbercladCore/Package.swift`; `Sources/PlexKit/{PlexModels,PlexServerClient,PlexPlaybackRequests,PlexTimeline}.swift`; `Sources/PlaybackKit/*`; `Sources/SyncKit/*`; `Tests/{PlexKitTests,PlaybackKitTests,SyncKitTests}/*`.
- **App:** `Amberclad/Playback/{PlaybackHost,PlaybackGate,PlaybackCoordinator,WatchSyncService,NowPlayingMetadata,PlaybackDiagnostics,PlayerSurfaceHost}.swift`; `Amberclad/Views/Player/{PlayerPage,PlayerChrome,ScrubBar,PlaybackFailureCard,PlaybackInfoSheet}.swift`; modified `AppState.swift`, `AmbercladApp.swift`, `Views/{RootView,DetailView,Components,SearchView,SettingsView}.swift`; `project.yml` + regenerated `Amberclad.xcodeproj`.
- **Docs:** `docs/phase-2/{GATE.md,SMOKE.md,PLAYBACK-INCREMENT.md}`, `docs/phase-2/fixtures/*`, `docs/phase-2/gate-evidence/*`, `docs/phase-2/scripts/smoke-watch-state.py`; README status line updated.

---

## 7. Post-increment crash fix — Now Playing artwork (2026-12-25)

**Symptom.** First real playback attempt crashed ~6 s in (`EXC_BREAKPOINT`,
`dispatch_assert_queue_fail` on MediaPlayer's `*\/accessQueue`). Crash stack:
`MPNowPlayingInfoCenter _onQueue_pushNowPlayingInfoAndRetry` →
`_MPToMRNowPlayingInfoDictionary` → `MPMediaItemArtwork jpegDataWithSize:` →
closure in `NowPlayingMetadata.make`.

**Root cause.** The `MPMediaItemArtwork(boundsSize:requestHandler:)` handler was
formed inside `@MainActor` `NowPlayingMetadata.make`, so it inherited MainActor
isolation. MediaPlayer invokes that handler on its own internal queue, and the
Swift runtime's executor check (`_swift_task_checkIsolatedSwift`) trapped. The
`ArtworkBox` only addressed Sendable diagnostics, not closure isolation.

**Fix.** `NowPlayingMetadata.artwork(from:)` is now a `nonisolated` helper; the
request handler captures only the Sendable `Data` and decodes `NSImage` inline
(safe off the main thread), so it carries no isolation. `ArtworkBox` removed.

**Why the Step 0 gate missed it.** The gate loaded through `PlaybackHost`
directly and never pushed Now Playing info with artwork — the coordinator's
async artwork path (`queueArtwork` → `setNowPlayingInfo` with decoded
artwork) was unexercised. The gate now includes that exact step
(`GATE nowplaying artwork pushed bytes=…`) as a regression guard.

**Verification.** Rebuilt clean; gate re-run: artwork pushed (17,564 bytes),
12 s playback survived the MediaPlayer conversion window, `GATE PASS`, clean
self-termination — no trap. No core-package changes (65/65 tests green at the
time; 69 after the §8 verifier follow-up, 71 after §9).

---

## 8. Verifier follow-up fixes (2026-12-25, second pass)

The independent verifier returned FAIL on the first Phase 2 pass with one
Critical and two Major findings (plus Minors). All are fixed; the fix batch:

- **C1 (Critical) — event pipeline died after the first stop.** `PlaybackHost`
  kept one app-lifetime `AsyncStream`; cancelling a session's consuming task
  terminated the stream, so every second playback in one launch received no
  engine events (black loading cover forever, no sync, no badges). Fix:
  `PlaybackHost.beginSession()` swaps in a fresh per-session continuation and
  finishes the previous stream; `PlaybackEngineHost` now requires
  `beginSession()` instead of an `events` property; the coordinator pumps the
  new stream per session. **Regression proof:** the DEBUG gate now runs two
  sequential sessions — session 2 loads, reaches first frame, and its
  playhead advances (4.61 s) with `state:loading → state:playing` events
  flowing after session 1's stop. Evidence:
  `gate-evidence/gate-c1fix-2session-stdout.log` (`GATE PASS … secondSession=true`).
- **M1 — `updated` on every timeline report was a 2001-relative value.**
  `WatchSyncService` fed the tracker `timeIntervalSinceReferenceDate`; Plex
  expects the Unix epoch. Fix: both call sites use `timeIntervalSince1970`;
  the tracker emits `updated: Int(now)` and documents `now` as wall-clock
  epoch. Test: `testUpdatedFieldIsInjectedWallClockEpoch`.
- **M2 — double-completion race.** A `mayComplete` report could be emitted
  while a refetch confirmation was pending; the pending report could then be
  completed server-side while the refetch/scrobble path also counted the item.
  Fix: `emitTimeline` suppresses threshold reports while `awaitingRefetch != nil`
  (below-threshold position reports still flow; the next heartbeat retries), and
  `refetchResult` never scrobbles once `completionHandled`. Tests:
  `testMayCompleteSuppressedWhileRefetchConfirmationPending` (the verifier's
  exact interleaving) plus existing idempotence tests.
- **m1 — duplicate `stopped` after `.ended`.** A user-exit stop after an
  `ended`-below-threshold report emitted a second `stopped` with a contradictory
  `continuing`. Fix: `.stopped` is terminal after `.ended`. Test:
  `testEndedBelowThresholdThenUserExitEmitsOneStoppedReport`.
- **m2 — gate artwork proof.** `NowPlayingMetadata.decodedImage(from:)` extracted
  as a `nonisolated` helper used by the artwork handler; the gate now probes it
  from `DispatchQueue.global()` (`GATE nowplaying off-main artwork decode ok`).
  Handler isolation-freedom remains guaranteed statically by its formation in a
  `nonisolated` function.
- **m3 — badge duplication/contradiction.** Planned P7/conversion labels are
  appended only in the pre-report window (`engineFormat == nil`); once the
  engine reports the presented format, the dynamic-range badge carries the
  single truth. Test: `testEngineReportedFormatKeepsSingleConversionTruth`.
- **m4 — transient false "SDR fallback" badge.** Coordinator `videoFormat` is
  now `EngineVideoFormat?` (nil until the engine reports); diagnostics print
  `not reported`. `PlaybackBadges` already handled nil.
- **m5 — PiP shortcut docs.** Chrome help and SMOKE.md now say **⇧⌘P** (bare
  `P` is play/pause, matching `AmbercladApp` menus and `PlayerPage` keys).
- **m6 — startup progress unreachable.** `PlaybackHost` subscribes to
  `engine.$startupProgress` and emits a new `PlaybackEvent.startup(progress:stage:)`;
  the coordinator publishes it (pre-first-frame only), so the PlayerPage
  progress bar and stage labels are reachable.
- **m7 — doc accuracy.** `GATE.md` pin list corrected (no LibTrueHD pin);
  SMOKE.md `vc1 1080p`; stale "gate not re-run" note replaced; gate evidence
  logs copied into `docs/phase-2/gate-evidence/`.

**Verification:** `swift test` → 69/69 (26 PlexKit + 23 PlaybackKit + 20
SyncKit); `xcodebuild` clean (zero Swift warnings); gate re-run PASS with
`artworkProbe=true secondSession=true`.

---

## 9. Re-verification follow-up (2026-12-25, third pass)

The re-verification confirmed C1/M1/M2/m1–m7 resolved but returned FAIL on
one **new Major regression introduced by the M2 fix**, plus two Minors. All
fixed:

- **M3 (Major) — failed confirmation refetch stranded the session.** The M2
  suppression rejects threshold reports while `awaitingRefetch` is set, but
  nothing cleared that slot when the refetch itself failed (network drop at
  the threshold, token expiry): every at/after-threshold report for the rest
  of the session was rejected and completion silently lost. Fix:
  `PlaybackSyncTracker.refetchFailed()` clears the slot (next heartbeat
  retries; ack/refetch guards still prevent duplicates) — with the M4
  refinement in §10, an `.afterScrobbleFailure` confirmation deliberately
  stays pending instead. `WatchSyncService.process` calls both from the
  `.refetch`/`.scrobble` catch paths. Test:
  `testRefetchFailureReallowsThresholdReportRetry`. (The scrobble-failure
  rollback originally described here was superseded by M4 in §10: a lost
  scrobble response is confirmed by refetch first, never re-confirmed by
  re-emitting a completion-shaped report.)
- **m8 (docs)** §7 test count annotated (historical 65 → 69 → 71); `GATE.md`
  artwork evidence now cites the repo path `gate-evidence/gate-artwork-stdout.log`.
- **m9 (cosmetic)** `PlaybackCoordinator` `.startup(nil, nil)` (engine cleared
  startup progress, e.g. load superseded) now resets the stage to "starting"
  instead of lingering on a stale stage from an earlier load attempt.
- **CW artwork fix (user-reported regression of the Phase 1 visual bug)**
  Ray Gunn is the only Continue Watching item with no server `art`; its 2:3
  poster thumb was fill-cropped into the 16:9 card — the zoomed-slice
  rendering ruled out in Phase 1. `RemoteImage` gained `posterSafe:` (used by
  `ContinueCard`): portrait sources render the poster fitted over a blurred,
  enlarged copy; true 16:9 sources keep cover-cropping. Verified against live
  server data (Ray Gunn thumb 225×338, no art; all other CW items 16:9 art).

**Verification:** `swift test` → 71/71 (PlexKit 26, PlaybackKit 23, SyncKit
22); `xcodebuild` clean, zero Swift warnings.

---

## 10. M4 fix + Continue Watching geometry fix (2026-12-25, fourth pass)

The third-pass verifier returned FAIL on one new Major plus two Minors; both
are fixed here, together with the user-reported Continue Watching layout bug.

- **M4 (Major) — scrobble-delivery failure could double-count.** The old
  recovery rolled the completion marks back and let the next heartbeat
  re-emit the threshold report. But a scrobble whose response was lost may
  have committed server-side: a re-emitted completion-shaped report could
  auto-complete on top of it, breaking the exactly-once cardinal invariant.
  Fix (confirm-first): `scrobbleDeliveryFailed()` rolls the marks back, sets
  `awaitingRefetch = .afterScrobbleFailure`, and returns one `.refetch`
  command; `WatchSyncService` enqueues whatever it returns. `refetchResult`
  for `.afterScrobbleFailure` treats a bumped `viewCount` as "the scrobble
  applied" (completion handled, nothing re-emitted) and an unchanged count as
  "not applied" (exactly one `.scrobble` retry, guarded by `scrobbleSent`).
  `refetchFailed()` keeps the `.afterScrobbleFailure` slot pending: clearing
  it would re-open the double-count window. Tests:
  `testScrobbleDeliveryFailureRefetchesBeforeAnythingElse` (applied-but-lost
  ack, plus failed-refetch suppression),
  `testScrobbleDeliveryFailureWhenNotAppliedRetriesScrobble`.
- **M5 (Major, same pass) — the confirmation needed a retry path.** Keeping
  the slot pending with nothing re-issuing it would strand the session when
  the confirmation refetch itself failed (correlated network blip): no
  heartbeat or end-of-session event could record the completion afterwards.
  Fix: the heartbeat cadence re-issues the `.afterScrobbleFailure`
  confirmation refetch itself (`heartbeatIfDue`), paced from
  `lastConfirmationAt` and only once the previous attempt is no longer in
  flight (`confirmationInFlight`, set when a confirmation is issued and
  cleared by `refetchFailed`; resolution by `refetchResult` clears the slot
  outright). Completion-shaped reports stay suppressed until the confirmation
  lands, so M4's exactly-once invariant holds across retries.
  `scrobbleDeliveryFailed(now:)` stamps the pace. Test:
  `testAfterScrobbleFailureConfirmationRefetchIsRetried`.
- **CW geometry (user-reported) — Continue Watching cards rendered stretched.**
  Two independent defects compounded in the CW row:
  1. The row's height proposal is unbounded (a horizontal row inside a
     vertical scroll view). `ContinueCard` pinned only width, so its ZStack
     inherited that proposal through its flexible children (the progress
     `Spacer`, the fitted poster) and measured 800×450+; `.aspectRatio(16/9,
     .fill)` is height-driven and blew up to any tall proposal. Fix: pin both
     dimensions — `.frame(width: 300, height: 300 * 9 / 16)` — and make the
     artwork ratio width-driven (`.fit`).
  2. `RemoteImage.posterSafe` reported its cover size: for a portrait source
     the blurred fill layer covers 300×450.67 inside a 300-wide 16:9 frame,
     and `.clipped()` clips drawing but not layout, so the portrait card's
     ZStack measured 450.67 tall and pushed the title/progress overlay out of
     the visible card (Ray Gunn rendered as a sharp cover slice with no
     overlay — the only CW item without server `art`). Fix: the posterSafe
     branch is pinned to the proposal with a `GeometryReader`, and each layer
     carries an explicit frame (fill: `scaledToFill` → frame → `clipped` →
     `scaleEffect(1.2)` → blur; fit: `scaledToFit` → frame).
  Verified per the standing instruction (launch the app and screenshot the
  affected area, never self-report): temporary geometry probes showed every
  Continue Watching card measuring exactly 300×168.75 after artwork load, and
  window captures show 16:9 cards with badge/title/progress in both rows — CW
  with the posterSafe composition for Ray Gunn (fitted poster over a blurred
  copy), On Deck unchanged. Evidence copied into the repo:
  `docs/phase-2/evidence/cw-row-verified.png`,
  `docs/phase-2/evidence/ondeck-row-verified.png`.

**Verification:** `swift test` → 73/73 (PlexKit 26, PlaybackKit 23, SyncKit
24); `xcodebuild` clean — no Swift warnings (the build log's only warning is
toolchain `appintentsmetadataprocessor` metadata noise, unrelated to source).
