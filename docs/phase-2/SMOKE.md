# Phase 2 Live Smoke Matrix — Playback

**Owner:** user (human-run, ~25–35 min). **Server:** `<test-server>:32400` (Plex Media Server 1.43.6.11212).
**Item used for watch-state writes:** The Crossing ep `1142` only (recorded and restored below).
**Date last updated:** 2026-12-25.

> Notes that matter before starting
> - The app's default source policy is **Original file only**. Plex HLS conversion is an
>   experimental, non-default Settings option and is **not** part of this smoke (it stays gated
>   until a separate `start.m3u8` smoke passes).
> - Dolby Vision is never transcoded and there is no DV item on the test server; DV labels are
>   covered by unit tests with synthetic facts. Do not expect DV badges in this smoke.
> - Subtitle cue overlay, mini player, play queues and Up Next are **not** in Phase 2.
> - `stopped` reports near the end of an item are dropped by PMS (Phase 0 finding); a `stopped`
>   report is a position write only mid-item.
> - The engine's loopback HLS listener binds `0.0.0.0:<ephemeral>` (accepted engine behaviour for
>   Phase 2; see `GATE.md` / `PLAYBACK-INCREMENT.md`). Section 11 checks token-prefixed paths and
>   teardown.

---

## 0. Preparation

### 0.1 Build + launch

```sh
cd <repo>
xcodegen generate   # only if project.yml or file list changed
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build

APP=~/Library/Developer/Xcode/DerivedData/Amberclad-*/Build/Products/Debug/Amberclad.app
LOG=$TMPDIR/amberclad/amberclad-stdout.log
ERR=$TMPDIR/amberclad/amberclad-stderr.log
pkill -9 -x Amberclad 2>/dev/null
open -n $APP --stdout "$LOG" --stderr "$ERR"
```

Keep a terminal open for the commands below:

```sh
DIAG=~/Library/Containers/com.amberclad.app/Data/Library/Caches/amberclad-diagnostics.log
LOG=$TMPDIR/amberclad/amberclad-stdout.log
```

Launching with `open --stdout` (not `nohup`) is required for window presentation on this Mac.

### 0.2 Record ep 1142 pre-state (required)

```sh
cd <repo>
python3 docs/phase-2/scripts/smoke-watch-state.py preflight
python3 docs/phase-2/scripts/smoke-watch-state.py show 1142
```

`preflight` is read-only: it prints server reachability, active sessions, the pre-shape of every
item the matrix touches (1142, 20082, 1823, 20117), and the exact restore command. `show 1142` is
the item the watched-shape assertions apply to.

Write the printed values in the Results table (§13). **Observed 2026-12-25 before this smoke**
(ep 1142 was scrobbled after the Phase 0 test, so it is *not* the unwatched Phase 0 state):

| Field | Pre-smoke value (2026-12-25) |
| --- | --- |
| `viewOffset` | `None` |
| `viewCount` | `1` |
| `lastViewedAt` | `1798174026` |

Expected after finishing ep 1142: `viewCount = 2` (**+1 exactly once**), `viewOffset = None`.
Restore target recorded for this smoke: `viewCount = 1`, `viewOffset = 1082000` (default of the
helper). If you want the canonical Phase 0 unwatched shape instead, pass `--view-count 0`.

The helper reads the account token from `~/.local/share/amberclad-probe/state.json`, exchanges it
for the per-server token via `https://clients.plex.tv/api/v2/resources`, and never prints tokens.

### 0.3 Baseline sandbox check (should be empty)

```sh
log show --last 5m --style compact --predicate \
  '(process == "Amberclad") AND (eventMessage CONTAINS[c] "deny" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "validation" OR eventMessage CONTAINS[c] "code signature")' \
  | tail -20
```

---

## 1. Ray Gunn (`20082`) — original loopback HDR10

1. Home → Continue Watching / Library Movies → **Ray Gunn** → **Resume** (pre-state resume ≈ `2:18`; fixture `viewOffset=138348` ms).
2. While the loading cover is shown, a small progress bar tracks startup; the cover is removed the moment the first frame is ready (no fade/material over video).

