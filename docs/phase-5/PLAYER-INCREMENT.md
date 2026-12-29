# Phase 5 — Presentation & player polish increment

**Date:** 2026-12-26 (Step 16 addendum 2026-12-27; post-Step-16 behavior changes §9–§11,
2026-12-27). **Scope:** Wave A (Steps 1–5, pure
PlaybackKit presentation core), Wave B (Steps 6–9, app wiring), Wave C (Steps 10–14,
user-visible player features), Wave D (Step 15 gate — landed here), and the P1 optional
Step 16 Dynamic Theater addendum (§8, landed 2026-12-27; **renumbering note:** the "final
close-out/evidence" step that earlier drafts called Step 16 is renumbered Step 17 and awaits
the hardware session — Step 16 in this document is the P1 optional Dynamic Theater port).

**Status:** Steps 1–16 landed, plus the post-Step-16 behavior changes of §9 (2026-12-27,
uncommitted pending the hardware re-run). `swift test` **480 green** (PlaybackKit 254,
SyncKit 170, PlexKit 38, AmbercladStore 18; includes 52 `DynamicTheaterTests`); `xcodebuild`
Debug builds with zero Swift compiler warnings. Dynamic Theater is flag-gated (**default
off**): its live smoke rows P30–P33 are **NOT YET RUN** on the current build (human/hardware
run; the earlier P30 pass ran against the pre-change build).
The **live** matrices are human-run: the 50-cycle presentation gate (P29,
[gate-evidence/README.md](gate-evidence/README.md)) **PASSED 2026-12-26 (run 3):
`PRESENTATION GATE PASS cycles=50 pip=5`** (`completedCycles=50 pipRounds=5 samples=211
listenerClosed=true`, stderr empty; run 1 FAILed `criterion=pip-stop` on a start→stop race
fixed app-side with `PiPStopPolicy`, run 2 FAILed the same criterion only because the display
was asleep/session locked — environmental, not code; see gate-evidence README "Run 2"/"Run 3").
P19,
P22–P25 and the S1/S2 spot checks are **hardware-verified 2026-12-26**; the H1–H18 ×
presentation matrix, P15–P18, P26–P28 and S14 remain **pending/blocked**
([SMOKE.md](SMOKE.md)). Earlier live results
recorded in SMOKE.md: P5/P7/P8-docked/P9/P11 verified (P5/P7 with real hardware), P6 verified
live, P10 partial (backdrop visual + More-menu code; menu opening pending hardware), P12
SDR-only, P13/P14 deferred to the Q8 hardware session.

## 1. What landed, by wave

### Wave A — pure PlaybackKit presentation core (Steps 1–5)

- **`PlayerTransitionModel.swift`:** per-corner radii, `PlayerSurfaceRect`,
  `PlayerStageGeometry` (inline 16:9 fit, height-aware mini rect, full-screen rect,
  proxy/fallback rects, close/peek rects, visible-anchor clamp, interpolations), spring specs +
  deterministic `PlayerSpringSolver`, `PlayerGestureSpec`/`PlayerGestureTracker` + release
  projection, `WatchPullPolicy`/confirmation gate.
- **`PlayerPresentationModel.swift`:** the UI-free phase machine — `.hidden`, `.inline`, `.mini`,
  `.fullscreen`, `.settling`, `.tracking`, `.awaitingAnchor`, `.closing`; morphs
  (minimize/restore/fullscreen/close), gesture tracking/cancel, anchor deadline + timeout,
  reduce-motion cuts, derived surface rect/corner radii, chrome opacities
  (inline/mini/fullscreen), shadow weight, backdrop opacity, hit-testing gates, preview output.
- **`PlayerPresentationRouting.swift`:** `PresentationRouteQueue` (activate/minimize intents
  arriving mid-morph, newest wins), `PlayerAnchorStorePolicy` (anchor disposition by phase/role,
  M2), `PlayerSurfaceHitPolicy` (pointer gating).
- **`ScrollGestureGates.swift`:** `PullToMinimizeGate` (inline pull eligibility/accumulation/
  abort), `MiniPlayerRestoreGate` (scroll-down restore over the docked mini, m6), chrome activity
  policy seeds.
- **`PresentationAdvisory.swift`:** `PresentationAdvisoryInputs` and
  `PresentationAdvisory.compute` truth table (Dolby Vision / HDR10 / HLG not-presented warnings,
  HDR-conditional Low Power and PiP notes, plan warnings); presentation preferences in
  `PlaybackPreferences` (subtitle scale/background, auto-hide delay, skip policies later).
- **Tests:** `PlayerPresentationModelTests`, `PlayerTransitionModelTests`,
  `PlayerLayoutAndChromeTests`, `PresentationRoutingTests`, `ScrollGestureGatesTests`,
  `PresentationAdvisoryTests`, `SkipPolicyTests`.
- Snapshot gate at the end of Waves A+B: **353 tests / 0 failures** (PlaybackKit 128,
  SyncKit 170, PlexKit 37, AmbercladStore 18); `xcodebuild` zero warnings.

### Wave B — app wiring (Steps 6–9)

- **`PlayerPresentationController.swift`** (new): MainActor `@Observable` driver of the pure
  model; measured inline anchors (`PlayerAnchorNSView`/`PlayerSurfaceHost`), stage registration,
  single monotonic clock (`systemUptime`) for every model event and tick, 120 Hz `Timer` ticker
  only while a flight/gesture/anchor wait is running, route-queue consumption, `activate`/
  `minimize`/`stopAndHide`/`toggleFullscreenStage`, gesture forwarding
  (`gestureBegan`/`Moved`/`Ended`/`Cancelled`), `onRestoreCommitted`/`onMinimizeCommitted`
  hooks, live Reduce Motion observer
  (`NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`), reporting to the coordinator.
- **`PlayerStageHost.swift`** (new): window-level `PlayerStageView`/`PlayerStageContainerView`
  with the masked `HeroContainerView` (single persistent `AetherPlayerView`, attached once) and
  the sibling `ShadowHostView`; applies geometry/corners/shadow/backdrop synchronously under
  `CATransaction.setDisableActions(true)`.
- **`PlayerSurfaceHost.swift`** (new): `PlayerAnchorView`/`PlayerAnchorNSView` placeholder that
  measures the inline anchor in stage coordinates and registers with the controller.
- **`PlaybackCoordinator.swift`:** presentation mirror (`presentationPhase`,
  `presentationSurfaceRect`, `presentationShadowWeight`, `presentationBackdropOpacity`,
  `presentationEvents` ring, `presentationDidChange`/`presentationGeometryDidChange`) and the
  diagnostics PRESENTATION block; never touches the sync chain/session.
- **`AppState.swift`:** owns `presentation`; `play` (push + activate), `restorePlayer`,
  `minimizePlayer`, `pop` (Back → minimize when live, else stop), `popPlayerRouteForDockedMini`
  (Q16), `stopPlaybackAndBack`, `toggleMiniPlayer`/`canToggleMiniPlayer`/`miniPlayerToggleTitle`,
  `canToggleStagePresentation`, `selectTopLevel` stop-and-hide, presentation hooks wired.
- **`PlayerGestureMonitors.swift`** (new): pull-to-minimize monitor, docked-mini scroll-down
  restore monitor, discrete-wheel settle timer (see P5/P7); **`PlayerChromeActivity.swift`**
  (new): shared chrome activity clock/monitor (pointer/key/scroll/menu/scrub pins, auto-hide).
- **Views:** `PlayerPage.swift` reworked to video + chrome only (Q13) with the full-width inline
  anchor (Q15); `PlayerStageOverlay.swift` (new: backdrop below the stage, cards, mini/full
  chrome, loading cover; later subtitle/skip layers); `MiniPlayerChrome.swift` (new:
  hover-reveal expand/✕ circles + capsule + progress line, click seek, docked cards);
  `PlayerChrome.swift` (top bar, controls capsule, version menu, full-screen stage chrome);
  `RootView.swift` always mounts `PlayerStageOverlay`/`PlayerPageChrome`; `AmbercladApp.swift`
  adds View-menu items (Mini Player, Full-screen Stage ⇧⌘F; no theater — Q14).
