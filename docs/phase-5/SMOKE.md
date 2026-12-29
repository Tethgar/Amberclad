# Phase 5 SMOKE — presentation & player polish (live, human-run)

**Scope so far:** P0 gates + P1–P4 (Wave B Steps 6–7: engine-host bridge + window-level stage
cut-over with Back-minimize), P5–P14 (Steps 8–9: mini/pull/restore, full-screen stage, version
menu), P15 (Step 10: subtitle overlay + track menu — pending fixture clips), P16–P18
(Step 11: skip pills, undo, Next Episode — pending Plex Pass + live markers), P19 (Step 12
slimmed Up Next: ended-card Next Episode + `N` key; no rail per Q13 — **PASS 2026-12-26**),
P22–P25 (Step 13: scrubber v2, hoisted keyboard, menus, reduce-motion live toggle — **PASS
2026-12-26**). Step 14 appends P26–P28 (advisories/Playback Info — pending a conditional
hardware run); **Step 15 appends P29 (50-cycle presentation gate — RAN 2026-12-26: FAIL
`criterion=pip-stop` on a start→stop race, fixed app-side; re-run **PASSED** `cycles=50
pip=5`), the H1–H18 × presentation matrix
(pending fixtures/display), the S1/S2/S14 presentation spot checks (S1/S2 PASS 2026-12-26;
S14 pending a multi-version item), and the ep 1142 pre-state/restore protocol** (no theater
mode anywhere: Q14; the full-screen surface is the in-window **full-screen stage**, ⇧⌘F).
**Step 16 (P1 optional) appends P30–P33 (Dynamic Theater, flag-gated default off — NOT YET
RUN, human/hardware run).**

Rules carried from Phase 2/4:

- The app plays through the persistent AetherEngine host; **no route change may ever reload the
  surface** (no black flash, no new `load` event, no duplicate sync session).
- Tokens never appear in logs/diagnostics (`X-Plex-Token` header-only rule).
- Ep 1142 ("The Crossing", canonical shape) pre-state/restore uses
  `python3 docs/phase-2/scripts/smoke-watch-state.py preflight|show 1142` (same as Phase 4 §0.2).

## P0. Build + unit gates + launch

```sh
cd <repo>/Packages/AmbercladCore && swift test   # all green (0 failures; per-bundle counts in the step records)
cd <repo>
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build                                # zero warnings
```

Launch with captured stdout/stderr (keep a terminal open):

```sh
APP=~/Library/Developer/Xcode/DerivedData/Amberclad-*/Build/Products/Debug/Amberclad.app
LOG=$TMPDIR/amberclad/amberclad-stdout.log
ERR=$TMPDIR/amberclad/amberclad-stderr.log
pkill -9 -x Amberclad 2>/dev/null
open -n $APP --stdout "$LOG" --stderr "$ERR"
```

Launch log should show `sync: store ready` → hint stream/activation lines and `remote=push`
within ~5 s (Phase 4 behavior unchanged). stderr empty.

## P1. Inline playback renders under chrome (stage cut-over)

1. Open any detail page → **Play/Resume**.
2. Log: `presentation: phase=awaitingAnchor(inline)` then `phase=inline` with the 16:9 rect
   (e.g. 1247×811 window → `w≈1247 h≈701`; the anchor rect stays vertically centered — the
   visible inline layout is top-anchored with a black band below per the 2026-12-27 decision).
3. **Visual:** video fills exactly the old placeholder area; **top bar and the glass controls
   capsule render fully above the video**; loading cover is black with spinner and disappears
   after the first frame; corners rounded (14 pt); drop shadow visible.
4. H1–H3 spot check unchanged from Phase 2 (play/pause, seek, info) — chrome still works.

## P2. Back while playing → mini (no reload, session continues)