- [ ] First frame appears in **< ~3 s** and playback is smooth (engine load ~1 s in GATE).
- [ ] Player route is full-window, sidebar hidden; title + "2026" + badges row visible at top.
- [ ] Badges read **`HDR10`**, **`Direct Play · Original`**, **`AAC stream copy`** (no "Dolby Vision" claim).
- [ ] Picture is HDR (display switches / EDR active); audio plays.
- [ ] **Playback Info** (info button or ⌘I) shows:
  - source `Original part`; endpoint `https://<test-server>…plex.direct:32400/library/parts/26594/1797724200/file.mkv` (host/path only — **no query string, no token**)
  - headers `<redacted: 11 headers>`
  - startPosition ≈ `138.35 s`
  - container `mkv`, video `hevc 4K main 10 10-bit`, dynamicRange(plan) `hdr10`, dolbyVision `None`
  - audio `aac 6 ch lc`
  - engine truth: `videoFormat: hdr10`, `videoRoute: loopback`, `audioDelivery: streamCopy`, audioTracks `2`
- [ ] **Pause** (Space or button): picture stops; Playback Info `state: paused`; sync `lastAck` becomes `progress(...)`.
- [ ] **Resume** (Space): continues; a `playing` report is sent immediately.
- [ ] **Seek** by clicking the scrub bar (e.g. mid-item): lands at target; `lastReport` shows a `playing`/`paused` report at the new time.
- [ ] **±10 s buttons** and **←/→ (5 s)**, **J/L (10 s)** work; **K** and **P** toggle play/pause.
- [ ] **F** enters native window full-screen; **Esc** exits full-screen (a second Esc/Back leaves the player). The full-screen button in the chrome does the same.
- [ ] Resume position on re-open: press **Back** (stops playback), open Ray Gunn again → **Resume** starts at the last reported position (not 0).

## 2. Interstellar (`1823`) — AV1 + Opus original

- [ ] Resume from its saved offset (~`1:15:02`, fixture `4502000` ms); first frame < ~3 s.
- [ ] Badges: **`HDR10`**, **`Direct Play · Original`**; Playback Info: container `mkv`, video `av1 4K main 10 10-bit`, audio `opus 6 ch ma`, `videoRoute: loopback` (or software if the hardware AV1 decoder is unavailable — record which), `audioDelivery: bridged` or `streamCopy`; no error.
- [ ] Pause/resume/seek work; no "Dolby Vision" badge.

## 3. Clone Wars (`20117`) — VC1 + TrueHD → software route

- [ ] Resume (~`0:03:15`, fixture `195852` ms); first frame appears (software decode may take a moment longer than Ray Gunn; startup bar shows `Selecting playback route…` → `Building playback session…`).
- [ ] Badges: **`SDR`**, **`Direct Play · Original`**, **`TrueHD → PCM`** (or `TrueHD bridged` if the engine reports `.bridged` — record which).
- [ ] Playback Info: video `vc1 1080p advanced 8-bit`, audio `truehd 6 ch`, **`videoRoute: software`**, `audioDelivery: decoded` (or `bridged`), `backend: software`; audio is audible (PCM, not bitstream).
- [ ] Pause, resume, seek, ±10 s all work on the software route (seek may hold briefly then land).
- [ ] Media keys / Now Playing work on this route (see §6).

## 4. The Crossing (`1142`) — resume, markers, timeline heartbeat

- [ ] Resume starts at ~`18:02` (`viewOffset=1082000` ms; pre-state after §12 is restored to that).
- [ ] Scrub bar shows **marker ticks**: amber tick at intro (`~1:00`, 60,414 ms) and white tick at credits (`~41:58`, 2,518,251 ms).
- [ ] Open Playback Info → **Watch-state sync**: `reportsSent` increases about **every 10 s** while playing (`lastReport` moves to the current ms; `lastAck` shows `progress(viewCount: …, viewOffset: …)`).
- [ ] **Pause** → an immediate `paused` report (Playback Info `lastReport: paused@…`).
- [ ] **Seek** while playing or paused → an immediate `playing`/`paused` report at the new position.
- [ ] If a rebuffer/stall occurs, no reports are emitted during recovery (reports resume only after the playhead moves again).
- [ ] Near the end do **not** let it cross the 95 % threshold here (that is §8); press **Back** at a mid position.