- **Step 9 specifics:** chrome auto-hide (`PlayerChromeVisibilityPolicy`, shared
  `PlayerChromeActivity`, default 3 s, disabled ≤ 0), Esc cascade (`PlayerEscapeCascade`:
  stage full-screen → native full screen → Back/minimize), full-screen stage backdrop and
  chrome, version/audio menus, window-resize handling; Q16 pull commit pops the player route
  (mirrors Back's rule; previous page beneath the docked mini).
- **Fix:** corrected stale Q13–Q16 comments in `PlayerPage` and
  `PlaybackPreferences` (theater-dimming note clarified); removed the dead
  `setPopoverPresented`/`isPopoverPresented` after Q12 struck the dimming popover (the sheet pin
  runs through `infoSheetRequested`).
- **Live results recorded in [SMOKE.md](SMOKE.md):** P5/P7 hardware-verified; P6 fully verified
  live; P8 docked-card verified (reduce-motion/HDR parts pending); P9/P11 verified on the Q16
  build with synthetic input; P10 partial; P12 SDR-only; P13/P14 deferred.

### Wave C — user-visible player features (Steps 10–14)

- **Step 10 — subtitle overlay, track menu, C/A keys, settings rows:**
  `SubtitleOverlayMapping` (placement table, floored clock, visibility gate),
  `SubtitleOverlay` additions (rich runs, normalized `\an`/`\pos` placements with clamping,
  forced emphasis, bitmap cues with bottom-centre fallback, plain black opacity pill + text
  shadow only), `SubtitleTrackListing` (honest `Engine native`/`Overlay`/`Burn-in` mode labels;
  Burn-in unreachable until a real signal exists), `TrackSelectionCycle` (C: Off → tracks → Off;
  A: wrapping audio cycle), `SubtitleOverlayView`, Subtitles menu with mode labels, Settings
  subtitle size (50–250 %) and background (0–100 %) rows, coordinator cue mirrors cleared on
  track switch/off/reset/version-switch/engine-initiated change; presentation-only (no sync side
  effects). Tests: `SubtitleOverlayMappingTests` (14), `SubtitleOverlayTests` (7),
  `SubtitleTrackListingTests` (6) → PlaybackKit 144, total 369.
- **Step 11 — skip pills, undo banner, Next Episode pill:**
  `SkipSession` (once-per-marker `skippedKeys`/`bannerShownKeys`, undo-once keeping the marker
  skipped, deterministic 6 s banner expiry), `SkipPolicy`/`SkipPillPresentation`/
  `SkipOverlayVisibility`/`SkipEvaluationGate` (200 ms throttle, immediate at window
  boundaries), `UpNextSelector.nextSeason`; `PlexAccount.plexPass` tri-state
  (`roles` → `subscription.active` → unknown); coordinator skip derivation on throttled ticks,
  auto-skip once (records the marker before the ordinary `seek(to:)`), Next Episode via the
  existing replacement path, honest Plex Pass gating (`passRequired` → no pill + Settings note);
  `SkipPill.swift` (glass pill bottom-trailing + banner bottom-leading inside the hero rect,
  `⇧S`), Settings rows (Skip intro Off/Ask/Auto; Skip credits Off/Ask/Ask+Next); P16–P18 rows.
  Tests: `SkipSessionTests` (15), `UpNextTests` (+3), `PlexFixtureDecodingTests` (+1) →
  PlaybackKit 160, PlexKit 38, total 386.
- **Step 12 — ended-card Next Episode + `N` key:** Q13-slimmed Up Next; ended card
  gains primary **Next Episode** + `Next: S2 · E19 · <title>` caption with Play Again secondary,
  unchanged when no next resolves; `N` shortcut → `playNextEpisode()` (inert in mini, guarded,
  no swap mid version-switch); `upNext` survives `.ended` (only the in-playback skip surface is
  cleared); one-shot ended-card action latch; sync invariant preserved (one final report from
  `.ended`, awaited before `sync.stop`, one `started` for the next episode). No new PlaybackKit
  pure logic (existing `UpNextTests`/`SkipSessionTests` cover) — test count unchanged (386).
- **Step 13 — scrubber v2, hoisted keyboard, menus, reduce motion:**
  `ScrubberModel` (chapters, geometry, hover/drag preview, resident spans; 13 tests),
  `PlayerKeyboardRouting` (transport map on player route and docked mini, `I` minimize/restore
  honesty, inert when idle/typing, shift/repeat rules; 6 tests), `ScrubBar` v2 (engine chapters
  with Plex `Chapter[]` fallback, hover bubble, 28 pt hit target, 12→15 pt knob, resident
  underline, VoiceOver adjustable ±5 s, seek only on release), `PlayerKeyboardShortcuts` hoisted
  at RootView (Space/K/P, ←/→ ±5 s, J/L ±10 s, ⇧S, C, A, N, I), Playback menu gains Next
  Episode/Subtitles/Audio submenus, View menu Mini Player/Full-screen Stage (no theater),
  `PlayerPresentationModelTests.testLiveReduceMotionToggleAppliesToSubsequentTransitions`;
  P22–P25 rows. PlaybackKit 180, total 406.
- **Step 14 — presentation advisories, status chip, Playback Info section:**
  `DisplayEnvironment.swift` (new: screen EDR headroom current/potential, eligibility via the
  same `AVPlayer.eligibleForHDRPlayback` diagnostics already used, Low Power Mode, screen
  name/scale; observers installed once from `attach(app:)`, removed in `stop()`/`deinit`;
  read-only); `AdvisoryStatusChip` (new pure selector: recording note never raises the chip,
  one chip, primary warning/info, `+N`, full tooltip/VoiceOver; 6 tests);
  `PlaybackCoordinator.advisoryInputs` is the single source for `advisories`, the chrome chip,
  the `PlaybackInfoSheet` Presentation section and diagnostics; `PlayerTopBar` status chip
  (inline + full-screen stage; absent in mini); `PlaybackInfoSheet` Presentation section;
  `PresentationAdvisory.compute` untouched. PlaybackKit 186, total 412. P26–P28 rows (not yet
  run).

### Wave D — checkpoint + close-out (Steps 15–16)

- **Step 15 — 50-cycle presentation checkpoint + docs (this change):**
  - **`Amberclad/Playback/PresentationGate.swift`** (new, `#if DEBUG` only; sibling of
    `PlaybackGate.swift` so the Phase 2 gate is untouched):
    `AMBERCLAD_PRESENTATION_GATE=<ratingKey>` (`=1` → `1142`); idempotent `running` guard;
    refuses to run when playback is already active (`criterion=concurrent-session`); drives the
    **real** app session via `app.play(ratingKey:, startFromBeginning: true)`; 50 cycles of
    (`app.minimizePlayer()` → `app.restorePlayer()` → `presentation.toggleFullscreenStage()` ×2)
    with route pop/push verified (Q16) and the in-window full-screen stage (⇧⌘F; no theater);
    5 PiP rounds (`playback.startPiP()`/`stopPiP()`) after cycles 10/20/30/40/50; samples the
    engine snapshot at every steady step (211 samples) against the PASS criteria; tears down via
    the ordinary quit path and prints `PRESENTATION GATE PASS cycles=50 pip=5` (or
    `FAIL … criterion=<first violation>`).
  - **`PlaybackHost.swift`:** DEBUG-only `isSessionStreamClosed` probe (set from the
    `AsyncStream.Continuation.onTermination`, reset on each `beginSession`) so the gate can
    verify the session listener closes on teardown (the app's single coordinator event pump —
    the gate adds no second consumer); no behavior change outside DEBUG.
  - **`RootView.swift`:** `PresentationGate.runIfRequested(app:)` after the existing
    `PlaybackGate` call (no-op unless its env var is set).
  - **Docs:** [gate-evidence/README.md](gate-evidence/README.md) (runbook, PASS criteria table,
    real-session design + watch-state safety; first run 2026-12-26 FAIL `criterion=pip-stop`),
    SMOKE P29 + H1–H18 × presentation
    matrix + S1/S2/S14 spot checks + ep 1142 pre-state/restore pointer, this increment, README
    status.
  - **No new package tests:** the gate is app-target orchestration; no new pure package logic
    was added. The `onTermination` probe is DEBUG-only and live-verified by the hardware run.
  - **Live run: RAN 2026-12-26** (hybrid hardware session, lead-run) — `FAIL cycles=10 pip=0
    criterion=pip-stop`: 10/10 cycles passed every other criterion; programmatic PiP start works
    without a user gesture; programmatic PiP stop never completed (a stop landing in AVKit's
    start transition was dropped; fixed app-side: `PiPStopPolicy` + `PlaybackHost` defer a stop
    requested while starting until `didStart`, re-issue an unacknowledged stop twice; 13
    `PiPStopPolicyTests`). **Run 2 (21:53) FAILed `criterion=pip-stop` for an environmental
    reason** — display asleep/session locked, macOS CPS denied Amberclad frontmost status, so
    the accepted stop (`willStop`, status 3 → 6, `Restore Completed`) never reached `Close`/
    `didStop`; 9 PlaybackProbe handler/environment bisect arms all passed. **Run 3 (22:11,
    awake + unlocked + frontmost confirmed, `caffeinate`) PASSED: `PRESENTATION GATE PASS
    cycles=50 pip=5`** (211 samples, listenerClosed=true, stderr empty; evidence
    `*-rerun.*` / `watch-state-*-rerun.txt` in gate-evidence). The implementation increment
    itself had no live run.
- **Step 16 — Dynamic Theater (P1 optional, flag-gated, default off):** see §8. The earlier
  "Step 16 — final close-out/evidence" item is the final close-out and is renumbered **Step
  17**: not yet landed (awaits the hardware session for the live gate + matrices and the
  P30–P33 Dynamic Theater rows).

## 2. Decisions, deviations and verifier dispositions

### Q-decisions applied (Q13–Q16)

| Decision | Applied as |
| --- | --- |
| Q13 video + chrome only | During playback the player page is video + chrome only: no title/badges block, Details/Chapters & Markers/Up Next sections, right column or rail; `PlayerPageLayout` breakpoints removed (see `PlayerLayoutModel.swift` header). Episode info stays on the pre-play detail page. Up Next surfaces only in the credits pill and the ended card/`N` (Step 12). |
| Q14 theater dead end-to-end | No theater phase, no theater key (`T`), no theater menu item, no theater dimming/More toggle. The only full-screen surface is the in-window full-screen **stage** (⇧⌘F); the Esc cascade is stage → native → Back/minimize. Gate and SMOKE use mini + full-screen stage only; no theater identifiers in new code. `dynamicTheaterEnabled` remains a separate persisted P1 opt-in (default false) for gated Wave D work only. |
| Q15 full-width inline | Inline video spans the full page width at 16:9 over pure black (`PlayerPage.horizontalInset = 0`); height-limited and centered when the window is narrower than 16:9. |
| Q16 committed pull pops route | A committed pull-to-minimize pops the player route so the previous page shows beneath the docked mini (same as Back); `AppState.popPlayerRouteForDockedMini()` / `onMinimizeCommitted`. |

### Wave A accepted deviations (12)

| # | Deviation | Why / effect |
| --- | --- | --- |
| 1 | Height-aware `miniRect(in:)` | `PlayerStageGeometry.miniRect` fits very short stages (`width = min(360, availableWidth, availableHeight * 16/9)`) so the docked mini never grows outside the stage; covered by `PlayerTransitionModelTests.testMiniRectNormalGeometryAndTinyStageInvariants`. |
| 2 | Local `fallbackTopInset = 52` | The inline proxy/fallback rect uses a local 52 pt top inset (`PlayerStageGeometry.fallbackTopInset`, `fallbackMargin = 14`) rather than a shared layout constant; used only when a measured anchor times out. |
| 3 | Hidden → restore activation | `PlayerPresentationModel` accepts `.restore` from `.hidden` as an attach at the measured anchor (no spatial flight): `awaitingAnchor(.inline)` then settles inline. Needed for first activation and `activate()` on a live session whose surface was hidden. |
| 4 | Full-screen origin-phase return | Exiting the full-screen stage records `origin: .fullscreen, destination: .inline` (`exitFullscreen`), so derived geometry/opacity during the return flight comes from the full-screen origin phase until the inline anchor is measured. |
| 5 | New full-screen opacity curves | Full-screen chrome/backdrop/shadow derive from dedicated full-screen curves in `derivedChrome`/`derivedBackdrop` (not the mini curves): backdrop rises on entry and falls on exit, chrome fades early in and out late. |
| 6 | `passRequired` → `.none` | A non-Pass/unknown account with markers reports `SkipAvailability.passRequired` but `decide()` returns `.none` (no pill, no auto-skip); the UI shows the Settings explanatory note, never a dead button. |
| 7 | Undo keeps marker key skipped | `SkipSession.undo` clears the banner and returns the pre-skip playhead once, but leaves the marker in `skippedKeys`, so an Auto policy never re-skips after the undo seek lands back inside the marker (no loop). |
| 8 | HDR-conditional Low Power/PiP advisories | `PresentationAdvisory.compute` emits the Low Power tone-map and PiP SDR-composite notes only for HDR/DV content (SDR/unknown emit only the static recording note); preserved untouched by Steps 14+ and documented in the P26 truth table. |
| 9 | Up Next fallback has no implicit current-key exclusion | `UpNextSelector.fallbackFromOnDeck(showKey:items:excludingRatingKey:)` excludes the current episode only when the caller passes `excludingRatingKey` (the coordinator passes `item.ratingKey`); the pure selector has no hidden "current" state. |
| 10 | Clock discipline | `PlayerPresentationController` uses one monotonic clock (`ProcessInfo.processInfo.systemUptime`) for every model event and tick; the model's `advance(by:)` adds the same elapsed `dt`, so anchors never time out from clock divergence. |
| 11 | `miniRestore` projection horizon 0.14 s | `PlayerGestureSpec.miniRestore` uses `projectionHorizon = 0.14` (pull uses 0.12), `fullTravel = 180`, `commitThreshold = 0.35`; covered by `PlayerTransitionModelTests.testGestureSpecPresetsMatchConfiguredThresholds`. |
| 12 | Illegal transitions are no-ops | `PlayerPresentationModel.beginMorph` ignores transitions not valid from the current phase (`default: return`), leaving the model/output untouched rather than crashing or guessing. |

### Step 10–15 dispositions

| Item | Disposition |
| --- | --- |
| Step 10 `A` key cycles audio tracks | A SwiftUI `Menu` cannot be opened programmatically, so `A` cycles audio tracks first → … → last → first (same tracks the Audio menu lists; no "off"); `C` cycles Off → tracks → Off. Documented in SMOKE P15. |
| Step 10 burn-in labels | `Burn-in` is never claimed on a guess: no plan/decision/engine field reports burn-in today and Amberclad never requests `subtitles=burn`; rows are `Engine native` or `Overlay` only (`PlaybackCoordinator.subtitlesBurnedIn == false`). |
| Step 10 subtitle placement approximation | Two-fraction placement model over the cue/hero: `\an`/`\pos` placed at the same fraction of the cue as of the hero; `\pos` combined with a differing `\an` anchor can be off by up to half the cue extent on that axis; bottom-row anchors honor `bottomInset`. Documented on `SubtitlePlacement` and SMOKE P15; extend with an explicit anchor-mode field if hardware review flags fidelity. |
| Step 10 verifier minors | Bottom-row anchors honor `bottomInset`; engine-initiated track change and version switch clear cue mirrors; uniform corner clip uses the max hero radius. |
| Step 11 skip seeks | Skip/undo calls the existing `seek(to:)` only — no direct sync-scrobble/complete, no queue write; timeline sees only normal `seeked`/progress rows. |
| Step 11 Plex Pass gate | `PlexAccount.plexPass` from the sign-in payload (`roles` contains `plexpass`, else `subscription.active`; `nil` unknown); only `true` enables skipping; unknown/false → `passRequired`, no dead controls, Settings note. |
| Step 11 verifier minors (6) | `playNextEpisode` invalidates `upNext`/decision before starting (no double-start on rapid clicks); skip overlay never mounts under the loading cover; stale pill held while a seek is in flight; `clearSkipAffordances` dismisses the session banner, resets the gate and cancels Up Next resolution; in-place route replacement clears the forward stack; SMOKE credits values tightened to exact ms. |
| Step 12 slimmed Up Next + latch | Rail stays cancelled (Q13); `upNext` survives natural end and surfaces only in the credits pill and ended card/`N`; the ended card's first action wins and disables both action buttons (a double-click can't race a second `start`); sync invariant: `.ended`'s single final report, `endCurrentSessionForReplacement` awaits the sync chain before `sync.stop`, `PlaybackSyncTracker` ignores `.stopped` after `.ended`. |
| Step 13 keyboard hoist | All transport keys + `I` live in one `PlayerKeyboardShortcuts` monitor at RootView (works inline, full-screen stage, docked mini); `PlayerPage` keeps only `F` and `Esc` so no key fires twice. Same-window, sheet/menu, text-input and ⌘/⌃/⌥ chords pass through; repeat only for the four seek keys. ↑/↓ volume, 0–9 jumps, `,`/`.` step and −/+ speed stay deferred (Q9). |
| Step 13 scrubber seek timing | Seek issues once on release through the existing `seek(to:)`; hover/drag never seeks; `ScrubBar` hit target 28 pt, knob 12→15 pt; Plex `Chapter[]` fallback only when the engine reports none; silent when both absent; resident underline only from the engine `$residentRanges` mirror. |
| Step 13 verifier minors (6 fixed) | VoiceOver adjustable uses the clamped `displayedTime`; chapter notches keyed by offset; bubble edge clamp via named constant; idle menu title no longer claims Restore; test comment corrected; SMOKE P22 seek-timing wording fixed. |
| Step 14 single source + recording note | `DisplayEnvironment` (AppKit observers) + `PlaybackCoordinator.advisoryInputs` feed advisories, chip, InfoSheet and diagnostics from one snapshot; the recording note is a fixed static string (no ScreenCaptureKit, no detection, Q6) and never raises/ranks the chip; chip sits top-trailing in `PlayerTopBar` (inline + stage, absent in mini). |
| Step 14 verifier minors (5 fixed) | Diagnostics advisory rows computed from the same inputs snapshot; unused `presentationState` input population + third label mapping removed; `PlaybackDiagnostics` doc comment corrected; `DisplayEnvironment.stop()` documented; sheet fact rows + advisory rows read one `advisoryInputs` snapshot. |
| Step 15 gate design | Real app session, not a private host: runs the true route/presentation/stage/coordinator stack; single persistent surface never detached; refuses a second concurrent session; watch-state-safe via start-from-0 + `min(600 s, 25 % of duration)` cap (ep 1142: 600 s ≈ 23.3 %), no scrobble, normal bounded timeline + one final `stopped`, pre/post capture + restore via `smoke-watch-state.py`. PiP rounds interleaved after cycles 10/20/30/40/50. |
| Step 15 listener closure | The app's single event-stream consumer (coordinator `eventTask`) is the listener; DEBUG-only `PlaybackHost.isSessionStreamClosed` (from `AsyncStream` `onTermination`) proves it terminates on teardown without adding a second consumer. |
| Step 15 criteria tolerance | `currentTime` monotonic allows 0.01 s sampling tolerance; `videoFormat` is compared on the engine snapshot `format` (the same value the coordinator mirrors) plus the coordinator `videoFormat` once set; `firstFrameReady` requires both host and coordinator true. |