1. While playing inline, press **Back** (chevron) or **⌘[**.
2. Log: `settling(minimize, committed: true)` → `mini` with bottom-trailing rect
   (360×202.5 at 18 pt inset); route returns to the detail/library page underneath.
3. **Visual:** mini player bottom-trailing with shadow; page interactions work around it.
4. **Sync/no-reload assertions (the important ones):**
   - engine events keep flowing (no `load` line for the same item);
   - Playback Info (⌘I) shows `sessionActive` true and the PRESENTATION block (`phase=mini`);
   - heartbeat/watch-state progress continues (Sync card counts or timeline rows keep advancing;
     no extra `started`/`scrobble` burst);
   - `swift`-side: no new sync session for the same key.
5. **Restore:** click the mini video → log `awaitingAnchor(inline)` (rect stays mini during the
   wait — no chrome pop) → `settling(restore, committed: true)` → `inline`; route pushes the
   player again; **no reload, no new sync session**.

## P3. Stop & Back still stops + flushes

1. From inline: **More → Stop & Back** (or **⌘.**). Log: `hidden` + route pops.
2. From mini: Stop & Back → `closing` → `hidden`.
3. Sync: the final `stopped` report is still flushed (Phase 2/4 behavior; check Sync card or
   server watch state via `smoke-watch-state.py show 1142` when using that item).
4. Back from the **ended** or **failure** card stops + pops (no minimize for dead sessions).

## P4. Idempotent re-play, resize, reduce motion, PiP restore

1. **Re-play same item while mini** (Detail → Resume): route restores only — no reload, no new
   session. **Different item:** route pushes, surface morphs mini→inline, new session loads with
   the black cover (one `load`).
2. **From Beginning** always restarts (idempotency deliberately does not cover it).
3. **Resize** the window inline and while mini: stage follows the anchor immediately (no visible
   1-frame lag/desync); mini stays bottom-trailing.
4. **Reduce Motion ON** → Back jumps straight to mini (no `settling` lines logged).
5. **PiP restore while docked:** start PiP → Back (mini) → restore from PiP → route returns to
   the player and the surface restores inline.
6. **PlaybackGate** (`AMBERCLAD_PLAYBACK_GATE=1` DEBUG launch) still passes (unchanged path).
7. **Diagnostics:** ⌘I → PRESENTATION block lists phase, surface rect, EDR headroom,
   eligibleForHDRPlayback, low power, PiP, subtitle track, advisories, recent events — **no
   tokens/headers anywhere in the log** (`grep -i "token" "$LOG"` empty).

## P5. Pull-to-minimize (Wave B Step 8) — VERIFIED LIVE 2026-12-26 (hardware)

**User hardware check: PASS** — a real trackpad pull commits to mini with the
player route intact. Re-confirmed on the Q13 build 2026-12-26 15:48:58
(`tracking(minimize, pull)` → `settling(minimize, committed: true)` → `mini`;
an under-threshold pull at 15:48:52 bounced `committed: false` → `inline`).
Synthetic-input findings below retained for context.

Synthetic wheel events cannot commit a pull: AppKit delivers injected wheel
events at ~2 Hz and never synthesizes precise (trackpad) deltas, while the
discrete-wheel gate ends via its 400 ms settle timer between notches. Verified
live instead: gesture **starts** (`tracking(minimize, pull)`) from real wheel
input, and an under-threshold release **bounces** (`settling(minimize,
committed: false)` → `inline`, page chrome returns). The commit path is covered
by the four model-driven `ScrollGestureGatesTests` sequences.

**Hardware check (human, ~10 s):** on the player page, pull content down at the
top (trackpad two-finger swipe down, or mouse wheel up) and hold past ~half the
surface height. Expect the surface to shrink 1:1 under the pointer, page chrome
fading over the first ~20%, then on release `tracking(minimize, pull)` →
`settling(minimize, committed: true)` → `mini` **with the previous route
beneath the mini (the detail page — Q16 pops the player route on commit, same
as Back; no scroll jump)**. A short pull or a horizontal swipe mid-gesture
bounces back; scrolling past top mid-gesture cancels.

## P6. Mini chrome (Wave B Step 8) — VERIFIED LIVE 2026-12-26

- Hover reveal: expand circle + ✕ + bottom glass capsule (play/pause, title,
  elapsed/total) fade in over the live video; thin amber progress line always
  visible; "Pause (Space)" hover tag on the body button.
- Body click toggles play/pause (icon flips; capsule stays visible while
  paused). ✓
- Progress-line click seeks (clicked at ~97% → 54:07/55:48). ✓
- ✕ → `closing` → `hidden` + final sync row enqueued and confirmed
  (pending 1→0); the page underneath is **not** navigated. ✓
- Expand circle → `awaitingAnchor(inline)` (mini rect held) →
  `settling(restore, committed: true)` → `inline`; route pushed back, single
  session (no reload). ✓
- Back/⌘[ on an **ended** session stops instead of minimizing
  (`settling` absent, `hidden` directly). ✓ (P3.4 re-confirmed live.)

## P7. Scroll-down restore (Wave B Step 8) — VERIFIED LIVE 2026-12-26 (hardware)

**User hardware check: PASS** — scrolling down over the docked mini commits the
restore back to the inline player route. Synthetic-input findings below retained
for context.

Same synthetic limitation as P5 (the restore gate also ends via the 400 ms
settle timer on the discrete path). Covered by model-driven tests
(`tracking(restore, miniScroll)` → `awaitingAnchor` → `settling(restore)` →
`inline`, plus the abort bounce).

**Hardware check (human, ~10 s):** with the mini docked, put the pointer over
the mini and scroll **down**. Expect a growing peek (`tracking(restore,
miniScroll)`), then on release past commit `awaitingAnchor(inline)` (route
pushed if you navigated away) → `settling(restore, committed: true)` →
`inline`. Short/reverse/horizontal scrolls bounce back to mini; momentum after
release must not scroll the page beneath.

## P8. Reduce motion, HDR continuity, docked cards (Wave B Step 8)

- **m6 docked cards: VERIFIED LIVE 2026-12-26.** An episode that ends while
  docked in mini renders the "Finished" card (Play Again / Back) scaled inside
  the mini rect with the expand + ✕ circles overlaid; the card's Back stops +
  hides **without** popping the page underneath, and the completion reached the
  server (detail page showed "Resume from this Mac"). ✓
- **Reduce motion (hardware/human):** System Settings → Accessibility →
  Display → Reduce Motion ON, then Back/⌘[ cuts straight to mini (no
  `settling` lines) and pull/scroll tracking still follows the pointer 1:1 with
  release cutting instantly.
- **HDR continuity (hardware/human, with a DV/HDR clip):** through
  pull/Back/expand/scroll-restore the format badges and `videoFormat` stay
  stable (single engine surface; no detach/reload). Failure-while-docked shows
  the failure card in the mini rect the same way the ended card does.

## P9–P14. Wave B Step 9 — full-screen stage, chrome auto-hide, version switch

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P9** Full-screen stage toggles + Esc cascade + route semantics | 1. Play inline, press **⇧⌘F** (or View → Full-screen Stage). 2. Press **⇧⌘F** again (exits to inline). 3. Press **⇧⌘F**, then **Esc** (exits stage full-screen to inline). 4. In stage full-screen press **Back / ⌘[**. 5. With native window full screen on (**F**) + stage full screen on, press **Esc** twice. 6. Resize the window in the full-screen stage (and inline). | `presentation: phase=settling(fullscreen, committed: true)` → `phase=fullscreen`; exit from full-screen → `phase=awaitingAnchor(inline)` → `phase=settling(fullscreen, committed: true)` → `phase=inline`. Back/⌘[ from full-screen → `settling(minimize, committed: true)` → `mini` (no `hidden`, no `stopped`). Esc cascade: in full-screen exits the stage to inline (`awaitingAnchor(inline)` → `settling(fullscreen, committed: true)` → `inline`); otherwise Esc runs native full-screen exit or Back/minimize. **No** `load[`, `started`, `stopped`, or extra sync lines from any toggle; route stack unchanged while toggling. | During playback the player page shows **video + chrome only** (Q13): no title/badges block, no Details / Chapters & Markers / Up Next placeholder sections, and no right column; episode info stays on the pre-play detail page. Inline = top-anchored 16:9 fitted video spanning the full window width (no side inset, user decision 2026-12-26; top-anchored with a black band below per user decision 2026-12-27) over pure black with the top bar + controls capsule. Full-screen stage fills the window edge-to-edge with zero corners over a **solid dark (pure black) backdrop**; the inline page chrome fades out while the overlay full-screen chrome (top bar + controls capsule) fades in; **⇧⌘F**/**Esc** exit returns the surface to the top-anchored inline 16:9 video (no left-column placeholder; Q14 removed the windowed theater mode). Back from full-screen docks the mini in the bottom-trailing corner and pops to the page underneath. Resize in full-screen keeps the stage filling the window; inline stays fitted to the page width. |
| **P10** Solid dark backdrop in the full-screen stage (Q13/Q14) | 1. Play inline and confirm the page around the top-anchored 16:9 video (black band below) is pure black. 2. Press **⇧⌘F** to enter the full-screen stage and confirm the area around the video is a solid dark backdrop (no page content, no placeholder sections). 3. Exit (**⇧⌘F** / **Esc**) back to inline. 4. Open the chrome **More** menu. | Only `presentation:` phase lines; no sync/load lines from toggling. | The full-screen stage renders the video over a **solid dark backdrop** (pure black; the backdrop layer sits below the stage host so it **never covers the video pixels**). The More menu contains only **Copy Diagnostics** and **Stop & Back** — there is no dimming toggle (Q12 struck); no dimming/material ever overlaps the video. Back to inline, the page is again pure black around the top-anchored 16:9 video. |
| **P11** Full-screen stage chrome auto-hide | 1. Enter the full-screen stage while playing. Wait ~3 s without moving pointer/typing/scrolling (`PlayerPreferences.autoHideChromeDelay`). 2. Move the pointer (or press a key / scroll) over the stage. 3. Open the **Version / Audio / Subtitles / More** menu or Playback Info (⌘I) and hold it open. 4. Drag the scrub bar and hold; release. 5. Pause, and also let it buffer. 6. Click the video area while chrome is hidden. | `presentation: phase=fullscreen` once; no sync/session lines caused by showing/hiding chrome (`NSMenu didBegin/didEndTracking` are AppKit notifications, not app logs). | Chrome (top bar + controls capsule) is visible on entry, fades out after the idle delay while playing, and fades back in on pointer/keyboard/scroll activity. It stays visible while a menu or the Playback Info sheet is open, while the scrub bar is held/dragged, and whenever paused/buffering. Hidden chrome is not hit-testable (no dead clicks); inline page chrome follows the same shared rule. |
| **P12** HDR/DV continuity in the full-screen stage (H3/H5/H6/H8/H9/H10) | For each available fixture — **H3** Ray Gunn HDR10 4K MKV, **H5/H6** Dolby Vision P7/P8.1 (as available per the H-matrix), **H8** HDR10 MKV + TrueHD/PGS, **H9/H10** DV/Atmos — play inline, record `format=` and Playback Info `videoFormat`/EDR headroom, then toggle **⇧⌘F** → exit back to inline. Pause/seek/scrub in the full-screen stage (P11 chrome). | Exactly one `firstFrame=true` and one `format=<value>` for the session; **no second `load[0]` / no reload line** and no new sync session across ⇧⌘F/Esc; `videoFormat` stays constant; diagnostics PRESENTATION block shows the same `format` with rect/phase following the presentation. Watch-state heartbeat/progress continues. | No black flash or EDR/HDR drop on any toggle; badges (resolution/HDR/DV/audio) stay truthful and unchanged; subtitle/audio overlays remain SDR UI above the same persistent surface; the full-screen solid dark backdrop never sits over the video; external-display HDR10 tone-mapping caveat recorded as in the Phase 2 matrix. |
| **P13** Version switch preserves session/playhead (inline + full-screen stage + mini; H14 re-run) | Pre-state a multi-version movie (**H14** fixture; note `viewCount`/`lastViewedAt`). 1. Start version A, let it play several seconds (or resume to a known position ≥ 20 s) and note elapsed. 2. Open **Version menu** (slider icon in the controls capsule; inline chrome and full-screen stage chrome) — active row has checkmark, every media/part is listed with resolution/codec/range/container/bitrate. 3. Select version B: expect same session + continuous elapsed around the preserved position. 4. Repeat while in the **full-screen stage** (overlay chrome) and while **docked in mini** using the version menu in the mini capsule. 5. If a failing version is available, dock mini and use the failure card's **Switch Version / Lower Quality**. 6. Check switch gating while a doomed/HLS candidate exists (`canSwitchVersion`/`canLowerQuality` rows appear). | One `started` for the session; `version switch media=<n> part=<p> at=<preserved>` then `load[0] ... start=<preserved>`; **no** extra `started`, **no** `stopped`, **no** `scrobble`, and **no** timeline/progress/sync event at position 0 during the switch; elapsed resumes at the preserved offset; switch between media versions logs a new `load` (same session) and no new sync session. Failure-card `Switch Version`/`Lower Quality` uses the same guarded path (no zero report). | Checkmark moves to the selected version; badges/videoFormat update truthfully (e.g. DV → HDR10/SDR version); playback resumes near the same timestamp (no jump to 0), mini/full-screen stage state (dock, stage-full-screen) is unchanged by the switch, no flash of the page beneath, and the H14 labels/no-duplicate-scrobble expectations hold. |
| **P14** H14/H15 re-run (multi-version pick + DV/HDR version edge) | Re-run **H14** (T13 multi-version movie: on XDR the DV version is chosen when original-playable; on SDR the equivalent SDR version is preferred; manual pick wins; reload preserves session/playhead/no duplicate scrobble; labels update) and **H15** (Dolby Vision + quality cap/relay: Plex video transcode is refused with explanation; an SDR version plays and is labeled; original buffers/warns). Manually pick each version from the Version menu (P13 path) inline, in the full-screen stage, and in mini; check Playback Info after each. | H14: one logical session, version switch logs `version switch` + `load[0] ... start=<preserved>`, no duplicate `started`/`stopped`/scrobble, format/badge lines update. H15: no transcode start request for DV (`decision` never selects/transcodes DV; `format=dolbyVision` or explicit blocked explanation), SDR version plays with `format=sdr`/labelled SDR. No token in any log line (`grep -i token "$LOG"` empty). | H14: DV-labeled version on XDR, SDR-preferred on SDR, manual pick wins and stays selected across full-screen stage / mini; labels in top bar/badges/Playback Info match the active version. H15: explicit refusal/block message instead of a DV transcode; choosing the SDR version plays with honest SDR badges; no bad-color or mislabeled stream. |

## P9–P14 live results — 2026-12-26 (synthetic input + screenshots, Q16 build)

Run against the Q16 build with Horizon (Star Trek: Enterprise S2 E20, SDR
direct-play) playing inline; evidence screenshots in a temp directory
(`smoke-p9-*`, `smoke-p10-*`, `smoke-p11-*`, `smoke-13-*`, `smoke-14-*`).

- **P9 VERIFIED (synthetic + screenshots).** ⇧⌘F enter/exit
  (`settling(fullscreen, committed: true)` → `fullscreen` → exit
  `awaitingAnchor(inline)` → `settling` → `inline`); Esc from stage-full-screen
  exits the stage to inline; **⌘[ from stage-full-screen docks mini**
  (`settling(minimize, committed: true)` → `mini`, no `hidden`/`stopped`);
  native window full screen (F) + stage full screen then **Esc twice** =
  stage exits to inline first, second Esc exits native full screen with the
  route intact; window resize while in the stage (800×600 → 972×750) keeps the
  stage filling the window, inline re-fits to page width (full-width 16:9,
  `y=101.5 h=547` in a 750 pt window). **No `load[`, `started`, `stopped` or
  extra sync lines from any toggle**; route stack unchanged. Q13 visuals
  confirmed in every screenshot: video + chrome only, no title/badges block
  under the video, no placeholders, no right column; Q15 full-width inline
  video over pure black.
- **P10 PARTIAL.** Solid dark backdrop verified visually (stage and inline:
  pure black around the fitted video; backdrop layer never over the video).
  More-menu contents verified **in code** (`PlayerChrome.swift`: Copy
  Diagnostics / divider / Stop & Back; no dimming toggle). Opening the menu
  live was not exercised: a synthetic mouse down+up at the button opens the
  NSMenu on down and closes it on up at the same point, and single down/up
  events otherwise miss the 28 pt icon — synthetic-input limitation, same
  family as the P5 wheel pacing. **Hardware check pending** (open More, read
  the two items, confirm chrome stays pinned while tracking).
- **P11 VERIFIED with noted limits.** Chrome fades out after the idle delay
  **while playing** (capsule gone ~3–4 s after last activity, video keeps
  running); a keyDown wakes it; **paused chrome stays pinned** (capsule visible
  4 s+ idle while paused); a click in the hidden-chrome zone wakes the chrome
  **without** pausing or dead-clicking (playback continued, icon stayed
  pause). Synthetic `mouseMoved` does not reach the local activity monitor in
  this harness (pointer wake therefore unexercised here; hover-reveal wake was
  hardware-verified in P6). Menu-open / scrub-hold / buffering pins are
  covered by the unit-tested `PlayerChromeVisibilityPolicy`; hardware spot
  check pending.
- **P12 PARTIAL (SDR only).** SDR continuity held across every toggle: badges
  (`SDR / Direct Play · Original / Opus bridged`) and format stable, single
  session, no reload line, watch-state flushes continued. The DV/HDR fixture
  rows (H3/H5/H6/H8/H9/H10) need the hardware session → **Q8**.
- **P13/P14 DEFERRED to Q8.** Both need a genuinely multi-version item;
  Horizon exposes the version/quality menu icon but version count unconfirmed.
  Session to pick versions inline / in stage / in mini and re-run H14/H15.
- **Extra live coverage this run:** ended card after a natural end (also after
  scrub-to-99%) renders over the black page with chrome hidden; **Play Again
  restarts from 0:00** (an initial "no-op" was traced to a mis-measured click
  18 pt above the button — AX frame `(1143.5,456,115.5,33)`; **not an app
  bug**); card **Back** stops + pops + flushes (`pending=0` confirmed, route
  returns to detail); scrub-bar click seeks to the clicked fraction; the ended
  card's buttons hit-test correctly at their AX frames.
- **Synthetic-input notes for future runs:** `screencapture -R` + `sips -Z`
  eyeball coordinate math is ±20 pt — prefer AX frames (`axfind.swift`) or
  region-relative measurement for button targets; down+up at one point toggles
  NSMenus closed; CG wheel cannot commit gestures (P5); CG `mouseMoved` does
  not feed local NSEvent monitors.

## P15. Subtitle overlay + track menu (Wave C Step 10) — human/hardware-run

**Status: NOT YET RUN** — needs subtitled MKV clips (T02/T08–T10 per
`docs/phase-0/fixture-manifest.md`); deferred to the Q8 hardware session. Code + unit
coverage: `SubtitleOverlayMappingTests` / `SubtitleOverlayTests` /
`SubtitleTrackListingTests`, `swift test` + `xcodebuild` green.

**Keyboard deviation:** `A` cannot open a SwiftUI `Menu` programmatically, so `A` cycles audio
tracks first → … → last → first (the same tracks the Audio menu lists; no "off"). `C` cycles
subtitles Off → tracks in listing order → Off.

**Honest mode labels:** each subtitle row (and the Playback Info `subtitleTrack` line) ends
with its delivery mode: **Engine native** (backend-rendered legible rendition — the overlay is
gated off so no parallel copy is drawn), **Overlay** (Amberclad draws decoded cues), or
**Burn-in**. `Burn-in` is shown only for an explicit burn-in signal; none exists today (the
planner requests a WebVTT subtitle profile and never `subtitles=burn`; no
plan/decision/engine-mirror field reports burn-in), so rows are `Engine native` or `Overlay`
and the menu never claims burn-in on a guess. Amberclad never requests subtitle burn-in.

**Placement approximation:** the overlay uses a two-fraction placement model — the cue point
named by `\an`/`\pos` is placed at the same fraction of the cue as of the hero, so a `\pos`
combined with an `\an` whose anchor differs from the `\pos` side can be off by up to half the
cue extent on that axis (documented on `SubtitlePlacement`). Bottom-row anchors (`\an1..3`,
`\pos` at the bottom edge) sit `bottomInset` above the hero bottom, like the no-placement
default. If the hardware review flags `\pos` fidelity, extend `SubtitlePlacement` with an
explicit anchor-mode field before judging P15 visuals.

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P15** Subtitle overlay + track menu + settings rows | 1. Play an MKV clip with an SRT track (T02/T08–T10); open the **Subtitles** menu (captions icon) — every row ends with its mode label (`Overlay`, or `Engine native` for a natively rendered rendition); pick the track. 2. Play an ASS clip (styled rich runs, `\an`/`\pos` placement) and a PGS clip (bitmap). 3. Pause, seek ±10 s, and scrub across cue boundaries. 4. Press **C** repeatedly; press **A** repeatedly. 5. Settings → Playback: drag **Subtitle size** (50–250%) and **Subtitle background** (0–100%); relaunch the app. 6. Start PiP (⇧⌘P) with subtitles on; restore. 7. Enter the full-screen stage (⇧⌘F) and Back/minimize (⌘[) with subtitles on. 8. With **Allow Plex HLS conversion** on, play through the Plex HLS route with a legible WebVTT subtitle rendition. 9. ⌘I Playback Info. | No `load[`, `started`, `stopped`, `scrobble`, timeline or heartbeat lines from any subtitle action (track pick, Off, C/A cycling, slider changes) — cues stay presentation-only. `PRESENTATION subtitleTrack:` shows `off` or `<id> — <label> · <mode>` and matches the menu checkmark. No new session or reload on any step. | Overlay draws over the video inside the hero rect only and tracks the surface through resize, pause/seek and the full-screen stage; **no overlay in mini/hidden/PiP**. SRT text renders with a plain black opacity pill + text shadow — **never material/blur and never a dim, tint or tone-map of the video**. ASS rich runs keep bold/italic and normalized placement (bottom-centre default; `\an`/`\pos` override; off-frame anchors clamp to the visible edge); forced cues render bold in the accent colour. PGS bitmaps land at their normalized rect (degraded fallback: bottom-centre fit). Timing follows the engine clock through pause/seek/scrub. **C**: Off → each track → Off. **A**: cycles audio tracks with wrap-around. Settings sliders resize the overlay / change pill opacity live and persist across launch. PiP shows engine-native captions only (no parallel overlay). The Plex HLS legible rendition is labelled **Engine native** and the overlay stays hidden (no double captions). |

## P16–P18. Wave C Step 11 — skip pills, undo, Next Episode

**Status: NOT YET RUN** — human/live run required against items with Plex intro/credits markers
(ep 1142 "The Crossing", `docs/phase-0/fixtures/episode-crossing.json`: intro 60,414–145,183 ms,
credits 2,518,251–2,573,613 ms of a 2,573,613 ms item — lead-verified against the fixture
2026-12-26; confirm the live server returns the same `Marker[]`) and
a **Plex Pass** account (`roles` includes `plexpass`). Non-Pass / unknown accounts are covered
by the honest-gating row below. Code + unit coverage: `SkipSessionTests` (decision, availability,
auto once/no-loop, undo once, banner once-per-marker/expiry, throttle gate, pill mapping, overlay
visibility), `SkipPolicyTests`, `UpNextTests.testNextSeasonSelection`, PlexKit
`testAccountPlexPassCapabilityIsOptionalAndHonest`; `swift test` + `xcodebuild` green.

**Implementation notes (for the runner):**

- **Pill placement:** glass pill (`VideoOverlayButtonStyle` capsule, same white glass as the
  player chrome) bottom-trailing **inside the hero rect**, 22 pt inset; undo banner bottom-leading
  inside the hero rect, 22 pt inset. Both are stage-overlay UI over the persistent video surface
  (never material over the video outside the capsule), shown only while the surface is settled
  inline or in the full-screen stage (`SkipOverlayVisibility`); hidden in mini, PiP, during
  morphs/awaiting-anchor and under ended/failure/loading cards. The pill stays visible while
  chrome auto-hides.
- **Decisions** derive from `PlaybackMarkers.activeMarker(atMs:)` + `SkipDecider` on throttled
  engine clock ticks (200 ms; window entry/exit evaluates immediately) and immediately on seeks,
  policy changes and Up Next resolution. `Ask` = pill only; `Auto` = seek once, no pill.
- **Plex Pass gate (Q5, resolved source):** `PlexAccount.plexPass` is parsed from the sign-in
  account payload (`roles` contains `plexpass`, else `subscription.active`; `nil` = unknown).
  Only `true` enables skipping; unknown/false → `SkipAvailability.passRequired`, no pills, no
  auto-skip, and the Settings → Playback note explains why (there is no Chapters/markers surface
  after Q13). Markers absent / only `.other` → `noMarkers` (silent).
- **Shift+S** skips the active intro/credits marker (ordinary seek to marker end; honors `.off`
  and availability). Credits + `Ask + Next` + resolved `upNext` shows **Next Episode** instead of
  **Skip Credits**; `Shift+S` still skips the marker itself.
- **Skip seeks** call the existing `seek(to:)` only — no direct sync-scrobble/complete call, no
  queue write. The only timeline rows around a skip are the normal `seeked`/progress rows.
- **Log lines:** `skip: session markers=N availability=… introPolicy=… creditsPolicy=… canSkip=…`
  on each session; `skip: upNext ratingKey=…` / `skip: upNext none`; `skip: pill title="…" kind=…
  startMs=… endMs=… atMs=…`; `skip: clear`; `skip: manual kind=… fromMs=… targetMs=…`;
  `skip: auto kind=… fromMs=… targetMs=…`; `skip: undo toMs=…`; `skip: nextEpisode ratingKey=…
  from=…`. No tokens in any line (`grep -i token "$LOG"` empty).

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P16** Skip pills only inside markers; Ask vs Auto; auto skips once (no seek loop) | Settings → Playback: **Skip intro = Ask**, **Skip credits = Ask**. Play ep 1142 (Plex Pass account; `skip: session … canSkip=true`). 1. Scrub just before 60.4 s and let it play in. 2. Let the playhead pass 145.2 s. 3. Open Playback Info (⌘I). 4. Settings: set **Skip intro = Auto**, resume and seek just before 60.4 s. Let it play through; watch 2–3 s after the seek. 5. Seek back into the intro window (same session) while Auto is still set. 6. Press **⇧S** inside the intro window (Ask or Auto). 7. Scrub into the credits window (~2519 s) with Ask; also try **Skip credits = Off** and **Skip intro = Off**. 8. With a non-Pass or unknown-capability account (or before sign-in completes), play the same item. 9. Smoke with a movie/clip with no markers. | `skip: pill title="Skip Intro" kind=intro startMs=60414 endMs=145183 atMs=…` on entry; `skip: clear` on leaving the window. Auto: one `skip: auto kind=intro fromMs=… targetMs=145183` then `skip: clear`, **no second `auto` line** for that marker (no loop). Ask pill outside marker: none. Credits Ask: `skip: pill title="Skip Credits"`. Off: no pill logs. Non-Pass/unknown: `skip: session … availability=passRequired canSkip=false` and no pill/auto lines. No markers: `skip: session markers=0 availability=noMarkers`. **No `scrobble`, `started`, `stopped`, or `ended` line caused by a skip alone** — only normal timeline/progress rows (`seeked`) as for any seek. Playback Info `PRESENTATION skip:` line shows availability/canSkip/markers/decision/upNext/policies and matches the on-screen pill. | Glass pill bottom-trailing inside the hero rect (22 pt inset) only while the intro/credits window contains the playhead; it disappears at the marker end. Inline and full-screen stage (⇧⌘F) both show it at the hero rect; Back/mini (⌘[) hides it; PiP hides it. Ask: clicking **Skip Intro** seeks to 145.2 s and playback continues (no completion card). Auto: the seek happens by itself exactly once (~within 200 ms of entering the window) and stays at the marker end — **never bounces or loops**, even with Shift+S/seek back inside. ⇧S from inside a marker performs the same skip. Credits Off / intro Off = no pill. Non-Pass/unknown: no pill, no dead control; Settings shows the explanatory note. Movie/no-marker item stays silent. |
| **P17** Undo restores prior position; auto no-loop; banner once per marker; auto-dismiss | 1. Auto policy: let the auto-skip fire, then click **Undo** in the `Skipped intro · Undo` banner within ~6 s. 2. Watch the playhead and wait ~2 s (auto must not re-skip). 3. Repeat with Ask: click **Skip Intro**, then **Undo**. 4. Skip the marker again after undo (same session): banner must **not** reappear. 5. Trigger a skip and do not click Undo; wait ≥ 6 s. 6. Seek into credits, skip, then Undo. 7. Toggle Skip intro Auto ↔ Ask/Off while inside the intro window. | On skip: banner armed; on click: `skip: undo toMs=<pre-skip ms>` followed by a normal seek to that position. At least one engine tick inside the intro window after Undo shows **no** new `skip: auto` (marker stayed recorded → no loop). Second skip of the same marker: `skip: manual/auto …` but **no** new banner. After 6 s the banner disappears (no undo seek). Credits skip/undo uses `Skipped credits` and the same `skip: undo toMs=…` line. Policy toggle logs a new `skip: pill`/`skip: clear` immediately. **No sync rows beyond the normal seek** (no started/stopped/scrobble from undo). | Banner `Skipped intro · Undo` (bottom-leading inside hero rect, glass capsule) appears after auto or manual skip; **Undo** is clickable in both inline and full-screen stage. Undo seek lands at the pre-skip playhead (the position just before the skip, e.g. ~60.5 s for an auto skip at window entry) and playback continues from there. Under Auto the playhead stays back inside the marker without being re-skipped (no loop). After the first undo the banner does not return for that marker in the same session, even if skipped again. Without undo the banner fades after ~6 s. New episode/session resets once-per-marker state. |
| **P18** Credits Ask+Next → Next Episode launches the next session (one stopped + one started; S14 re-check) | 1. With `skip: upNext ratingKey=<next>` shown for ep 1142 and **Skip credits = Ask + Next**, seek into the credits window (~2519 s). 2. Click **Next Episode** (or note the pill title). 3. Watch the route, loading cover, and Playback Info/Sync. 4. Repeat with **Skip credits = Ask** → pill must read **Skip Credits** and seek to the credits end. 5. Repeat on the last episode of a season, then a season-boundary episode, then the last episode of the show / a movie. 6. Run `smoke-watch-state.py show 1142` (or Sync card) to confirm watch state for the finished episode. | `skip: pill title="Next Episode" … next=<ratingKey>` while the credits marker is active and `upNext != nil`; click logs `skip: nextEpisode ratingKey=<next> from=1142`, then the new session's normal `load`/`started` lines. Sync: **one final `stopped` for 1142** (via the existing replacement path) and **one `started` for the next episode** — no duplicate session, no zero-position report, no extra stop; a normal `scrobble` for the finished episode only from its real completion/credits policy (never from the skip seek itself). Ask: `skip: pill title="Skip Credits"` (no Next Episode). Season boundary: next is next season's first episode; last episode/movie: `skip: upNext none` → `Skip Credits` fallback. No token anywhere in logs. | Credits window: pill reads **Next Episode** (play icon) instead of Skip Credits when a next episode resolved; otherwise **Skip Credits**. Clicking Next Episode keeps the player route inline (no route stacking), shows the normal loading cover, and starts the next episode in the same persistent surface — one brief transition, no duplicate stopped/started, no route bounce to detail. Audio/subtitles/track menus follow the new session; the finished episode's watch state reads watched on the detail page. Back still docks mini, Stop & Back still stops+flushes. |

**Skip overlay placement addendum (2026-12-29):** The pill and undo banner are
still video-anchored inside the hero rect, but their lower edge is clamped above
the bottom chrome's scrub rail (rail top + 12pt via `PlayerChromeMetrics`) in
full-width and full-screen layouts; tall letterboxed windows keep the 22pt hero
inset. Chrome's hit shape ends at the rail top, so skip controls stay clickable
even while chrome is visible. This supersedes the older 22pt bottom-inset
wording above.

**Honest-gating note (P16.8):** the account payload is the only confirmed Plex Pass source in
this codebase (`roles: ["plexpass"]`, live-verified in Phase 0; `subscription.active` fallback).
If a Home/managed profile or future account payload omits both, `plexPass` is `nil` → skips stay
off with the Settings note (no dead buttons). Wire a richer features source when one is confirmed.

## P19. Slimmed Up Next — ended-card "Next Episode" + `N` key (Wave C Step 12; Q13)

**Status: PASS — VERIFIED LIVE 2026-12-26** (hybrid Q8 session, user-confirmed). Ran against the
live Enterprise show data (ep 1142 "The Crossing" = S2 E18, `parentRatingKey 1124`,
`grandparentRatingKey 469`,
`show-enterprise-children.json`: S2 `1124`, S3 `470`, S2 has 26 episodes → season boundary is
S2 E26 → S3 E1), a movie, and a show's last episode. **No Plex Pass needed** for the ended card
or `N`: Up Next resolution runs for every session (`skip: upNext …` is logged regardless of
skip gating); only the mid-playback credits pill (P16–P18) is Pass-gated. Code + unit coverage:
`UpNextTests` (same-season next, next-season boundary, specials, last episode → nil, movie → nil,
On Deck fallback excluding the current episode), `SkipSessionTests` (credits pill
nextEpisode only when a next exists), `SkipPolicyTests`; `swift test` + `xcodebuild` green.
Step 12 added **no new PlaybackKit pure logic** (the slimmed scope is UI availability
`upNext != nil` + app-layer guards/lifetime), so no new tests — existing `UpNextTests` already
cover selection.

**Live result 2026-12-26:** the ended card showed the accent **Next Episode** with the
next-episode caption; `N` launched the next session cleanly. The completion scrobbled exactly
once (post-capture showed `viewCount` 1→2 — the invariant held on hardware); ep 1142 was then
restored to its canonical pre-shape (see the ep 1142 section + `gate-evidence/`). The
season-boundary variant (S2 E26 → S3 E1), the movie/last-episode variants, mid-playback `N`,
and the mini/full-screen-stage ended-card steps were not separately confirmed — only the inline
ep 1142 Next Episode path and the completion invariant were.

**Q13 reminder:** there is **no** Up Next rail, no right column, no Go to Show, and no page
content during playback. `UpNextProvider`-style resolution stays inside
`PlaybackCoordinator.resolveUpNext` (Step 11), and the suggestion surfaces in exactly two
places: the credits pill while playing, and the ended card / `N` key after playback.

**Implementation notes (for the runner):**

- **Ended card** (`PlayerStageOverlay.swift` `PlayerEndedCard`): when `playback.upNext != nil`
  the card shows a primary (accent) **Next Episode** button plus a `Next: S2 · E19 · <title>`
  caption line; **Play Again** stays (demoted to the secondary card style) and **Back** is
  unchanged. When `upNext == nil` (movie, last episode of the show, season data missing,
  resolution failed, item not an episode) the card is **unchanged** (accent Play Again +
  Back) — never a dead button. The same card renders docked over the mini rect: clicking
  **Next Episode** there pushes the player route and restores inline for the next episode
  (same `playNextEpisode()` path).
- **`N` key** (`PlayerPage.keyboardShortcuts`): hidden shortcut → `playback.playNextEpisode()`
  — the same path as the credits pill and the ended-card button (guard
  `active && failure == nil && versionSwitchHold == nil && upNext != nil` — no longer blocked
  by `ended`). Works inline and in the full-screen stage (the player route stays mounted);
  inert in mini (the route is popped → no key handler; no mini keys were added). A second
  press in the same runloop is a no-op (`upNext` is invalidated before the start).
- **Up Next lifetime:** `upNext` now **survives the natural-end transition**. On `.ended` the
  coordinator clears only the in-playback skip surface (banner + decision + throttle gate);
  it no longer nils `upNext` or cancels an in-flight resolution there. `upNext` is still
  cleared on failure, on stop/new session (`resetSnapshot`), and when consumed by
  `playNextEpisode()`. The credits pill cannot reappear after end: the `.ended` handler
  clears the decision and `evaluateSkip` publishes `.none` whenever `ended` (so a late Up
  Next resolution only updates the card).
- **Sync invariant (ended-state replacement):** the natural end already enqueued `.ended`
  with the live session token. The ended card / `N` calls `AppState.playNextEpisode` →
  `playback.start` → `endCurrentSessionForReplacement()`, which **awaits the existing sync
  chain first** (so `.ended` lands) and then calls `sync.stop(...)` → `SyncEngine.endSession`.
  `PlaybackSyncTracker` ignores `.stopped` once the mode is `.ended`, so the finished
  episode keeps exactly **one** final report from `.ended` (playing-at-threshold or stopped)
  — no duplicate `stopped`, no zero-position report, no scrobble from the swap (identical to
  the ended card's Back → stop path in P3.4) — and the next session emits its own single
  `started`.
- **Log lines:** `skip: upNext ratingKey=<next> code=S<n> · E<m>` / `skip: upNext none`;
  `skip: nextEpisode ratingKey=<next> from=1142`; then the new session's normal
  `load[0] …` / `started` lines. `skip: clear` only if a pill was showing at the moment of
  end. No tokens in any line (`grep -i token "$LOG"` empty).

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P19** Ended-card Next Episode + `N` key (ep 1142; season boundary; movie/last episode; clean replacement) | 1. Play ep 1142 (Enterprise S2 E18, fixture markers: intro 60,414–145,183 ms, credits 2,518,251–2,573,613 ms). Confirm `skip: upNext ratingKey=<next> code=S2 · E19`. Let it reach the natural end — or seek to ~99% / the very end — so the **Finished** card appears inline. 2. Confirm the card shows primary **Next Episode** + `Next: S2 · E19 · <title>`, secondary **Play Again**, and **Back**. Click **Next Episode** (and repeat a run pressing **N** on the ended card). 3. While ep 1142 is loading/playing, press **N** mid-playback (before end): same replacement. 4. Repeat step 2 from the **full-screen stage** (⇧⌘F) and from the **docked mini** ended card (let it end in mini / Back to dock). 5. Season boundary: play S2 E26 (or seek to its end); confirm the card's next is S3 E1 (season 470 first episode; `skip: upNext … code=S3 · E1`). 6. Movie item: let it end → card must be Play Again + Back only, `skip: upNext none`. Last episode of a show (no following season, no On Deck row): card unchanged, `skip: upNext none`. 7. After a Next Episode swap from ep 1142, run `python3 docs/phase-2/scripts/smoke-watch-state.py show 1142` (or Sync card) and check the next episode's sync rows. | `skip: nextEpisode ratingKey=<next> from=1142`, then the next session's `load[0] …` + `started` **once**; for the finished episode: its one final completion report from `ended` and **no** second `stopped` row from the swap (same single report as Back on the ended card), no zero-position report, no scrobble caused by the swap; `skip: upNext ratingKey=<next> code=…` for the new session. One `started` for the next episode only. `skip: pill`/Next Episode pill lines must **not** appear after `ended` on ep 1142 (decision stays `.none`). Movie/last episode: `skip: upNext none` and no Next Episode logs. No token anywhere in logs. | Ending ep 1142 inline shows the Finished card with **Next Episode** (accent) and the next-episode caption; clicking it (or pressing **N**) keeps/returns to the player inline (no route stacking), shows the loading cover, and starts S2 E19 in the same persistent surface — one brief transition, no route bounce to detail, no duplicate stopped/started. Full-screen stage: card appears over the stage and **N**/button swaps to the next episode (stays in the stage). Docked mini ended card shows the same card scaled; Next Episode restores inline and starts the next episode. Pressing **N** on a movie/last-episode/ended card with no next does nothing (no log, no change). Movies and last episodes keep the old Play Again (accent) + Back card with no Next Episode button and no caption. After the swap, the finished episode reads watched (server watch state / detail page). Back still docks mini on active playback; Back on the ended card still stops + flushes. |

## P22–P25. Wave C Step 13 — scrubber v2, hoisted keyboard, menus, reduce-motion live toggle — VERIFIED LIVE 2026-12-26

**Status: PASS — VERIFIED LIVE 2026-12-26** (hybrid Q8 session, user-confirmed as a block:
P22 keyboard-only path incl. keys while mini docked and typing into Search mid-playback; P23
Esc cascade with no theater step; P24 live reduce-motion toggle; P25 scrubber v2 — notches,
hover bubble, drag-hold, resident underline, VoiceOver — plus the watch-list visual glances
(mini shadow direction, mid-morph corner radii) and the older Q8 pins: More-menu open/close +
pin, pointer/scrub-hold/buffering pins, pull-to-minimize / scroll-down restore feel). Code + unit
coverage: `ScrubberModelTests` (engine→fractions, Plex fallback only when engine absent, silent
when absent, zero-end/next-start/duration rules, invalid-row drops, half-open active-span +
last-includes-end, hover preview, resident span clamp/merge, fraction↔time clamps),
`PlayerKeyboardRoutingTests` (transport map on player route and docked mini, `I` minimize/restore
honesty, inert when idle or typing, shift only for `S`, repeat only for seeks),
`PlayerPresentationModelTests.testLiveReduceMotionToggleAppliesToSubsequentTransitions`;
`swift test` + `xcodebuild` green.

**Implementation notes (for the runner):**

- **Scrubber v2 data sources (honest):** chapters come from the engine's reported media chapters
  (`EngineChapter` mirrored as `PlaybackCoordinator.chapters`); Plex `Chapter[]` rows
  (`PlaybackMarkers.chapters(from:)`) are used **only** when the engine reports none; when both
  are absent the bar draws no chapter notches and the hover bubble shows time only (silent, no
  fake chapters). Resident seekable ranges come from the engine's `$residentRanges` mirror
  (`PlaybackHost` → `.residentRangesChanged` → `PlaybackCoordinator.residentRanges`, seconds) and
  draw as a thin underline under the buffered fill; empty mirror = no underline (buffered fill
  from `bufferedPosition` only). Intro/credits marker ticks are unchanged. Chapter boundaries are
  subtle full-height notches; the last chapter's span includes the track end.
- **Hover / drag preview:** pointer hover over the bar shows a small black bubble above the track
  with the preview time and (when chapters exist) the hovered chapter title, clamped inside the
  track width; while dragging the bubble follows the pointer as the scrub preview time. The seek
  is still issued **once on release** through `playback.seek(to:)` (the existing sync/timeline
  path); hovering/dragging never seeks by itself. Dragging calls `onScrubbingChanged(true/false)`
  so the shared auto-hide activity (`PlayerChromeActivity.isScrubbing`) pins chrome for the whole
  drag; hit target is 28 pt tall (was 22) and the knob grows 12→15 pt while dragging.
- **VoiceOver:** scrubber is one element labeled **Playback position** with value
  `m:ss of m:ss[, Chapter title]`, hint `Drag to seek`, and an adjustable action (increment /
  decrement = ±5 s via the same `seek(to:)` path). Other chrome icons keep their existing
  labels/tooltips.
- **Keyboard routing (final, Step 13):** hoisted monitor mounted at `RootView`
  (`PlayerKeyboardShortcuts`): **Space / K / P** play-pause, **← / →** ±5 s, **J / L** ±10 s,
  **⇧S** skip active marker, **C** cycle subtitles, **A** cycle audio tracks, **N** Next
  Episode, **I** minimize ⇄ restore (player route steady → Back's minimize rule pops the route
  and docks mini; docked/popped → `restorePlayer()` re-pushes the route inline). Works while
  inline, in the full-screen stage, and while docked as mini. Inert with no active session,
  while a text input is focused (single letters type normally), when another window/sheet is
  key, and for any ⌘/⌃/⌥ chord (menus/other shortcuts keep those). Held-key repeat applies only
  to the four seek keys. Route-scoped in `PlayerPage`: **F** native window full screen and
  **Esc** cascade only; duplicated transport keys were removed from `PlayerPage`, so each key
  fires exactly once. **⇧⌘F** full-screen stage stays the View-menu shortcut. **No `T`/theater
  key** (Q14); ↑/↓ volume, 0–9 jumps, `,`/`.` step and −/+ speed remain deferred (Q9).
- **Menus (`AmbercladApp`):** Playback menu — Play/Pause (⌘P; disabled idle or failed), Picture
  in Picture (⇧⌘P; disabled unless PiP is possible), **Next Episode** (disabled unless active,
  no failure, not mid version switch, and `upNext != nil`), **Subtitles** submenu (Off + engine
  tracks with their honest mode labels/checkmark; disabled unless active, no failure, tracks
  exist), **Audio** submenu (tracks + checkmark; same disable rule), Playback Info (⌘I; disabled
  idle), **Stop Playback** (⌘.; disabled idle; stops + flushes final stopped and pops the player
  route when on top). View menu — **Mini Player** item (title reads *Minimize to Mini Player* on
  the player route, *Restore Player* when docked; disabled unless ready + active + on the player
  route steady — no failure, not ended; restoring only needs a live session) and **Full-screen
  Stage** (⇧⌘F; disabled unless `canToggleStagePresentation`: ready, player route on top, active
  steady, phase inline/fullscreen). **No theater item anywhere.**
- **Reduce-motion live switching:** already wired in `PlayerPresentationController` — it
  observes `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` and feeds the live
  `PlayerPresentationModel` `.reduceMotionChanged(enabled)` without relaunch, cutting any
  in-flight settling/closing flight to its endpoint and applying to subsequent transitions
  (committed pull → instant mini, restore endpoint, stage toggle cut); toggling off re-enables
  springs. New model test drives ON mid-flight, ON while docked then restoring, and OFF then
  minimizing.
- **Chrome hover/hit-test gating:** unchanged presentation-output gating (already correct):
  `PlayerPageChrome`, `PlayerStageChrome` and the mini chrome layer allow hit-testing only when
  `output.hitTesting.isInlineChromeHittable` / `isFullscreenChromeHittable` / `isMiniHittable`
  **and** the shared auto-hide `chromeActivity` says visible; auto-hidden chrome (`opacity 0`,
  hit-testing off) passes clicks to the video/underlying page and wakes on the next pointer,
  scroll, key or menu event (`PlayerChromeActivity` tick pins while scrubbing/menu/button-down).
  No theater gate exists (Q14).
- **Log lines:** none of the new keys/menus/drag-preview paths logs session lines — seeks only
  produce the normal `seeked`/progress timeline rows (same as any seek); `N` logs
  `skip: nextEpisode …` and the normal session replacement; Stop logs the normal final
  `stopped`. No token in any line.

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P22** Keyboard-only path: browse → play → pause/seek → subtitles/audio → mini → stage → back (incl. keys while mini docked) | 1. Launch with the pointer untouched: navigate to an episode (keyboard sidebar/Return), start playback. 2. Press **Space**, **K**, **P** each once → pause/play toggles; **←/→** ±5 s; **J/L** ±10 s (hold a seek key: repeats; hold Space: no strobe). 3. Press **C** (Off → tracks → Off) and **A** (cycles audio). 4. Press **I**: player route pops, detail page shows beneath the docked mini. While mini: **Space** pauses/plays, **←/→ J/L** seek, **C/A** cycle, **N** swaps to the next episode (normal loading cover + new session). 5. Press **I** again: player route re-pushes, surface restores inline. 6. Press **F** (native full screen), **⇧⌘F** (in-window full-screen stage), **I** from the stage (docks mini, route popped), **I** again (restores inline). 7. Focus the Search field and type `a`, `c`, `n`, `i`, Space: characters appear in the field, playback unchanged. 8. Open View and Playback menus with playback idle then active: check disabled states. | Focused seek keys produce normal `seeked` rows on key-down (and per held-repeat for J/L/←/→; the drag path is the one that seeks on release); no `load`, `started`, `stopped`, `scrobble` or session lines from any transport/subtitle/audio/mini/stage key. `N` → `skip: nextEpisode ratingKey=<next> from=<current>` then one new session's `load`/`started`; no duplicate stopped/started. **I** logs presentation phase changes only (no reload). Typing in Search produces **no** playback logs. No token anywhere. | Every listed key acts while inline, in the full-screen stage, and while the mini is docked (no dead keys in mini); each fires exactly once (hoisted monitor owns transport; page owns only F/Esc). Space/K/P toggle; ←/→ move the playhead 5 s, J/L 10 s; C cycles subtitle rows/mode labels, A cycles audio; `I` pops+docks from the player route and restores inline from mini without stopping/reloading; N starts the resolved next episode from any of the three surfaces. F enters/exits native full screen; ⇧⌘F enters/leaves the stage. Typing in a text field never triggers transport. Menus: Next Episode greyed when no next; Subtitles/Audio greyed idle or with no tracks; Stop ⌘. greyed idle; no theater item in any menu. |
| **P23** Esc cascade with no theater step (stage → native → Back/minimize) | 1. Start inline playback; press **Esc** → Back rule: docks mini (route popped), detail page beneath; press **Esc** again on the detail page → normal Back (does not stop playback); Stop via ⌘. still flushes. 2. Press **F** (native full screen); press **Esc** → exits native full screen only. 3. Press **⇧⌘F** (stage); press **Esc** → exits the stage back to inline; press **Esc** again → Back (docks mini). 4. Enter the stage (⇧⌘F), then native full screen (F), then **Esc** → exits the stage overlay first (stays native full screen); **Esc** again → exits native; **Esc** again → Back/minimize. 5. Let the item end (or force a failure) and press Esc: Back stops + flushes (ended/failed rule). 6. Confirm no `T` key and no theater menu item exists. | Presentation phase lines only (`awaitingAnchor`/`settling`/`inline`/`mini`/`fullscreen`); no `load` event, no new session, no `started`/`stopped` from any Esc/minimize step. Stopping from the ended/failed card logs the normal final `stopped`/flush once. No theater phase/event anywhere. | Esc never jumps straight past a level: stage exit → native exit → Back; Back while actively playing docks the mini with the previous page beneath (Q3/Q16), Back on ended/failed stops and returns. Esc mid-flight follows the existing fall-through (does not double-fire). The View menu shows only Mini Player and Full-screen Stage (no Theater). |
| **P24** Reduce-motion live toggle cuts transitions without relaunch | 1. With Reduce Motion **off** in System Settings, play inline and press **I** (or ⌘[) to minimize while watching the morph. 2. Toggle System Settings → Accessibility → Display → **Reduce motion** ON while the app stays running (no relaunch). 3. Repeat minimize (I), restore (I), stage toggle (⇧⌘F), and stage exit; also commit a pull-to-minimize and a scroll-down restore. 4. Toggle Reduce motion **off** mid-flight of a minimize, then toggle it on mid-flight of a restore. 5. Toggle back OFF and repeat a minimize/restore. | No `load`/started/stopped/session lines from any toggle or transition (presentation phase lines only); no relaunch line (`sync: store ready` only once). | After the live toggle ON, every subsequent transition cuts instantly to its endpoint (no spring animation, no bounce): docked mini at the exact mini rect with hit-testing live; restore lands inline at the measured anchor; stage appears/leaves directly. The live toggle mid-flight cuts the running morph to its endpoint. Toggling OFF restores the spring animation on the next transition. Applies inline, stage, mini, and pull/scroll gestures without relaunch. |
| **P25** Scrubber v2: chapters, hover/preview bubble, drag hold, resident ranges, VoiceOver labels + fast-scrub tooltip updates | 1. Play a multi-chapter item (engine chapter list non-empty) and another where the engine reports none but Plex `Chapter[]` rows exist. Hover the scrub bar slowly from left to right: the bubble shows the hovered time and the hovered chapter title, tracking the pointer; chapter notches sit at the boundaries. 2. Press and drag the bar quickly back and forth: the bubble stays visible and its preview time (and chapter title) updates live under the pointer while the chrome stays pinned (no auto-hide); release seeks once to the previewed position. 3. Hover/drag an item with no chapters at all: no notches, bubble shows time only. 4. Let the engine stream (or seek far) and confirm the thin resident underline appears only where the engine `$residentRanges` mirror reports ranges; buffered fill still tracks `bufferedPosition`. 5. VoiceOver (⌘F5) on the scrubber: announces "Playback position", value "m:ss of m:ss[, chapter]", hint "Drag to seek"; increment/decrement adjusts ±5 s. 6. Open the Playback menu while playing: Subtitles/Audio submenus show checkmarks matching the chrome menus; Next Episode enabled only with a resolved next; Stop ⌘. enabled. | Hover/drag alone produces **no** seek rows; exactly one `seeked` timeline row per drag release (normal seek path, no extra sync rows). No `load`/started/stopped. No token. | Chapter notches at boundaries from engine chapters (Plex fallback only when engine reports none; nothing when absent). Bubble above the track shows preview `m:ss` + chapter title, clamped within the bar, updates while hovering and during a fast drag; seek is on release only. Dragging pins chrome and enlarges the knob (12→15 pt); comfortable 28 pt hit target. Resident underline only when the engine mirror reports ranges. VoiceOver value includes position + duration (+ chapter) and adjustable ±5 s works. Playback/View menus match enabled states and have no theater item. |

## P26–P28. Wave C Step 14 — advisory presentation (Playback Info + status chip + recording note)

**Status: NOT YET RUN** — human/hardware-run: the EDR matrix (built-in XDR vs external SDR
display), Low Power Mode on battery, live PiP and the real HDR/quality fixtures (H3/H5/H6/H8/
H9/H10, H12–H15) need the hardware session (Q8). Code + unit coverage: `AdvisoryStatusChipTests`
(static recording note never raises or ranks the chip; warning beats info; first warning / first
row primary; compact label; `+N` count; help lists every eligible row), `PresentationAdvisoryTests`
unchanged (`PresentationAdvisory.compute` semantics untouched — the Wave A accepted deviations,
including HDR-conditional Low Power/PiP advisories, survive); `swift test` + `xcodebuild` clean.
The AppKit observers (`DisplayEnvironment`), the InfoSheet Presentation section and the chip view
are shell-only SwiftUI/AppKit presentation and are **not** unit-testable in-package.

**Implementation notes (for the runner):**

- **Display environment** (`Amberclad/Playback/DisplayEnvironment.swift`, owned by
  `PlaybackCoordinator.display`): observable `screenName`, `screenScale`, `edrHeadroom`
  (`NSScreen.maximumExtendedDynamicRangeColorComponentValue`), `potentialEDRHeadroom`
  (`maximumPotentialExtendedDynamicRangeColorComponentValue`), `displayEligible`
  (`AVPlayer.eligibleForHDRPlayback` — same source the diagnostics block always read),
  `lowPowerMode` (`ProcessInfo.processInfo.isLowPowerModeEnabled`). Screen picked exactly like
  the old diagnostics code: key/main window's screen, else `NSScreen.main`. Observers installed
  once (`start()` from `PlaybackCoordinator.attach(app:)`): `NSApplication.didChangeScreenParametersNotification`,
  `NSWindow.didChangeScreenNotification` (any window moving screens) and
  `NSProcessInfoPowerStateDidChange`; removed in `stop()`/`deinit`. No engine/session/sync
  touches; no new entitlements.
- **Single source:** `PlaybackCoordinator.advisoryInputs` feeds both the public `advisories`
  (`PresentationAdvisory.compute(advisoryInputs)`, a computed property over the observable
  inputs → recomputed on screen/power/eligibility/PiP/route/format/plan/phase change) and the
  diagnostics PRESENTATION block. Diagnostics, Playback Info and the chip cannot disagree.
- **Diagnostics delta:** the static screen-recording note is now one of the shared inputs, so
  the PRESENTATION block gains one info `advisory: Screen recording is not detected …` line; all
  other fields/rows keep their previous shape and values.
- **Playback Info Presentation section** (`PlaybackInfoSheet`): bordered panel above the
  existing diagnostics scroll (unchanged): State, Screen (`localizedName · scale×`), EDR headroom
  (`current x.xx · potential x.xx`, "unknown" when nil), HDR playback eligible (Yes/No), Low
  Power Mode (On/Off), Picture in Picture (Active/Inactive), Screen recording ("Not detected —
  static note, no detection is performed"), then one row per advisory (warning/info icon + full
  text). Sheet minimum 600×620.
- **Chrome status chip** (`AdvisoryChipButton` in `PlayerTopBar`): exactly ONE capsule at the
  top-trailing edge of the top bar whenever ≥1 chip-eligible advisory is active. The always-
  present static recording note never raises or ranks the chip (`AdvisoryStatusChip` excludes
  `screenRecording`). With multiple advisories the chip shows the highest-severity row (first
  warning, else first info row) as a compact label (text before its first " — " qualifier) plus
  `+N` for the remaining rows; the tooltip (`.help`) and VoiceOver value carry the full text of
  every eligible row; clicking opens Playback Info. Because it lives in `PlayerTopBar`, it
  follows the inline / full-screen-stage chrome opacity curve and hit-test gating, sits at the
  top edge (never over the video's center), and is **not shown in the mini player** (mini
  capsule too small; ⌘I still opens Playback Info from any state).
- **Q6 recording note:** fixed string only (`DisplayEnvironment.screenRecordingNote`); no
  ScreenCaptureKit, no recording detection, no heuristic — it does not react to ⌘⇧5 and never
  raises the chip.
- **Preserved edge cases (unchanged this step):** Version menu (`PlayerChrome.versionMenu`,
  `MiniPlayerChrome`, `PlayerVersionMenuContent`) has no presentation-phase gate — available
  inline, docked mini and full-screen stage; the DV-transcode block (`canLowerQuality` requires
  `plan.expected.isDolbyVision == false`) is untouched; quality-cap/relay pre-play warnings still
  appear as before and flow through the `planWarning.*` advisory rows.
- **Log lines:** none added — advisories are presentation-only (no new engine/session/sync log
  rows; Copy Diagnostics text only).

**HDR advisory truth table (what P26/P28 must match; HDR content only — SDR/unknown format emit
no DV/HDR/Low Power/PiP rows, only the static recording note):**

| Content / state | EDR available + eligible | EDR unavailable or ineligible | Eligibility unknown |
| --- | --- | --- | --- |
| Dolby Vision | no DV row | DV warning ("display EDR unavailable" / "display is not HDR eligible") | DV warning ("display HDR eligibility unknown") |
| HDR10 / HDR10+ / HLG | no format row | warning "<Format> not presented — …" | warning "<Format> not presented — display HDR eligibility unknown" |
| Any HDR + Low Power Mode | Low Power info row | warning row, then Low Power info row | warning row, then Low Power info row |
| Any HDR + PiP active | PiP info row | warning row, then PiP info row | warning row, then PiP info row |
| SDR / format unknown | no HDR rows; static note only | same | same |
| Screen recording (static) | always one info row; never raises the chip | same | same |

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P26** Advisory truth table: EDR unavailable / Low Power on battery / PiP active — chip + InfoSheet + diagnostics agree | 1. Play an HDR fixture (H3) on the XDR built-in display; leave the pointer still so chrome auto-hides, then wake it. 2. Open Playback Info (⌘I): Presentation shows State inline, Screen "<name> · 2.0×", EDR headroom current > 1.0 + potential, HDR playback eligible Yes, Low Power Off, PiP Inactive, the static Screen recording note; advisory rows = only the static recording note; no chrome chip. 3. Drag the window to an external SDR display (no EDR) mid-playback: top-bar chip appears with a warning icon and "HDR10 not presented" (no "+N" when it is the only active row); ⌘I EDR headroom drops (current ≤ 1.0 / unknown), advisory rows = "HDR10 not presented — display EDR unavailable." then the recording note; Copy Diagnostics PRESENTATION block lists the same advisory line and its `screenEDRHeadroom`/`eligibleForHDRPlayback` values match the sheet. 4. On battery, toggle Low Power Mode ON: chip shows the same warning primary plus "+1"; ⌘I Low Power On and the "Low Power Mode may tone-map HDR to SDR." row. 5. Drag back to the XDR display with Low Power still on: warning gone; chip switches to the info icon + "Low Power Mode may tone-map HDR to SDR."; ⌘I lists Low Power row then recording note. 6. Toggle Low Power OFF and start PiP (⇧⌘P): chip info icon + "Picture in Picture composites video in SDR."; ⌘I PiP Active + PiP row. 7. Dock to mini (I): no chip in the mini capsule; ⌘I still shows PiP Active + rows. 8. Enter the full-screen stage (⇧⌘F): the same single chip shows in the stage top bar, fades with chrome auto-hide and is not hit-testable when hidden. 9. Play an SDR item: advisory rows = recording note only; no chip in any state. | No new log lines from any step: dragging between displays, Low Power toggling, EDR changes, advisory updates and opening Playback Info produce **no** `load`/`started`/`stopped`/session/sync rows; PiP toggling only the existing `pip=…` lines. `grep -i token "$LOG"` empty. | Exactly one chip; it sits top-trailing in the top bar, never over the video center, follows the chrome fade/hit-test gate, and is absent in mini. Row order and wording match the truth table above in InfoSheet, chip tooltip and Copy Diagnostics; recordings note never raises the chip; diagnostics `screenEDRHeadroom`/`eligibleForHDRPlayback` agree with the sheet. |
| **P27** Recording note is static and honest (Q6; no detection claims) | 1. While playing an HDR item, start a screen recording (⇧⌘5) of the app window; watch the log, the chip and ⌘I. 2. Stop recording; repeat ⌘I. 3. Copy Diagnostics and inspect the PRESENTATION block. | No recording-related log line, state change, `load`/session row or chip change appears on start or stop of recording (no ScreenCaptureKit, no capture stream, no new entitlement). No token. | The note always reads "Screen recording is not detected — if you record this window, the recording is not claimed as HDR." in the sheet's Presentation facts and advisory list (and as the `advisory: …` line in Copy Diagnostics), identical before/during/after recording; nothing claims detection or non-recording; the chip is never raised by it. |
| **P28** H12–H15 re-run / verified per state (advisories on real content) | 1. **H12** (T12 quality cap/relay): pre-play warning explicit; Info shows Transcode/SDR (or SDR version); no HDR badge; controls usable; advisory rows = any plan warnings as warning rows (+ chip warning primary) plus the recording note; no DV/HDR-not-presented row for the SDR stream. 2. **H13** (T05/T06 DV + quality cap/relay): DV is never sent to Plex video transcode (Lower Quality refused with explanation); the SDR version plays labeled; advisories follow the truth table for the format the engine actually reports. 3. **H14** (T13 multi-version movie): Version menu present and usable inline, in mini and in the full-screen stage regardless of presentation state; on XDR the DV version plays with no DV advisory; on SDR the SDR version is preferred and advisories stay note-only; manual pick wins; reload preserves session/playhead (no duplicate scrobble). 4. **H15** (display change / Low Power while playing and before play): toggle between XDR and SDR display and Low Power Mode before play and mid-playback: advisories/chip/Info/diagnostics update live and agree (truth table); after play starts, only `$videoFormat`/EDR facts change presentation rows — no stream restart. | Display/Low Power moves and the advisory surfaces add **no** `load`/`started`/`stopped` rows and no second sync session; H14 keeps its single-session/playhead guards; only H12/H13's existing pre-play fallback/plan lines appear where they already did. No token in any line. | Advisory rows, chip primary/count and diagnostics agree with the truth table for every state; the Version menu appears (slider icon) inline, mini and full-screen stage; DV never reaches Plex video transcode; quality cap/relay warnings unchanged. |

## P29. 50-cycle presentation gate (Wave D Step 15) — PASS 2026-12-26 (run 3: `cycles=50 pip=5`); run 1 FAIL (`criterion=pip-stop`) fixed app-side, run 2 FAIL environmental (locked display)

**Status: PASS 2026-12-26 (run 3) — `PRESENTATION GATE PASS cycles=50 pip=5`**
(`completedCycles=50 pipRounds=5 samples=211 listenerClosed=true`; stderr empty; all 5 PiP
rounds show the full AVKit close tail; evidence `gate-evidence/presentation-gate-{stdout,stderr}-
rerun.log` + `watch-state-{pre,post}-rerun.txt`; ep 1142 restored + verified, `RESTORE OK`).
Run 2 FAILed the same criterion environmentally (display asleep/session locked → CPS denied
frontmost status; the accepted stop never reached AVKit `Close`/`didStop`; see gate-evidence
README "Run 2"). Run 1 history (hybrid session, lead-run): `PRESENTATION GATE FAIL cycles=10
pip=0 criterion=pip-stop` — 10/10 cycles passed every other criterion (42 samples: `state=playing`,
monotonic playhead, stable format, `firstFrameReady`, `loads=1`, `surface-attached`, phase/route
timeouts); programmatic PiP **start** works without a user gesture, and the PiP-sample criteria
held **while the PiP window was live** (both hardware sanity items answered yes). The failure:
after `stopPiP()`, no `willStop`/`didStop` ever arrived and `isPiPActive` stayed true past the
5 s window — AVKit/PIPAgent never processed the programmatic `stopPictureInPicture()`; the
app-side plumbing is cleared by static analysis (the restore completion always fires; no
controller recreation outside replacements). The chrome's Exit PiP button shares this path →
user-facing defect candidate, deferred to a dedicated post-session fix step; the gate was **not**
adjusted to pass. Evidence: `gate-evidence/presentation-gate-stdout.log` + README addendum.
Teardown clean (`listenerClosed=true`); ep 1142 residue restored + verified (`RESTORE OK`, see
the ep 1142 section). **Resolution: the start→stop race was fixed app-side (`PiPStopPolicy`
in PlaybackKit + `PlaybackHost` wiring — a stop issued between `willStart` and `didStart` is
deferred to `didStart`, unacknowledged stops are re-issued a bounded number of times; 16
`PiPStopPolicyTests`; full detail in gate-evidence README + PLAYER-INCREMENT §5), and the
full 50-cycle / 5-PiP re-run PASSED (run 3).**
Original deferral note: human hardware session (built-in XDR display, Plex server
`<test-server>:32400`, ep `1142`). Code + docs in this increment: new DEBUG-only
`Amberclad/Playback/PresentationGate.swift` (`AMBERCLAD_PRESENTATION_GATE=<ratingKey>`; `=1` →
`1142`), a DEBUG-only `PlaybackHost.isSessionStreamClosed` listener-close probe, the
`RootView` `.task` hook after `PlaybackGate.runIfRequested`, and the runbook/criteria in
[gate-evidence/README.md](gate-evidence/README.md); `swift test` 412/0 + zero-warning
`xcodebuild` green (gate logic lives in the app target, no package changes). **Evidence is
written to `docs/phase-5/gate-evidence/`.**

**Design:** the gate drives the **real app session** (`app.play(ratingKey:, startFromBeginning:
true)`, `app.minimizePlayer()` / `app.restorePlayer()` incl. the Q16 route pop/push,
`presentation.toggleFullscreenStage()` = the ⇧⌘F call, `playback.startPiP()/stopPiP()`) on the one
persistent `AetherPlayerView` in the window-level stage. It refuses to run when playback is
already active (`criterion=concurrent-session`) and exits via the ordinary quit path
(`prepareForQuit` → final `stopped` → bounded flush). **No theater mode** (Q14): each cycle is
`inline → mini → inline` and `inline → full-screen stage → inline`.

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P29** 50-cycle presentation gate + 5× PiP start/stop (ep 1142, position 0) | 1. Quit any running Amberclad; build Debug (`xcodebuild … build`). 2. Capture pre-state: `python3 docs/phase-2/scripts/smoke-watch-state.py preflight` and `show 1142` (record `viewOffset`/`viewCount`/`lastViewedAt`). 3. Launch with the gate env: `open -n "$APP" --env AMBERCLAD_PRESENTATION_GATE=1142 --stdout "$LOG" --stderr "$ERR"` (full command in `gate-evidence/README.md`, including the `$APP` glob resolution). 4. Do not touch pointer/keyboard; let the gate run (~2.5–4.5 min) until it quits the app itself. 5. `grep -E "PRESENTATION GATE" "$LOG"`. 6. Save stdout/stderr/pre/post evidence to `docs/phase-5/gate-evidence/`. 7. Restore ep 1142 (`smoke-watch-state.py restore-1142`, `--view-count 0` if pre-state was unwatched). 8. Optional HDR run: repeat with an HDR/DV ratingKey (H3/H5/H6/H8/H9/H10). | `PRESENTATION GATE start ratingKey=1142 … cycles=50 pip=5 watchState=startFromBeginning(0)` → `PRESENTATION GATE ready … phase=inline format=<v> duration=… cap=600`; 200 morphs logged as `presentation: phase=settling(…)` → `phase=mini|inline|fullscreen|…`; per sample `PRESENTATION GATE sample cycle=N step=mini|inline|fullscreen|pip-active|pip-stopped phase=… state=playing time=… format=<same> coordinatorFormat=<same> firstFrame=true loads=<N> cap=600`; `PRESENTATION GATE cycle N/50 ok time=… state=playing format=<same> phase=inline` (1..50); `PRESENTATION GATE pip N/5 ok cycle=10|20|30|40|50 piPActive=false` (1..5); `PRESENTATION GATE summary completedCycles=50 pipRounds=5 samples=211 … listenerClosed=true`; last gate line **exactly** `PRESENTATION GATE PASS cycles=50 pip=5`. **No** `load[` re-emitted after the initial one, **no** extra `started`/`stopped` per cycle (one `started` at first frame, one final `stopped` on teardown), `presentation:` lines only from the morphs, `grep -i token "$LOG"` empty. On failure: `PRESENTATION GATE violation criterion=<state-playing|currentTime-monotonic|videoFormat-stable|firstFrameReady|no-load-reemit|surface-attached|playhead-safety-bound|phase-mini|phase-inline|phase-fullscreen|route-mini|route-restore|pip-start|pip-stop|listener-closed|startup> …` then `PRESENTATION GATE FAIL cycles=<n> pip=<m> criterion=<first>`. | Surface morphs inline ↔ bottom-trailing mini ↔ edge-to-edge full-screen stage 50× with no black flash, no chrome jump, no reload; video keeps advancing on the same surface; 5 PiP windows open/close while playback continues; badges/format constant; docked mini shows the page beneath on Back-rule minimize (Q16) and the player route returns on restore; the Persistent surface never leaves the window. Under the 95 % threshold the whole run: ep 1142 ends partially watched at the final playhead (~2–4 min), `viewCount` unchanged, no scrobble; post-state captured and restored. |

## P30–P34. Dynamic Theater (P1 optional, Step 16) — NOT YET RUN on the current build

**Status: NOT YET RUN on the current build.** The earlier P30 pass (2026-12-27, hybrid session,
8 steps user-confirmed + log-verified: 6 shrink cycles with the full `shrinking → shrunk`
sequence, x/w/top unchanged, shrunk bottom = video bottom + ~0.5 pt, toggle-off restored the
window and went inert, zero engine-event lines from any window action, token scan clean) ran
against an earlier build. Since then behavior changed: the inline video is top-anchored; the
collapsed window ignores the pointer; the 2 s dwell and all pointer/cursor gates are removed
(shrink is immediate on the first video frame, `playbackStarted` gate); a slide-down /
pull-to-minimize gesture disarms Dynamic Theater from gesture start through the mini
animation until steady inline returns; aspect-ratio lock + resize/quit-crash recovery landed
(P34). All rows are human-run (AppKit window animation, Reduce Motion, gesture, recovery
across relaunch); the pure model is covered by `DynamicTheaterTests` (50 tests). P29 is
unaffected: with the flag off the controller is inert (no timer, no window or UserDefaults
writes, no new log line) and the P29 gate path is identical. Log filter for all rows:
`grep -E "dynamicTheater:" "$LOG"`.

| Row | Steps | Expected log lines | Expected visuals |
| --- | --- | --- | --- |
| **P30** Dynamic Theater on: immediate shrink on playback start; collapsed window ignores the pointer (pref default off) | 1. Settings → Playback → toggle **Dynamic Theater** on (relaunch confirms persistence). 2. Play a 16:9 item inline in a window taller than 16:9 (video top-anchored, black band below). While the loading cover is up the window stays expanded; the moment the first video frame starts the window shrinks **immediately** — no 2 s dwell and no pointer condition (pointer over the video, chrome, bottom band, or outside the window all shrink). 3. Shrink: bottom edge to video bottom + ~1 pt (exact video height when Aspect Ratio Lock is on). 4. While shrunk: move the pointer to the bottom edge, over the video, or anywhere else and hold ≥ 3 s → window **stays shrunk**. 5. Begin a slide-down/pull-to-minimize gesture and cancel it → if currently shrunk, the window restores to expanded once at gesture start (before tracking); no Dynamic Theater shrink/resize occurs during tracking, spring-back or the mini animation; it collapses immediately again only once steady inline returns. 6. Toggle pref off → window restores non-animated and goes inert; relaunch: no shrink. | `dynamicTheater: phase=shrinking …` immediately after the video's first frame / `playing` (no 2 s gap), `phase=shrunk …`; `phase=expanded …` on toggle-off; no pointer/coverage logs exist; **no** `load[`, `started`, `stopped`, `paused`, `seeked`, `scrobble` rows from any window action; `grep -i token` empty. | Window shrinks on first frame (not during loading); no shrink during the mini-player gesture or animation; pointer anywhere while shrunk does not re-expand; video sits at the window top with the black band below while expanded and fills the viewport when shrunk; bottom capsule clipped while shrunk (expected); pref off is inert. |
| **P31** Gating / suspend transitions while shrunk | 1. Shrink. 2. Press **⇧⌘F** → window expands immediately, full-screen stage fills the window; exit (⇧⌘F/Esc). 3. Shrink; press **I** (or Back / pull-to-minimize) → window expands immediately, mini docks bottom-right of the full window; `I` restores inline. 4. Shrink; **⇧⌘P** PiP start → window **stays shrunk** (OQ2 parity; video plays in the PiP window); PiP stop → stays shrunk; pointer anywhere while shrunk → stays shrunk (gate removed). 5. Shrink; **⌘I** Playback Info → window expands while the sheet is attached; close sheet. 6. Shrink; press **F** native full screen → window expands and enters native full screen; Esc. 7. Shrink; **⌘Q** → next launch shows the expanded frame. 8. While docked mini on Home/Library/Settings → never shrinks. | `dynamicTheater: phase=expanded` (restore) precedes the presentation morph lines for each step; presentation phase lines as before; no `load[` re-emitted; one `started`, one final `stopped` only on explicit stop; no token. | No morph or stage ever renders in collapsed-frame geometry; mini lands at normal position; stage fills the window; no jump at morph end; sheet/native-full-screen restore first; PiP keeps the window shrunk (OQ2). |
| **P32** Recovery: never persist the shrunk frame | 1. Shrink; quit (⌘Q) mid-shrink and again while settled shrunk; relaunch → window at the remembered expanded frame. 2. Shrink; force-quit (`kill -9`) while shrunk; relaunch → window repaired to remembered pre-shrink frame; `defaults read com.amberclad.app amberclad.dynamicTheater.pendingExpandedFrame` absent after a normal expanded settle. 3. Shrink; drag the window (move) while shrunk; restore via toggle-off (or the ⌘I sheet); quit+relaunch → moved expanded frame (the move is folded into the restore target; after the restore settles the marker is cleared and the moved frame rides the frame autosave). 4. Shrink on an external display, disconnect it, relaunch → window clamped onto a connected visible screen. 5. Inspect defaults while shrunk: pending expanded frame present; no collapsed frame stored. | Only normal launch lines plus `dynamicTheater:` phase lines; no extra `started`/`stopped`/`scrobble` from quit/relaunch; ep 1142 protocol if used. | Expanded window on every relaunch; no stranded off-screen window; no collapsed height persisted. |
| **P33** Reduce Motion + conflict checks | 1. System Reduce Motion ON: first video frame → window shrinks immediately without animation (`phase=shrunk`, no `shrinking`). 2. Toggle RM mid-shrink and while shrunk; next transition follows the setting; no half-frame. 3. While shrunk: Space/K/←/→/J/L, C/A, `N`, scrubber drag → transport works, window unchanged; re-expand via a restore path (⌘I sheet or toggle-off). 4. While shrunk: slide-down/pull-to-minimize commits normally (window pre-expands before the morph; mini docks normally, with no shrink/resize during gesture or animation). 5. Start a slide-down gesture while expanded and cancel it while RM on/off → window stays expanded through the gesture and spring-back, then shrinks on the next steady-inline tick. | With RM on: `phase=shrunk` without `shrinking`; restore lines non-animated; no `load`/`started`/`stopped` from window or transport keys (normal pause/seek rows only where keys act); no token; no `phase=shrinking` during the gesture or mini animation. | Instant cuts under RM; window always ends exactly at target; pull/mini works without mid-gesture resizing; collapsed window ignores pointer. |
| **P34** Dynamic Theater aspect lock + quit recovery | 1. Enable Dynamic Theater (Settings → Playback) and play a 16:9 item; let the window shrink. 2. With **Aspect Ratio Lock** on in the player chrome (default), drag every edge/corner: the window keeps 16:9, corner drags hold the opposite corner, edge drags center the perpendicular axis, and the video fills the window down to the 540 pt minimum width. 3. Toggle Aspect Ratio Lock off: resize freely (video letterboxes); toggle on: frame normalizes back to 16:9. 4. Quit (⌘Q) while shrunk and relaunch; force-quit (`kill -9`) while shrunk and relaunch: both reopen at the pre-shrink expanded height with the resized width. | `dynamicTheater: phase=shrunk …`, `aspectLock=on/off ratio=…`; `aspectLock=off` before `phase=expanding`/`expanded` on restore; `dynamicTheater: launchRecovery applied frame=…` on relaunch; no engine `load`/`started`/`stopped`/`paused`/`seeked` from any resize or quit/relaunch window action. | Window ratio stays 16:9 while locked (≤1 pt rounding) from min 540×304 upward; unlocked resize letterboxes without re-expanding; toggle active state/tooltip reflect state; expanded window restores at pre-shrink height and latest resized width after quit/crash; no collapsed frame persisted. |

## H1–H18 × presentation matrix (Wave D Step 15) — PENDING (human hardware session)

**Status: all rows PENDING** except where noted as partial from the earlier live runs (P12 SDR
continuity on Horizon; P28 not run). Fixture ids T01–T15 are PLAN Appendix E.1 / the H-matrix in
PLAN §8.2; the live fixtures are on the test server `<test-server>:32400` (the DV/HDR fixtures are
on the acquisition list, not yet on the server — Q8). For each row run the item **inline → docked
mini (Back/I) → in-window full-screen stage (⇧⌘F) → PiP (⇧⌘P, stop) → inline** (H16 is exactly
this row). **No theater mode** (Q14): there is no theater column and no theater key.

Per-state invariants that every row must hold (same as P29):

- exactly one `load[0] …` and one `started` for the session; **no** second `load[`, no new sync
  session, no `stopped` from any presentation toggle;
- `state == .playing` throughout; `currentTime` advances monotonically across toggles;
- `format=` / Playback Info `videoFormat` / badges unchanged across inline, mini, full-screen
  stage and PiP return (HDR/DV stays HDR/DV: no EDR drop, no black flash, no SDR fallback);
- diagnostics PRESENTATION block shows the phase and rect following the presentation;
- no SwiftUI material/blur/chip ever over the video; subtitles/skip pills hidden in mini/PiP;
- `grep -i token "$LOG"` empty.

| H | Fixture / condition (PLAN §8.2) | Inline | Mini | Full-screen stage | PiP | Notes / status |
| --- | --- | --- | --- | --- | --- | --- |
| **H1** | T01 SDR H.264/AAC MP4 | ✓ baseline (`sdr`, route, playhead) | ✓ same format, mini rect, no reload | ✓ fills stage, chrome auto-hides, exit to inline | ✓ PiP opens/closes | PENDING; H1–H3 inline spot check noted in P1. |
| **H2** | T02 SDR H.264/AC-3/SRT+ASS MKV | ✓ both subtitle tracks selectable; overlay/engine-native labels | ✓ no overlay in mini | ✓ overlay tracks hero rect, no material over video | ✓ PiP shows engine-native only | PENDING; also P15. |
| **H3** | T03 HDR10 HEVC MP4 | ✓ `.hdr10`, EDR active on XDR, PQ/BT.2020 info | ✓ `.hdr10` stable, no EDR drop on dock | ✓ `.hdr10` stable through ⇧⌘F/exit, backdrop never over video | ✓ `.hdr10` before/after PiP | PENDING (Q8); P12 SDR-only partial. |
| **H4** | T04 HLG HEVC MP4 | ✓ `.hlg`, EDR on XDR, SDR tone-map | ✓ stable | ✓ stable | ✓ stable | PENDING (Q8). |
| **H5** | T05 DV P5 MP4 / delivery modes | ✓ `.dolbyVision`, true DV on XDR; record file/loopback/Plex HLS delivery | ✓ `.dolbyVision` stable across dock/restore | ✓ true DV preserved through stage toggles | ✓ stable before/after PiP | PENDING (Q8). |
| **H6** | T06 DV P8.1 MP4 / delivery modes | ✓ `.dolbyVision` on macOS 26.4+ XDR | ✓ stable | ✓ stable | ✓ stable | PENDING (Q8); P12 partial (SDR). |
| **H7** | T07 DV P8.4 (HLG) MP4 | ✓ `.dolbyVision`/HLG per display, label truthful | ✓ stable | ✓ stable | ✓ stable | PENDING (Q8). |
| **H8** | T08 HDR10 MKV + TrueHD 7.1/Atmos + PGS | ✓ `.hdr10`, audio decoded/bridged truthful label, PGS visible no burn-in | ✓ stable, subtitles hidden in mini | ✓ PGS over hero rect in stage | ✓ PiP native captions only | PENDING (Q8). |
| **H9** | T09 DV P5/P8.1 MKV + E-AC-3 (JOC) + PGS | ✓ `.dolbyVision`, JOC `.streamCopy` labeled Atmos, PGS works | ✓ stable | ✓ stable | ✓ stable | PENDING (Q8). |
| **H10** | T10 DV P7 MEL/FEL MKV + TrueHD + PGS | ✓ MEL true P8.1 DV; FEL residual-dropped labeled; no corruption | ✓ stable | ✓ stable | ✓ stable | PENDING (Q8). |
| **H11** | T11 SDR H.264 MKV + DTS-HD MA + forced SRT | ✓ audio decodes without video re-encode; forced subtitle selected; A/V sync through seek | ✓ stable | ✓ stable | ✓ stable | PENDING. |
| **H12** | T12 HDR10 4K + quality cap/relay | ✓ pre-play warning explicit; Info Transcode/SDR or SDR version; no HDR badge; advisories per truth table | ✓ no chip in mini; ⌘I still works | ✓ chip in stage top bar, auto-hides with chrome | ✓ stream stays SDR-honest | PENDING; also P28. |
| **H13** | T05/T06 DV + quality cap/relay | ✓ DV never sent to Plex video transcode; refusal explanation; SDR version labeled | ✓ stage-ready menus usable (Version menu in mini) | ✓ Version menu usable in stage | ✓ version switch state preserved | PENDING; also P28. |
| **H14** | T13 multi-version movie | ✓ DV version on XDR / SDR preferred on SDR; labels update; manual pick wins | ✓ Version menu usable in mini; no reload/duplicate scrobble on reload | ✓ Version menu usable in stage; playhead/session preserved through switch | ✓ PiP restore keeps selected version/session | PENDING; P13/P14 deferred (Q8); also P28. |
| **H15** | Display change / Low Power / battery while playing and before play | ✓ drag XDR↔SDR / Low Power: advisories/Info/diagnostics agree; no automatic stream restart | ✓ chip absent in mini; Info matches | ✓ stage stays full-window; chip follows stage chrome | ✓ PiP info row / advisory truth table | PENDING; also P28. |
| **H16** | HDR/DV through mini player, full-screen stage, PiP (no theater after Q14) | ✓ inline baseline | ✓ video/A-V preserved, no black flash, no material over video, chrome hover/pause/scrub work | ✓ format/EDR stable, solid dark backdrop never over video, chrome auto-hide | ✓ `PictureInPictureSession` works on native/software routes; PiP return restores inline; screen-recording note static/honest (Q6) | PENDING (Q8); P29 gate covers non-DV continuity (ep 1142) 50× + 5× PiP. |
| **H17** | T15 AV1 Main / VP9 edge cases | ✓ AV1 Main HDR10 loops; VP9/unsupported handled by fallback; AV1 DV P10.x never labeled Dolby Vision | ✓ stable or clean fallback card, no crash | ✓ stable | ✓ stable | PENDING; AV1 loopback evidence from Phase 0 probe. |
| **H18** | Engine load failure/kill/route fallback mid-start or mid-play | ✓ clean cancellation/fallback within startup budget; failure card Try Again / Switch Version; no orphaned process/local server; session/playhead preserved on retry; diagnostics explain | ✓ failure/ended card inside mini rect; Back stops without popping page; no orphan | ✓ card over stage; controls usable | ✓ PiP failure path records event and surfaces failure | PENDING; model/unit coverage only. |

## S1 / S2 / S14 presentation spot checks (Wave D Step 15) — S1/S2 PASS 2026-12-26; S14 PENDING

**Status: S1 + S2 PASS — VERIFIED LIVE 2026-12-26** (hybrid Q8 session, user-confirmed: one
`started` from the detail page with the timeline flowing; pause/seek/resume/stop in mini and in
the full-screen stage). **S14 NOT YET RUN** — needs a multi-version item. These rows re-check
watch-state rows from [Phase 4 SMOKE](../../phase-4/SMOKE.md) while the surface is **docked as
mini** and **in the in-window full-screen stage** (no theater, Q14). The full S1–S17 run remains
the Phase 4 matrix's responsibility; ep 1142 live rows use the pre-state/restore protocol below.

| Row | Steps (while mini / in the full-screen stage) | Expected log lines | Expected visuals / sync |
| --- | --- | --- | --- |
| **S1** Start playback (presentation spot check) | 1. Start ep 1142 from the detail page; confirm one `started` and the session visible on Plex Web. 2. Minimize (Back / `I`); confirm the session stays live in mini (`sync` progress continues, no second `started`). 3. Restore from mini (expand / `I`); confirm no reload. 4. Enter the full-screen stage (⇧⌘F); confirm the session is still one session; exit (⇧⌘F/Esc). | One `load[0] …` and one `started` for the whole row; progress timeline rows continue through mini and full-screen stage; **no** `load[`/`started` on any transition; the final `stopped` only when stopping (Stop & Back / ⌘.). | Plex Web shows one active session; mini keeps playing; stage keeps playing; chrome/controls work in both; no black flash; no token in logs. |
| **S2** Pause, seek, resume, stop mid-item (presentation spot check) | 1. Play ep 1142; pause/resume in mini (mini capsule play/pause), then seek via the mini progress line. 2. Restore inline; seek via the scrub bar; dock mini again. 3. Enter the full-screen stage; seek ±5 s (`←`/`→`) and pause/resume; exit. 4. Stop mid-item (More → Stop & Back / ⌘.). | Immediate `paused`/`resumed`/`seeked` timeline rows from each action (normal path, one per action, no duplicates from a transition); **no** `paused`/`resumed`/`seeked`/`stopped` from minimizing, restoring, ⇧⌘F or Esc; one final `stopped` at the last playhead; progress rows not emitted while paused. | Plex Web / `show 1142` reflects the position within ≤ 2 s after pause/seek/stop; no phantom progress while paused; mini/full-screen stage show the same seeked position when returning inline; nothing from a presentation toggle restarts the stream. |
| **S14** Version/quality switch and back-to-back items (presentation spot check) | 1. Multi-version item (H14) or ep 1142 → next episode: switch version from the **version menu while docked in mini**; confirm the session continues at the preserved playhead (same window/full-screen state unchanged). 2. Switch version from the **full-screen stage** chrome menu; exit to inline. 3. Back-to-back: stop ep 1142 then immediately play another item (or Next Episode `N` from the ended card in mini / stage); check ordering. | Switch: one `version switch media=<n> part=<p> at=<preserved>` + `load[0] … start=<preserved>`, one logical session, **no** extra `started`/`stopped`/`scrobble`; back-to-back: previous `stopped` lands before the next `playing`/`started`, one session per item, no duplicate completion. `skip: nextEpisode …` then the next session's normal `load[0]`/`started` once. | Mini and full-screen stage state unchanged by a switch; playhead preserved; labels/badges update truthfully; versions list usable in both states; next item plays inline/mini/stage with no route stacking; Plex Web shows a clean session handoff. |

## ep 1142 pre-state / restore (required for every live row that plays ep 1142)

Ep `1142` ("The Crossing") is the only watch-state write item in the Phase 5 live matrix
(including P16–P19, P29 and the S1/S2/S14 spot checks above). Use the Phase 2 helper — identical
to Phase 4 §0.2; it never prints tokens:

```sh
python3 docs/phase-2/scripts/smoke-watch-state.py preflight   # read-only baseline; prints the restore command
python3 docs/phase-2/scripts/smoke-watch-state.py show 1142   # viewOffset / viewCount / lastViewedAt / duration
# … run the Phase 5 row(s) …
python3 docs/phase-2/scripts/smoke-watch-state.py show 1142   # post-state
python3 docs/phase-2/scripts/smoke-watch-state.py restore-1142 [--view-count N] [--view-offset MS]
```

Record the pre-state in the row/evidence notes, and restore after the session (defaults
`viewCount=1`, `viewOffset=1082000`; pass `--view-count 0` for an originally unwatched item).
`lastViewedAt` is re-stamped by the server on restore (unavoidable residue, see Phase 2 LAB.md).

**2026-12-26 session record:** the live pre-capture was blocked by the probe auth failure (see
`gate-evidence/README.md` — root-caused: stale probe client identifier; fixed by mirroring the
app's identity rotation into `AmberProbe`). Post-capture + restore ran after the session and are
verified in `gate-evidence/watch-state-post.txt`: ep 1142 had finished at `viewCount=2` (P19's
exactly-once scrobble), restored to `viewCount=1` / `viewOffset=1082000`, `RESTORE OK`;
`lastViewedAt` re-stamped as expected. Ray Gunn (20082) keeps a legitimate resume position from
the manual rows.
The P29 gate starts ep 1142 at position 0 and is hard-capped at `min(600 s, 25 % of duration)`
(ep 1142: 600 s ≈ 23.3 %, far below the 95 % threshold, no scrobble); it sends normal bounded
timeline progress and one final `stopped`, so it follows the same pre-state/restore protocol.

## Watch-list (first-launch glance items from the build report)

- Step 10 overlay: active-cue selection linearly filters the full cue array on every engine
  clock tick (rich formatting is cached per cue-array change). Fine for typical tracks; watch
  CPU during the Q8 session on very large ASS tracks and bucket cues by time window if needed.

- Mini shadow direction/opacity and masked-corner orientation were derived from AppKit docs, not
  yet visually verified (shadow host is outside the mask, y-down offset 10).
- Mid-morph corner radii are approximated (single radius on still-rounded corners) — exact
  per-corner interpolation is a Step 9 candidate; flag if it looks wrong in motion.
- Z-order: chrome layers render above the stage by design (video beneath all chrome).
- Step 11 skip pill/banner: live run P16–P18 pending (needs live markers + Plex Pass account);
  Up Next resolution issues `children()` on the season (and next season only when the current
  season has no successor) per session — watch request volume on shows when the planner revisits
  caching (Step 12 provider was cancelled UI-wise; `upNext` lives on the coordinator for now).
  Plex Pass read from the account payload `roles`/`subscription.active`; if a managed/HOME
  profile returns neither, skipping stays off with the Settings note.