## 5. Picture in Picture (Ray Gunn + Clone Wars)

- [ ] Ray Gunn: the PiP button in the chrome is **enabled**; click it (or **⇧⌘P**) → system PiP window opens, playback continues, badge **`Playing in Picture in Picture`** appears.
- [ ] Returning to the app restores the inline player; stopping PiP closes the window and removes the badge.
- [ ] Clone Wars (software route): PiP also starts and shows engine-rendered captions if subtitles are on (engine-native PiP captions; Amberclad's own cue overlay is Phase 3).
- [ ] With no media playing, PiP is disabled.

## 6. macOS Now Playing + media keys

- [ ] While Ray Gunn plays, Control Center › Now Playing shows title (Ray Gunn), artist/year, artwork, elapsed/total and a live progress bar.
- [ ] Hardware/software media keys Play/Pause toggle the engine's playback; skip ±10 s (if the keyboard exposes them) moves the playhead by the engine's remote skip interval.
- [ ] Pause from Control Center updates the player chrome.
- [ ] Repeat on Clone Wars (software route — engine-owned `ownsSoftwareNowPlaying`).
- [ ] After Back/stop, the Now Playing card is cleared.

## 7. Back stop behaviour (final `stopped`, listener closed, sidebar restored)

During Crossing playback at a mid position (~30–50 %):

- [ ] Press **Back** / **⌘[** (or More › Stop & Back). The player pops to the exact previous screen, sidebar returns.
- [ ] `$LOG` / diagnostics shows the final stopped report / Playback Info had shown `stopped@<ms>`; check:
  ```sh
  tail -25 "$DIAG"
  python3 docs/phase-2/scripts/smoke-watch-state.py show 1142   # viewOffset should equal the stopped position
  ```
- [ ] Session disappears from server `/status/sessions` (checked via Plex Web dashboard / `amberprobe get /status/sessions`).
- [ ] `lsof -iTCP -sTCP:LISTEN -P -n | grep Amberclad` prints **nothing** after stop (see §11 for the while-playing check).
- [ ] Pressing **Esc** from full-screen exits full-screen first; Esc again (or ⌘.) stops and returns.

## 8. Finish ep 1142 — exactly-once completion + restore

Complete **once** via the threshold path (do not press Mark Watched):

1. Open The Crossing ep `1142`, let it play or seek to **~97 %** (e.g. scrub to `41:35` ≈ 2,495,000 ms; threshold = 95 % = `2,444,946` ms).
2. Wait ≥ 12 s (one heartbeat) or pause/resume so a `playing` report past the threshold is sent.
3. Open Playback Info → Watch-state sync: `lastAck` should show **`complete(viewCount: 2)`**, `completionHandled: true`, `scrobbleSent: false` (never both paths).

- [ ] `python3 docs/phase-2/scripts/smoke-watch-state.py show 1142` → `viewCount = 2` (**pre 1 + 1**, exactly once), `viewOffset = None`.
- [ ] Plex Web: The Crossing S2E18 shows a single new play (watched ✓); no duplicate count on refresh.
- [ ] Wait another 15 s of playback / press Back: `viewCount` stays **2** (no duplicate completion from continued heartbeats or scrobble).
- [ ] Try the same on a fresh session (reopen ep 1142 at ~97 %): first report past threshold is `ignore` → refetch sees count unchanged only if not already completed; with viewCount already 2 and a new session at 97 %, refetch shows unchanged? **Record what happens** — expected no additional count beyond one per logical session (the tracker scrobbles only if `viewCount` did not bump). If it counts a rewatch, record the observed ack sequence in §13.
- [ ] Press **Back** to leave the player.

### Restore ep 1142 (required)

```sh
# Restores viewCount=1 and viewOffset=1082000 (the recorded pre-smoke state).
python3 docs/phase-2/scripts/smoke-watch-state.py restore-1142
```

Expected output ends with `RESTORE OK` and:

```
  viewOffset: 1082000 ms
  viewCount: 1
```

- [ ] Plex Web: The Crossing S2E18 is **not** shown as newly watched by this restore (it was already watched pre-smoke); Continue Watching for the admin shows it at ~18:02.
- [ ] Note: `lastViewedAt` is re-stamped by the restore writes (unavoidable server side-effect; only drives On Deck ordering). If the canonical unwatched Phase 0 state is wanted instead, run `restore-1142 --view-count 0`.

## 9. Failure path — network pull → failure card → Try Again

1. Start Clone Wars or Interstellar (or pick an unwatched title) with the network reachable so the plan resolves; to force a load failure, **disable Wi-Fi/Ethernet immediately after pressing Play** (before first frame), or disable networking first and press Play on a title whose Detail page was already loaded.
2. Observe the failure card: engine-classified headline, redacted detail message, bullets for plan warnings, buttons **Try Again**, **Copy Diagnostics**, **Back** (plus **Switch Version** / **Lower Quality** when ranked fallbacks exist).

- [ ] Failure card appears instead of a silent black screen; text contains no token/headers.
- [ ] **Copy Diagnostics** pastes a report that shows `FAILURE kind: …`, plan endpoint host/path only, and no `X-Plex-Token`/token value.
- [ ] Re-enable the network → **Try Again** → playback starts; it resumes at the plan's start position (resume offset), **never 0**, and no zero-position timeline report was sent (`show 1142`/other item's `viewOffset` is unchanged or only updated after real progress).
- [ ] Multi-candidate behaviour (optional): pulling the network during a mid-playback stall triggers the watchdog (`reloadAtCurrentPosition` once → one fresh plan → failure card if still stalled); no progress reports are sent during recovery.

## 10. Quit during playback — best-effort `stopped`

1. Start Crossing ep `1142` at a mid position (e.g. ~25 %), let it play ≥ 12 s (heartbeat), then **⌘Q** while playing.

- [ ] `python3 docs/phase-2/scripts/smoke-watch-state.py show 1142` shows `viewOffset` within a few seconds of the last playhead (~last heartbeat / last position), and no `viewCount` bump when below threshold.
- [ ] `/status/sessions` no longer lists the app after the process exits.
- [ ] Restore ep 1142 again after this test (§8 restore).

## 11. Sandbox, listener and token checks

While **playing** (e.g. Ray Gunn or Crossing):

```sh
# 1. Listener while playing
lsof -iTCP -sTCP:LISTEN -P -n | grep Amberclad
PORT=$(lsof -iTCP -sTCP:LISTEN -P -n | grep Amberclad | awk '{print $9}' | sed 's/.*://' | head -1)
echo "port=$PORT"

# 2. Token-prefixed paths: no unauthenticated endpoint answers
for path in / /status /playlist.m3u8 /master.m3u8 /index.m3u8 /playlist /seg0.ts; do
  printf "%-16s -> HTTP %s\n" "$path" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:$PORT$path)"
done
curl -s --max-time 2 "http://127.0.0.1:$PORT/" | head -c 200; echo

# 3. Sandbox denials / validation faults since launch
log show --last 15m --style compact --predicate \
  '(process == "Amberclad") AND (eventMessage CONTAINS[c] "deny" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "validation" OR eventMessage CONTAINS[c] "code signature")' \
  | tail -20

# 4. No token in URLs / logs
grep -c "X-Plex-Token=" "$DIAG" "$LOG" 2>/dev/null
grep -ciE "(X-Plex-Token|token)=" "$DIAG" "$LOG" 2>/dev/null
log show --last 15m --style compact --predicate 'process == "Amberclad"' | grep -c "X-Plex-Token="
```

Then press **Back** (stop) and re-run `lsof -iTCP -sTCP:LISTEN -P -n | grep Amberclad`.

- [ ] `lsof` while playing shows `Amberclad … TCP *:<PORT> (LISTEN)` (wildcard engine listener — accepted; ephemeral port).
- [ ] Every token-less path in step 2 returns **HTTP 404/403/400** (never 200 and never a playlist/segment). The engine's real endpoints live under a random 128-bit path token that is only generated inside the engine (`HLSLocalServer.pathToken`).
- [ ] `lsof` after **Back**/stop returns **nothing** (listener closed on teardown; if PiP is active the session is still alive, so stop PiP first).
- [ ] Sandbox query returns **no denials / validation faults**.
- [ ] `grep -c "X-Plex-Token="` on diagnostics and stdout logs returns **0**; the `log show … | grep -c` returns **0**; Playback Info + Copy Diagnostics contain no token header/value and no query string on the plan endpoint.
- [ ] In Plex Web / server logs, the playback request arrived with `X-Plex-Token` in headers only (no `X-Plex-Token` in asset URLs).

## 12. `continuing` flag on `stopped` (live verification — unverified on PMS 1.43.6)

Amberclad sends `continuing=1` on a `stopped` report below the threshold and `continuing=0` at/after the threshold. The server's interpretation of this field on `stopped` has not been measured live. Record actual behaviour:

**A. Below threshold**
1. Play Crossing ep `1142` from ~10 %, let it play ≥ 12 s, press **Back** at ~40–50 %.
2. Capture:
   ```sh
   python3 docs/phase-2/scripts/smoke-watch-state.py show 1142
   ```
- [ ] Server keeps `viewOffset` at the stopped position and the item appears in Continue Watching / On Deck in Plex Web.
- [ ] In Playback Info before stopping, `lastReport` was `stopped@…` at that position (state "stopped"). Record ack/result in §13.

**B. At/after threshold**
1. Play ep `1142` from a fresh open, seek to **~97 %** (2,495,000 ms), wait for the `playing` report → `complete` ack (viewCount bumps, offset cleared), then press **Back** during continued playback.
2. Capture:
   ```sh
   python3 docs/phase-2/scripts/smoke-watch-state.py show 1142
   ```
- [ ] Server keeps `viewOffset = None` and `viewCount` at the single incremented value; ep `1142` does **not** appear in Continue Watching (and no extra count).
- [ ] Record whether the stopped report was dropped (expected near-end behaviour) and whether Plex Web's On Deck / Continue Watching treats `continuing=0` as "not continuing". If the server behaves differently, write it under Results — it decides whether `continuing` stays or is dropped/asserted differently in Phase 3.

Restore ep 1142 after §12 (§8 restore). Also note §12-A leaves `viewOffset` at the tested position before restore.

## 13. Results log

| Section | Check | Expected | Observed | Pass? |
| --- | --- | --- | --- | --- |
| 0.2 | ep 1142 pre-state | viewCount 1, viewOffset None, lastViewedAt 1798174026 | | |
| 1 | Ray Gunn resume 2:18, HDR10 badges, loopback | first frame < 3 s; HDR10 · Direct Play · Original · AAC stream copy | | |
| 2 | Interstellar AV1/Opus | HDR10; loopback or software (record) | | |
| 3 | Clone Wars VC1/TrueHD | SDR · Direct Play · Original · TrueHD → PCM (or bridged); route software | | |
| 4 | Crossing resume 18:02 + markers + heartbeat | ticks at ~1:00 / ~41:58; 10 s heartbeat; immediate pause/seek | | |
| 5 | PiP Ray Gunn + Clone Wars | enabled, window opens, badge, restore, stop | | |
| 6 | Now Playing + media keys (both routes) | card/artwork/elapsed; keys toggle | | |
| 7 | Back → final stopped, sidebar back, listener closed | stopped@ms; no listener | | |
| 8 | Finish ep 1142 | viewCount 1→2 exactly once, viewOffset None, scrobbleSent false | | |
| 8 | Restore ep 1142 | viewCount 1, viewOffset 1082000 (`RESTORE OK`) | | |
| 9 | Failure card → Try Again | classified card, redacted diagnostics, resumes at start position | | |
| 10 | Quit during playback | viewOffset ≈ last playhead, no count bump | | |
| 11 | Listener / token / sandbox / logs | wildcard listener; token-less paths 404; closed after stop; 0 denials; 0 token leaks | | |
| 12 | `continuing` flag live check A/B | record actual server behaviour | | |

## 14. Explicitly outside this smoke

- **Plex HLS conversion** (Settings › Playback › "Allow Plex HLS conversion (experimental)"): gated and off by default; requires a separate `start.m3u8` / decision smoke before it can be enabled in UI. Do not enable it for this pass.
- **Dolby Vision live matrix**: no DV/P7 fixture on the test server; covered by planner/badge unit tests only.
- Subtitle cue overlay, mini player, theater, play queues/autoplay-next, skip-intro/credits buttons, trickplay, downloads, Home-user switching.