## 3. Verification

| Command | Result |
| --- | --- |
| `cd Packages/AmbercladCore && swift test` | **412 tests, 0 failures** at Step 15 close — PlaybackKit 186, SyncKit 170, PlexKit 38, AmbercladStore 18; the PiP-stop fix step adds 13 + 3 `PiPStopPolicyTests` → **428/0** (PlaybackKit 202) on the current tree |
| `xcodegen generate` (new app file `PresentationGate.swift`) | project regenerated cleanly; `project.pbxproj` +4 lines only |
| `xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug -destination 'platform=macOS,arch=arm64' build` | `** BUILD SUCCEEDED **`, 0 errors, zero compiler warnings (only the benign `appintentsmetadataprocessor` note); **42** `SwiftCompile`/`SwiftDriver` actions on the final incremental pass |
| Token grep gate `rg -n "X-Plex-Token\|token=" Amberclad/Playback/PresentationGate.swift Amberclad/Playback/PlaybackHost.swift Amberclad/Views/RootView.swift` | no matches (gate logs no headers/tokens; `PlexRedactor` used for failure messages) |
| Gate env guard review | `PresentationGate.requestedRatingKey` returns nil unless `AMBERCLAD_PRESENTATION_GATE` is set (and not `PLAYBACK_GATE`); `runIfRequested` returns immediately without the env var; the whole file is `#if DEBUG` (compiled out of Release) |
| Live P29 gate run | **PASS 2026-12-26 (run 3) — `PRESENTATION GATE PASS cycles=50 pip=5`** (`completedCycles=50 pipRounds=5 samples=211 listenerClosed=true`); run 1 FAIL `criterion=pip-stop` (start→stop race, fixed by `PiPStopPolicy`), run 2 FAIL (environmental: display asleep/locked, CPS frontmost denial — not code) ([gate-evidence/README.md](gate-evidence/README.md)) |
| Live H1–H18 × presentation matrix, P15–P18, P26–P28, S14 | **PENDING** — human-run ([SMOKE.md](SMOKE.md)); P19/P22–P25 + S1/S2 hardware-verified 2026-12-26 |

Unit coverage by Wave C step (per-step deltas re-verified from `git grep "func test"` at each
commit): Step 10 +16 (PlaybackKit 128→144, total 353→369 — new `SubtitleOverlayMappingTests`
14 + `SubtitleTrackListingTests` 6, net of the `SubtitleOverlayTests` rewrite), Step 11 +17
(PlaybackKit +16 → 160: new `SkipSessionTests` 15 + `UpNextTests` +1; PlexKit +1 → 38; total
369→386), Step 12 none, Step 13 +20 (PlaybackKit 160→180, total 386→406 — `ScrubberModelTests`
13, `PlayerKeyboardRoutingTests` 6, `PlayerPresentationModelTests` +1), Step 14 +6 (PlaybackKit
180→186, total 406→412 — `AdvisoryStatusChipTests`). Step 15 adds none (app-target gate);
PiP-stop fix +16 (PlaybackKit 186→202, total 412→428 — `PiPStopPolicyTests`: 13 for the
fix + 3 verifier-round regression guards).

## 4. Audit — P-row / H-row → counterparts

### 4.1 P-row → code + unit counterpart

| P row | Step | Counterpart (PlaybackKitTests unless noted) |
| --- | --- | --- |
| P0 build/unit/launch | — | §3 above + SMOKE P0 |
| P1 inline under chrome | 7 | `PlayerPresentationModelTests`, `PlayerLayoutAndChromeTests` (inline chrome/geometry) |
| P2 Back → mini, no reload | 7–8 | `PlayerPresentationModelTests` minimize flight; `PresentationRoutingTests`; live P2 in SMOKE |
| P3 Stop & Back / ended/failed Back | 5, 12 | `PlayerPresentationModelTests` close; `PlayerLayoutAndChromeTests.testEscapeCascade`; live P3 |
| P4 re-play, resize, reduce motion, PiP restore, PlaybackGate | 4–9 | `PlayerPresentationModelTests` (idempotent resize/reduce-motion), `PlayerTransitionModelTests.testMiniRectNormalGeometryAndTinyStageInvariants`, `PlayerLayoutAndChromeTests` |
| P5 pull-to-minimize | 8 | `ScrollGestureGatesTests`, `PlayerTransitionModelTests.testWatchPullPolicyAndConfirmationGate`; hardware-verified live |
| P6 mini chrome | 8 | `PlayerPresentationModelTests`; verified live |
| P7 scroll-down restore | 8 | `ScrollGestureGatesTests`; hardware-verified live |
| P8 reduce motion, HDR continuity, docked cards | 8–9, 4 | `PlayerPresentationModelTests.testLiveReduceMotionToggleAppliesToSubsequentTransitions`, `PlayerTransitionModelTests`; HDR live pending |
| P9–P14 full-screen stage, backdrop, chrome auto-hide, HDR, version switch | 9 | `PlayerPresentationModelTests`, `PlayerLayoutAndChromeTests` (`testChrome*`, `testEscapeCascade`, `testFullscreenChromeHitFlagFollowsFullscreenOpacity`, `testVersion*`), `PlayerTransitionModelTests`; live P9/P11 verified, P10/P12 partial, P13/P14 deferred |
| P15 subtitle overlay/menu/settings | 10 | `SubtitleOverlayMappingTests`, `SubtitleOverlayTests`, `SubtitleTrackListingTests`; live pending |
| P16–P18 skip pills/undo/Next Episode | 11 | `SkipSessionTests`, `SkipPolicyTests`, `UpNextTests.testNextSeasonSelection`, `PlexFixtureDecodingTests` (Pass tri-state); live pending |
| P19 ended-card Next Episode + `N` | 12 | `UpNextTests`, `SkipSessionTests` (Next Episode only with a next); live **PASS 2026-12-26** (inline ended-card path + exactly-once completion; variants unconfirmed) |
| P22–P25 keyboard, Esc cascade, reduce motion, scrubber v2 | 13 | `PlayerKeyboardRoutingTests`, `PlayerPresentationModelTests.testLiveReduceMotionToggleAppliesToSubsequentTransitions`, `ScrubberModelTests`, `PlayerLayoutAndChromeTests.testEscapeCascade`; live **PASS 2026-12-26** |
| P26–P28 advisories, recording note, H12–H15 | 14 | `AdvisoryStatusChipTests`, `PresentationAdvisoryTests`; live pending |
| P29 50-cycle presentation gate | 15 | app-target `PresentationGate.swift` (no package tests); criteria map in §1/§2 and gate-evidence README; live **PASS 2026-12-26 run 3** `cycles=50 pip=5` (run 1 FAIL start→stop race fixed by `PiPStopPolicy`; run 2 FAIL environmental, display locked) |

### 4.2 H-row → presentation coverage (no theater after Q14)

| H | Presentation states required | Model/code counterpart | Live status |
| --- | --- | --- | --- |
| H1 | inline → mini → stage → PiP | P1–P12 rows; P29 gate (ep 1142 SDR) | PENDING (P12 SDR partial) |
| H2 | + subtitle overlay/gating | `SubtitleOverlayMappingTests`, `SubtitleOverlayTests`, `SubtitleTrackListingTests` | PENDING |
| H3, H4 | HDR10/HLG continuity across every state | `PlayerPresentationModelTests` (geometry only, no EDR); `PresentationAdvisoryTests` | PENDING (Q8) |
| H5, H6, H7 | DV P5/P8.1/P8.4 in every state + PiP | `PlayerPresentationModelTests`; `PresentationAdvisoryTests` (DV warning truth table) | PENDING (Q8) |
| H8, H9, H10 | HDR/DV MKV + audio + PGS through every state | `PresentationAdvisoryTests`, `SubtitleOverlay*Tests` | PENDING (Q8) |
| H11 | SDR MKV + forced subtitle through states | `SubtitleTrackListingTests`, `SkipSessionTests` | PENDING |
| H12, H13 | quality cap/relay states + Version menu in mini/stage | version-option tests, `PresentationAdvisoryTests` | PENDING |
| H14 | multi-version inline/mini/stage/PiP | `PlayerLayoutAndChromeTests.testVersion*`; P13/P14 path | PENDING (Q8) |
| H15 | display/Low Power changes in every state | `PresentationAdvisoryTests` (truth table), `AdvisoryStatusChipTests` | PENDING |
| H16 | mini + full-screen stage + PiP (theater removed) | P29 gate + `PlayerPresentationModelTests`; PiP via `PictureInPictureSession` | PENDING (Q8); P29 SDR **PASS 2026-12-26 run 3** (`cycles=50 pip=5`, 5/5 PiP rounds); HDR/DV runs pending |
| H17 | AV1/VP9 in every state or clean fallback | planner/fallback tests (Phase 2) | PENDING |
| H18 | failure/kill/fallback while inline/mini/stage/PiP | `PlayerPresentationModelTests` close/failure overlay; `PlayerLayoutAndChromeTests.testEscapeCascade` | PENDING (unit/model only) |

## 5. Known gaps / risks

- **Phase 5 live matrices partly run (2026-12-26 hybrid session):** the P29 gate **PASSED on
  run 3** (`PRESENTATION GATE PASS cycles=50 pip=5`); run 1 failed on the start→stop race
  (fixed by `PiPStopPolicy`), run 2 failed only because the display was asleep/session locked
  (CPS denied the app frontmost status; environmental, not code). P19/P22–P25 and S1/S2 are
  hardware-verified. Still pending: H1–H18 × presentation, P15–P18, P26–P28, S14. The earlier
  P5–P9/P11 results (P5/P7 hardware, others synthetic) are recorded in SMOKE.md; P10, P12,
  P13/P14 are partial/deferred.
- **DV/HDR fixtures are not on the test server yet** (Q8): H3–H10, H12–H15 presentation runs
  need the acquisition/lab session; SDR continuity is not evidence for HDR/DV states.
- **Programmatic PiP — start verified, stop race fixed (2026-12-26):** the gate's
  `playback.startPiP()` worked without a user gesture (`pip=didStart` in ~0.16 s); the run
  failed `criterion=pip-stop` because `stopPiP()` landed while AVKit was still starting
  (19:17:58.29, before `didStart` at 19:17:58.449) and AVKit dropped it (a stop issued in
  the active state is accepted — teardown moved status 3 → 6). Fix: `PiPStopPolicy`
  (PlaybackKit) + `PlaybackHost` defer a stop requested while starting until `didStart`
  and re-issue an unacknowledged stop twice, 0.35 s apart; the verifier round added a
  re-arm when a fresh request follows exhausted retries without acknowledgment, and an
  engine-truth seed in `stopPiP()` for the sub-tick `$isActive` gap (`PiPStopPolicyTests`,
  +16; `swift test` 428/0). Minimal repro (`Tools/PlaybackProbe --pip-stop …`) validated the race
  and the deferral; the full gate re-run **PASSED 2026-12-26 run 3** (`cycles=50 pip=5`, 211
  samples). Run 2's FAIL was environmental (display asleep/session locked → CPS denied
  Amberclad frontmost status → accepted stop never reached AVKit `Close`/`didStop`); the runbook
  now requires an awake/unlocked display, `caffeinate`, and a confirmed frontmost app before the
  run proceeds. See the gate-evidence README ("Run 2", "Run 3").
- **Gate runtime vs safety cap:** 200 morphs + 5 PiP rounds must finish inside
  `min(600 s, 25 % of duration)`; heavy system load could exceed it on a short item
  (`criterion=playhead-safety-bound`). Ep 1142 at 2573.6 s has ~10 min of headroom by design.
- **Gate startup needs a visible window and a ready (signed-in, server-selected) app:** it runs
  from RootView's `.task(id: app.phase == .ready)`; if inline first frame never renders it fails
  `startup`.
- **The gate does not exercise real gesture input:** P29 is programmatic (`minimizePlayer`,
  `restorePlayer`, `toggleFullscreenStage`, PiP); pull/scroll gesture commit paths remain covered
  by model/unit tests and the hardware checks in P5/P7 (synthetic wheel/mouse events cannot
  commit in this harness).
- **Reduce Motion during the gate:** if system Reduce Motion is ON, transitions cut instantly
  (faster, still pass); the 50-cycle gate does not toggle Reduce Motion mid-run (P24 covers the
  live toggle).
- **No unit-test target for the app:** `PresentationGate`, `PlayerPresentationController`,
  stage/surface hosts, `DisplayEnvironment` observers and the gesture monitors are app-target
  code verified by build + hardware smoke; their pure decision helpers live in PlaybackKit and
  are unit-tested.
- **Subtitle overlay active-cue selection** filters the full cue array per engine tick with
  cached rich formatting — watch CPU on very large ASS tracks during the hardware session
  (existing watch-list bullet).
- **`dynamicTheaterEnabled`** preference (default `false`) is now read only by Step 16's
  `DynamicTheaterGate` + `DynamicTheaterWindowController` (Settings → Playback toggle); with
  the flag off the controller is inert (no timer, no window/UserDefaults writes). It was not
  referenced by any player surface in Steps 1–15.

## 6. File map (new / primary modified)

- **PlaybackKit (new):** `PlayerTransitionModel.swift`, `PlayerPresentationModel.swift`,
  `PlayerPresentationRouting.swift`, `PlayerLayoutModel.swift`, `ScrollGestureGates.swift`,
  `PresentationAdvisory.swift`, `AdvisoryStatusChip.swift`, `SubtitleOverlayMapping.swift`,
  `SubtitleTrackListing.swift`, `SkipPolicy.swift`, `SkipSession.swift`, `UpNext.swift`,
  `PlayerKeyboardRouting.swift`, `ScrubberModel.swift`, `DynamicTheater.swift` (Step 16),
  `PiPStopPolicy.swift`.
- **PlaybackKit (modified):** `SubtitleOverlay.swift`, `PlaybackPreferences.swift`, and
  additions to existing models/planner (version options etc.).
- **PlexKit:** `PlexCloudClient.swift`, `PlexModels.swift` (`PlexAccount.plexPass` tri-state).
- **App – Playback (Step 16 additions):** `DynamicTheaterWindowController.swift` (new),
  `DynamicTheaterWindowMonitor.swift` (new, under `Views/Player/`), `onWillLeaveInline` +
  `syncStageBoundsToWindowContent()` in `PlayerPresentationController.swift`, pinned layout in
  `PlayerPage.swift`, `.background` mount in `PlayerStageOverlay.swift`, Settings toggle in
  `SettingsView.swift`, `dynamicTheater:` diagnostics line in `PlaybackDiagnostics.swift` /
  `PlaybackCoordinator.swift`.
- **App – Playback:** `PlayerPresentationController.swift` (new), `PlayerStageHost.swift` (new),
  `PlayerSurfaceHost.swift` (new), `DisplayEnvironment.swift` (new), `PresentationGate.swift`
  (new, `#if DEBUG`), `PlaybackCoordinator.swift`, `PlaybackHost.swift` (DEBUG probe + subtitle
  mirrors), `PlaybackDiagnostics.swift`.
- **App – Views:** `Views/Player/PlayerStageOverlay.swift` (new), `MiniPlayerChrome.swift`
  (new), `PlayerGestureMonitors.swift` (new), `PlayerChromeActivity.swift` (new),
  `SubtitleOverlayView.swift` (new), `SkipPill.swift` (new), `PlayerChrome.swift`,
  `PlayerPage.swift`, `ScrubBar.swift`, `PlayerKeyboardShortcuts.swift` (new),
  `PlaybackInfoSheet.swift`, `Views/RootView.swift`, `Views/SettingsView.swift`,
  `AppState.swift`, `AmbercladApp.swift`, `Amberclad.xcodeproj/project.pbxproj` (regenerated
  via `project.yml`).
- **Tests (PlaybackKitTests):** `PlayerPresentationModelTests`, `PlayerTransitionModelTests`,
  `PlayerLayoutAndChromeTests`, `PresentationRoutingTests`, `ScrollGestureGatesTests`,
  `PresentationAdvisoryTests`, `SubtitleOverlayMappingTests`, `SubtitleOverlayTests`,
  `SubtitleTrackListingTests`, `SkipPolicyTests`, `SkipSessionTests`, `UpNextTests`,
  `PlayerKeyboardRoutingTests`, `ScrubberModelTests`, `AdvisoryStatusChipTests`,
  `PiPStopPolicyTests`, `DynamicTheaterTests` (Step 16, 53 tests); PlexKit:
  `PlexFixtureDecodingTests`.
- **Docs:** `docs/phase-5/SMOKE.md`, `docs/phase-5/PLAYER-INCREMENT.md`,
  `docs/phase-5/gate-evidence/README.md`, `README.md`.

## 7. Addendum — Step 15 gate implementation notes (2026-12-26)

- **Why a sibling file:** `PresentationGate.swift` is a separate `#if DEBUG` file rather than an
  extension of `PlaybackGate.swift`, so the Phase 2 gate's behavior and log lines are untouched
  and the new gate's real-session design is isolated. `xcodegen generate` added it to the app
  target (+4 lines in `project.pbxproj`); Release compiles it out.
- **Env precedence:** `AMBERCLAD_PLAYBACK_GATE` wins when both env vars are set (the legacy gate
  runs first and terminates the app); `AMBERCLAD_PRESENTATION_GATE=1` is an alias for `1142`;
  unset/`0`/empty does nothing.
- **Watch-state protocol:** fresh launch, no active session; ep 1142 from position 0; normal
  started/progress/final-stopped timeline only; hard cap `min(600 s, 25 % duration)`; no scrobble;
  `smoke-watch-state.py preflight`/`show 1142` before, `show 1142` after, `restore-1142` to
  restore. Any other ratingKey is allowed with the same bounded rules.
- **Teardown:** `playback.prepareForQuit()` (stops the session, awaits the final `stopped` row in
  the sync chain) → `presentation.stopAndHide()` → pop the player route → poll
  `PlaybackHost.isSessionStreamClosed` (2.5 s) → log summary + verdict → `NSApp.terminate(nil)`
  (AppDelegate runs the bounded termination flush if outbox work remains).
- **Verdict line:** `PRESENTATION GATE PASS cycles=50 pip=5` on success; otherwise
  `PRESENTATION GATE FAIL cycles=<n> pip=<m> criterion=<first violation>` (criteria list in
  `gate-evidence/README.md` and §2).
- **Build/tests at close of Step 15:** `swift test` **412/0** (PlaybackKit 186, SyncKit 170,
  PlexKit 38, AmbercladStore 18); `xcodebuild` Debug `** BUILD SUCCEEDED **`, zero compiler
  warnings, 42 compile actions on the final pass. Live gate run: **PASS 2026-12-26 run 3 —
  `PRESENTATION GATE PASS cycles=50 pip=5`**, executed on the fix tree at `swift test`
  **425/0** (PlaybackKit 199); the verifier round then added 3 regression-guard tests plus
  the re-arm/engine-seed robustness branches (neither reachable from the gate's exercised
  path: one stop per round, accepted at `didStart`), leaving the tree at `swift test`
  **428/0** (PlaybackKit 202). `xcodebuild` Debug `** BUILD SUCCEEDED **`, zero Swift
  compiler warnings.

## 8. Addendum — Step 16 Dynamic Theater (P1 optional) implementation notes (2026-12-27)

- **What it is:** user-confirmed P1 optional opt-in port of SwifTube's Dynamic Theater window
  choreography (Q10; preference `dynamicTheaterEnabled`, default `false`). While the surface is
  steadily `.inline` on the player route in a normal window, the **`NSWindow` bottom edge**
  collapses to the inline video viewport's bottom edge (1 pt crop) after a 2 s pointer dwell
  over the video or outside the window. A collapsed window ignores the pointer (the
  bottom-edge expansion gate was removed by user decision 2026-12-27 — see §9); it re-expands
  only through the restore paths (preference off, leaving inline, full screen, sheet attach,
  close/relaunch) or the video-visibility guard. Only the window frame, a pinned inline page
  layout and the recovery marker are involved — the engine surface (`AetherPlayerView`), the
  presentation model and every sync path are untouched; window actions never trigger an engine
  rebind/reload (no `load`/`started`/`stopped`).
- **Answers applied (user decisions 2026-12-26, plan §9):** (1) Settings → Playback toggle
  "Dynamic Theater" with the agreed detail copy, no menu/key item (Q14); (2) **PiP stays
  shrunk** — `DynamicTheaterGate.isArmed` has no PiP input (SwifTube parity); (3) "over page" =
  pointer anywhere inside the pre-shrink window outside the video viewport (top/bottom/side
  bands keep the window expanded; pointer over the video or outside the window allows
  shrinking); (4) the chrome capsule is accepted as clipped while shrunk (no chrome-visibility
  suspension); (5) Reduce Motion cuts frame animation (`DynamicTheaterTiming.animatesFrames`)
  with a synchronous settle.
- **Pure core (`Packages/AmbercladCore/Sources/PlaybackKit/DynamicTheater.swift`, new):**
  `DynamicTheaterWindowPhase`, `DynamicTheaterGeometry` (crop 1, tolerance 24, visibility 1.5,
  `shrunkWindowFrame`, Amberclad `isPointerOverPage`, `isPointerNearBottomBoundary`,
  `isVideoFullyVisible`, `isPointerCoveredByForeignWindow`), `DynamicTheaterTiming`
  (2 s shrink / 1 s settle deadline / 80 pt minimum / `animatesFrames`),
  `DynamicTheaterGate` (preference + steady inline + player route on top; PiP not an input),
  `DynamicTheaterWindowRecovery` (key `amberclad.dynamicTheater.pendingExpandedFrame`,
  `encode`/`decode`, `adjustedFrame` nearest-screen clamp, `snapFrame`, `isNear`,
  `launchDecision`), `DynamicTheaterTickInput`, `DynamicTheaterAction`, and the pure
  `DynamicTheaterWindowModel` state machine (dwell, settle + deadline snap, top-edge move
  tracking while shrunk, full-screen capture/restore + 1.5 s suppress, sheet/miniaturize/
  close/terminate restore, autosave detach/reattach, pin/unpin). Header carries the SwifTube
  (MIT) port notice + adaptation notes.
- **App wiring:** new `Amberclad/Playback/DynamicTheaterWindowController.swift`
  (`@MainActor @Observable`; 30 Hz `Timer` only while armed or not expanded; window/terminate
  observers; `UserDefaults.standard` recovery store; launch recovery once on window attach;
  `Log.note("dynamicTheater: phase=… window=… video=… armed=…")` only on phase change) and new
  `Amberclad/Views/Player/DynamicTheaterWindowMonitor.swift` (hit-test-nil `NSView` +
  representable; forwards the gate's `isEnabled` on the next main-runloop turn). Mounted as a
  `.background` in `PlayerStageOverlay`; `AppState` owns the controller and wires
  `presentation.onWillLeaveInline` → `prepareForLeavingInline()` (restores non-animated,
  unpins, `syncStageBoundsToWindowContent()` before morph targets are captured). Pinned inline
  height drives `PlayerPage` (top-pinned layout at the frozen pre-shrink stage height while
  shrinking/shrunk/expanding; natural top-anchored layout otherwise — the inline video sits at
  the window top per the 2026-12-27 user decision, black fill below). `PlayerPresentationController`
  gained `onWillLeaveInline` (invoked at the top of `beginMinimize()`, `toggleFullscreenStage()`
  from `.inline`, `hideImmediately()`, and a minimize `gestureBegan` from `.inline`) and
  `syncStageBoundsToWindowContent()`. Diagnostics PRESENTATION block appends one
  `dynamicTheater:` line (additive text only; `PlaybackCoordinator` session/sync/PiP logic
  untouched).
- **Adaptations / deviations from the plan sketch:**
  - `DynamicTheaterWindowModel.setArmed(_:now:windowFrame:)` takes an optional `windowFrame`
    (default `nil`, sketch-compatible) so a user move made while shrunk is folded into the
    restore/marker even when disarm lands between ticks.
  - After a shrink **settle-deadline snap** the model returns from that tick: the pure model
    has no post-`setFrame` window frame, and continuing with the pre-snap input could trip the
    video-fully-visible restore. The next 30 Hz tick observes the snapped window.
  - Both `window.minSize` and `window.contentMinSize` are saved/lowered/restored (SwiftUI's
    `.frame(minWidth:minHeight:)` + `.windowResizability(.contentMinSize)` may set either) and
    re-lowered before each frame write / tick while collapsed in case a SwiftUI root layout
    reasserts the constraint. Live behavior is verified by P30.
  - The monitor forwards `setArmed` asynchronously on the next main-runloop turn so a restore
    (unpin + window write) never mutates observed state synchronously inside `updateNSView`.
  - Frame autosave detach/reattach is a no-op when the window has no autosave name (SwiftUI
    windows typically have none); the recovery marker carries correctness.
  - XcodeGen added the two new app files only (+8 lines in `project.pbxproj`); no `project.yml`,
    entitlement, `Package.resolved`, `PresentationGate.swift`, `PlayerPresentationModel` or
    sync-code changes.
- **Flag-off inertness (P29 gate path unchanged):** `dynamicTheaterEnabled` defaults `false`;
  gate false ⇒ `setArmed(false)` on an expanded model emits no actions (no timer, no window
  frame write, no `UserDefaults` write; launch recovery only acts when the marker key exists,
  which default-off runs never write). `prepareForLeavingInline()` returns immediately while
  expanded/inert, so `PresentationGate.swift`'s minimize / full-screen-stage / stop flows
  behave identically.
- **Verifier round (2026-12-27; PASS, no Critical/Major, 3 Minors applied in-round):**
  (1) suspension ticks (hidden/sheet/missing video) and `setArmed(false, …)` now pass the
  observed window frame into the restore so a drag of the collapsed window in the <= 33 ms
  since the last tick is folded into the restore target and recovery marker (+3 tests:
  disarm-with-move, suspension-tick move, expand-requested-during-shrink);
  (2) the 24 pt bottom-edge band is documented as intentional anti-thrash (a pointer resting
  there never starts the shrink dwell while expanded; SMOKE P30 updated);
  (3) the controller's `deinit` invalidates the timer and removes all observer tokens using
  the existing `DisplayEnvironment` `nonisolated(unsafe)` token pattern.
- **Verification at close of Step 16 (code phase, 2026-12-27):** `cd Packages/AmbercladCore &&
  swift test` → **481/0** (PlaybackKit 255 = 202 + 53, SyncKit 170, PlexKit 38,
  AmbercladStore 18); `xcodegen generate` → only DynamicTheaterWindowController.swift /
  DynamicTheaterWindowMonitor.swift added to the app target; `xcodebuild -project
  Amberclad.xcodeproj -scheme Amberclad -configuration Debug -destination
  'platform=macOS,arch=arm64' build` → `** BUILD SUCCEEDED **`, zero Swift compiler warnings
  (only the benign `appintentsmetadataprocessor` note), compile actions re-run on touched
  files. **Not run:** the app was not launched; P29 was not re-run (flag-off inertness argued
  above); P30–P33 are **NOT YET RUN** (human/hardware run, drafted in SMOKE.md).

## 9. Addendum — post-Step-16 behavior changes (2026-12-27, user decisions)

Two same-day user decisions changed behavior on top of the committed Step 16;
both landed together as one uncommitted change set pending the P30–P33 hardware re-run:

- **Top-anchored inline player (user decision 2026-12-27):** `PlayerPage`'s natural inline
  layout changed from vertically centered to **top-anchored** (`.top` alignment): in a window
  taller than 16:9 the video sits flush with the window top and the black fill band is below
  it, instead of letterbox bands above and below. Only the layout alignment and doc comments
  changed; no presentation, engine or sync code was touched. This makes the Step 16 test
  fixture comment ("video flush with the window top") literally true for the app itself, and
  the shrunk frame's bottom edge = video bottom + ~0.5 pt (P30 logs) is unchanged.
- **Bottom-edge cursor gate removed (user decision 2026-12-27):** the shrunk window no longer
  re-expands when the pointer rests within 24 pt of the collapsed bottom boundary (previously
  instant when focused, 1 s dwell when unfocused — the only pointer-driven expansion while
  collapsed). A collapsed window now ignores the pointer everywhere; it re-expands only
  through the restore paths (preference off → `setArmed(false)`, leaving inline →
  `prepareForLeavingInline`, full screen / sheet attach / miniaturize / close / terminate
  window notifications) or the video-visibility guard (a cropped/scrolled-off video forces
  the expand). Everything else is untouched per the user's instruction: the 2 s shrink dwell,
  the anti-thrash dead zone, move tracking while shrunk, settle/deadline snap, recovery,
  Reduce Motion cut, PiP-stays-shrunk (OQ2), and all restore paths behave exactly as before.
  - **Dead code removed with the gate:** the shrunk-branch `guard nearBoundary` + expand-dwell
    logic in `DynamicTheaterWindowModel.tick`, the `expandEligibleSince` state and its ten
    assignment sites (eight outside the removed gate), `DynamicTheaterTiming.unfocusedExpandDelay`
    / `expandDelay(isFocused:)`, and the `DynamicTheaterTickInput.isFocused` field (existed
    solely for the removed expand delay; the controller's `NSApp.isActive && window.isKeyWindow`
    computation went with it).
    `DynamicTheaterGeometry.isPointerNearBottomBoundary` and the 24 pt tolerance **remain** —
    the band is still the deliberate expanded-state shrink dead zone (anti-thrash) and one
    input to the foreign-window coverage gate (the controller evaluates coverage when the
    pointer is over the page bands or the bottom boundary).
  - **Behavior deltas to be aware of:** (1) after a shrink, no pointer action of any kind
    restores the window — the user restores via the toggle, ⌘I sheet, ⇧⌘F/F, mini/pull, or
    relaunch; (2) the dead zone comment's oscillation rationale (band ↔ expansion trigger) is
    gone, but the dead zone itself is intentionally kept (user-tested P30 step behavior:
    resting the pointer in the bottom band while expanded does not start the shrink);
    (3) `isSuspended` semantics unchanged ("there is window state to restore" — true while
    shrunk).
  - **Tests:** `DynamicTheaterTests` 53 → **52** (removed `testFocusedExpansionIsInstantAtBottomBoundary`,
    `testUnfocusedExpansionRequiresOneSecondDwell`,
    `testUnfocusedExpansionDwellResetsWhenPointerLeaves`,
    `testForeignWindowBlocksExpansionButDesktopDoesNot`,
    `testExpandRequestedDuringShrinkAnimationWaitsForTargetThenExpands`; added
    `testShrunkWindowIgnoresPointerEverywhere`,
    `testBottomBandRemainsShrinkDeadZoneWhileExpanded`,
    `testForeignWindowCoverageAfterGateRemoval`,
    `testShrinkSettleDoesNotExpandFromBoundaryPointer`; seven expand-triggered tests re-driven
    through the video-visibility guard instead of the boundary pointer (`testUserMoveWhileShrunkOffsetsExpandedFrameAndMarker`,
    `testSetArmedFalseDuringAnimationsRestoresNonAnimated`, `testReduceMotionCutsShrinkAndExpand`,
    `testReduceMotionToggleMidAnimationLetsInFlightAnimationFinish`,
    `testInterruptedExpandAnimationSnapsAtDeadline`, `testPinIsEmittedAtShrinkAndUnpinOnlyWhenExpandedSettles`,
    `testRepeatedShrinkExpandCyclesKeepModelConsistent`)). Suite total
    **480/0** (PlaybackKit 254). Section headers synced.
  - **Docs/copy synced:** Settings → Playback toggle detail copy (no longer promises
    pointer/focus re-expansion; lists the actual restore paths), `DynamicTheaterWindowController`
    header doc, model header doc + anti-thrash comment, SMOKE P30–P33 rows rewritten for the
    new behavior (P30's earlier PASS is marked as run against the pre-change build; P31–P33
    were never fully run and all four rows must re-run against this build); SMOKE P1/P9/P10
    visual expectations updated from "centered" to top-anchored inline video (the logged
    presentation anchor rect stays vertically centered — model geometry untouched).
  - **Verifier (2026-12-27): PASS-with-findings** — no Critical/Major; 4 Minors fixed in-round
    (stale file-top adaptation comments + `bottomBoundaryExpansionTolerance` /
    `isPointerCoveredByForeignWindow` docs reworded; §9 count corrections — ten assignment
    sites, seven re-driven tests; SMOKE centered-video descriptions; P32 recovery-marker
    wording). Follow-up noted for later: `PlayerStageGeometry.inlineRect(fitting:in:)` /
    `fallbackInlineRect` still compute a vertically centered inline rect — reachable only on
    the no-anchor fallback path, deliberately out of this change's scope; revisit if that
    fallback ever becomes reachable in normal inline playback.

## 10. Addendum — Dynamic Theater aspect-ratio lock, resize protection, quit recovery (2026-12-28)

- **QuickTime-style aspect lock:** while Dynamic Theater is settled shrunk and the new
  `PlayerPreferences.aspectRatioLockEnabled` toggle (default on, persisted, chrome
  `aspectratio` button next to Playback Info) is on, `NSWindow.aspectRatio` constrains user
  frame resizes to the measured video viewport aspect. Corner drags pin the opposite corner;
  edge drags center the perpendicular axis — live-matched against QuickTime Player on
  16:9 content. Unlocked resizes are free and letterbox the video; re-locking normalizes the
  frame top-anchored. Leaving shrunk/disarming/full-screen clears the constraint.
- **Minimum + layout protection:** the shrunk window keeps the app minimum width 540 pt
  (aspect-lock height floor derives from it); height opens down to the 80 pt Dynamic Theater
  floor while unlocked. `PlayerPage` lays out naturally while settled shrunk (instead of the
  pinned pre-shrink height) with a 1 pt bottom-crop tolerance, and `PlayerPageChrome` moved
  to a RootView overlay so chrome intrinsic width never widens the stage. SwifTube's
  `NonFlippedWindowContentView`/`WindowContentViewContainer` is ported to keep the SwiftUI
  host pinned to the window content bounds; the baseline 540×360 `minSize` is seeded once per
  window after installation because reparenting clears SwiftUI's derived minimum, and
  `RootView`'s launch restore runs in an unstructured `Task` so reparenting does not cancel
  it mid-restore.
- **Resize tracking + quit recovery (SwifTube parity):** shrunk-window resizes fold the new
  width (and fixed/centered horizontal edge) into the expanded restore target while keeping
  the expanded page height; vertical recentering from aspect-locked edge drags does not move
  it. The recovery marker is written before shrink and on moves/resizes; termination/window
  close restores the expanded frame while keeping the marker; launch recovery runs once on
  window availability (deferred) and retries once on first key only if that first attempt ran
  before the window was key and the marker is still pending (SwifTube `onAppear` +
  `didBecomeKey`), clamps to the visible screen and minimum size, and clears the marker.
  Verified live: normal quit while shrunk and `kill -9` while shrunk both relaunch at the
  pre-shrink expanded height with the resized width.
- **Tests/docs:** `DynamicTheaterTests` 52 → **59** (7 added; reduced to 50 by §11),
  `PlayerPreferences` tests updated (suite total 692/0 at this addendum, reduced to 683/0
  by §11; PlaybackKit 264 → 255). Live-verified 16:9 lock grow/shrink (min 540×304),
  unlocked letterbox + re-lock normalization, toggle persistence, and quit/force-quit
  recovery; `docs/phase-5/SMOKE.md` adds P34.
- **Verification:** Debug build succeeded with zero Swift compiler warnings; core suite 692/0;
  `AMBERCLAD_PRESENTATION_GATE=1` live run ended with exact final line
  `PRESENTATION GATE PASS cycles=50 pip=5` (loads=1, samples=211, listenerClosed=true);
  independent verifier PASS with minor findings fixed (test counts 59, first-key recovery
  retry made real, dead block/comment/spec/SMOKE-order cleanups).

## 11. Addendum — immediate Dynamic Theater shrink + gesture protection (2026-12-28)

- **Immediate shrink (user decision 2026-12-28):** the 2 s shrink dwell and all
  pointer/cursor checks are removed. `DynamicTheaterGate.isArmed` now also requires
  `playbackStarted` (`PlaybackCoordinator.firstFrameReady`), so the window stays expanded
  while the player page loads and collapses on the first armed tick once the video starts;
  the collapse uses the existing shrink animation / Reduce Motion cut. Expand settle now
  ends the tick at `.expanded` (immediate re-shrink, if still armed with a visible video,
  starts on the next tick).
- **Gesture protection:** `prepareForLeavingInline` now always disarms the controller even
  when the window is expanded (previously expanded was a no-op), and restores any collapsed
  window before `onWillLeaveInline` returns. The gate stays disarmed during the
  pull-to-minimize/slide-down gesture (`tracking`/`settling`/`mini` presentation phases) and
  through the mini-player animation; it re-arms only after the surface settles back to
  steady inline, so Dynamic Theater cannot resize the window mid-gesture or mid-animation.
- **Dead code removed:** `DynamicTheaterTiming.shrinkDelay`, `DynamicTheaterGeometry`
  pointer helpers (`isPointerOverPage`, `isPointerNearBottomBoundary`,
  `isPointerCoveredByForeignWindow`, `OnScreenWindow`, `bottomBoundaryExpansionTolerance`),
  `DynamicTheaterTickInput.pointer`/`pointerCoveredByForeignWindow`, the controller's
  foreign-window/coverage tracking, and the model's `shrinkEligibleSince`/dwell branches.
  `DynamicTheaterTests` 59 → **50** (nine pointer/dwell tests removed; immediate-shrink,
  gate-before-playback and settled-expand assertions updated). Suite total **683/0**
  (PlaybackKit 255). Settings Dynamic Theater copy and README updated. Verifier PASS
  (minors fixed: monitor re-arm checks controller state + async re-arm fallback in
  `prepareForLeavingInline`; SMOKE intro/pointer wording; comment cleanup); Debug build zero
  Swift warnings; fresh `AMBERCLAD_PRESENTATION_GATE=1` run ended with exact
  `PRESENTATION GATE PASS cycles=50 pip=5`.
