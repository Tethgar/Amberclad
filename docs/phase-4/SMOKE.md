# Phase 4 Live Smoke Matrix — Watch-State Sync Hardening

**Owner:** user (human-run, ~30–45 min). **Server:** `<test-server>:32400` (PMS 1.43.6.11212).
**Watch-state write item:** The Crossing ep `1142` only (captured/restored below).
**Last updated:** 2026-12-25.

> Notes before starting
> - **Polling is the backstop.** The SSE stream (`/:/eventsource/notifications?filters=playing,timeline`)
>   carries session-state hints only; scrobbles/unscrobbles emit nothing. Remote metadata changes
>   surface within ≤ 15 s (10 s poll) even if the stream drops; Settings → Sync shows
>   `Remote changes: Push hints + polling backstop` while connected and `Polling every 10 s` on
>   fallback. Do not treat "push" as a correctness requirement.
> - **Own-echo filtering:** PMS echoes a client's own `PlaySessionStateNotification` back to its
>   `clientIdentifier`; the hint source filters own echoes, so local playback does not self-hint.
> - **Sign-out wipe is confirmed:** Settings → Account → Sign Out shows a modal alert
>   ("Sign Out and Wipe Local Data" / "Cancel"). Cancel signs out of nothing and wipes nothing.
> - Ep `1142` is the only item to mutate. `docs/phase-2/scripts/smoke-watch-state.py preflight`
>   is read-only; `show 1142` prints current shape; restore at the end.
> - **Second client (Q9 RESOLVED 2026-12-25): Plex Web in a browser on this Mac** is the
>   designated second client for cross-client rows (S7 and the cross-client badge check). It has a
>   distinct `X-Plex-Client-Identifier` and its own watch-state view; use it to make/watch progress
>   while Amberclad runs. Steps marked "(Q9: Plex Web)" run against it; a second *Amberclad* build
>   is not required for this matrix.
> - Fault-injection rows are unit-only: see §8. Do not expect to inject HTTP faults live.

---

## 0. Preparation

### 0.1 Build + launch

```sh
cd <repo>
xcodegen generate   # only if project.yml or app file list changed
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build

APP=~/Library/Developer/Xcode/DerivedData/Amberclad-*/Build/Products/Debug/Amberclad.app
LOG=$TMPDIR/amberclad/amberclad-stdout.log
ERR=$TMPDIR/amberclad/amberclad-stderr.log
pkill -9 -x Amberclad 2>/dev/null
open -n $APP --stdout "$LOG" --stderr "$ERR"
```

Keep a terminal open:

```sh
DIAG=~/Library/Containers/com.amberclad.app/Data/Library/Caches/amberclad-diagnostics.log
LOG=$TMPDIR/amberclad/amberclad-stdout.log
```

Launch stdout should show `sync: store ready — amberclad.sqlite` →
`sync: hint stream starting (filters: playing,timeline)` → `sync: scope activated` →
`sync: recovered scope` (hint-stream start is emitted just before the activation log;
the exact interleaving with polling/reconcile is not significant). App launch must not
depend on SSE.

### 0.2 Record ep 1142 pre-state (required)

```sh
cd <repo>
python3 docs/phase-2/scripts/smoke-watch-state.py preflight
python3 docs/phase-2/scripts/smoke-watch-state.py show 1142
```

Record `viewOffset`, `viewCount`, `lastViewedAt` in §9. The script never prints tokens.

### 0.3 Baseline sandbox + token gates

```sh
log show --last 5m --style compact --predicate \
  '(process == "Amberclad") AND (eventMessage CONTAINS[c] "deny" OR eventMessage CONTAINS[c] "sandbox" OR eventMessage CONTAINS[c] "validation" OR eventMessage CONTAINS[c] "code signature")' \
  | tail -20
```

Source token grep gate (expected: only header-building code in PlexKit / transport):

```sh
cd <repo>
rg -n "X-Plex-Token|token=" \
  Packages/AmbercladCore/Sources/AmbercladStore \
  Amberclad/Sync Amberclad/Playback/WatchSyncService.swift
```

Expected matches: none in those paths (tokens are built in `PlexKit` and wrapped by
`PlexSyncTransport`). Also confirm no token patterns in the DB and diagnostics:

```sh
DB=~/Library/Containers/com.amberclad.app/Data/Library/Application\ Support/Amberclad/amberclad.sqlite
strings "$DB" | grep -iE "x-plex-token|token=" || echo "no token patterns in DB"
grep -iE "x-plex-token|token=" "$DIAG" || echo "no token patterns in diagnostics"
```

Record pre-smoke shape from `show 1142` in §9.

---

## 1. S1 — Start playback

1. Home → Continue Watching or Library → an item (prefer Ray Gunn `20082`) → **Resume**.
2. Plex Web dashboard shows the active session within ~10 s; Continue Watching lists the item.
3. [ ] `sync: scope activated` / `hint stream starting` in diagnostics; no errors.
4. [ ] Session visible on Plex Web; local progress starts from the mirror/server resume position.

## 2. S2 — Pause, seek, resume, stop mid-item

1. Play ep `1142` (or `20082`), pause, seek (scrub bar), resume, then **Back** to stop mid-item.
2. [ ] Plex Web / `show 1142` reflects position within tolerance (≤ 2 s) after pause/seek/stop.
3. [ ] No phantom progress while paused/buffering (Playback Info state matches; `show 1142` stable).
4. [ ] Second client (Q9: Plex Web) resumes at the same position — open the item in Plex Web's
   browser player.

## 3. S3 — Cross the watched rule and finish (exactly once)

1. Play `1142` past the 95 % threshold to completion (or seek near the end from an established
   session and let it complete).
2. [ ] Plex Web marks watched; `show 1142` shows `viewCount` incremented **exactly once**
   (threshold auto-complete via `playing` report + explicit scrobble do not both fire).
3. [ ] Continue Watching/Next Up updates; no duplicate scrobble in diagnostics/status.

## 4. S4 — Stop before threshold (including short stop)

1. Start a fresh unwatched item or `1142` after restore; stop before ~2 min / below threshold.
2. [ ] Item stays in progress, not watched; server offset matches the measured storage rule
   (short stops may remain **local-only**; Detail shows "Resume from this Mac" only when the
   server has no offset and this Mac holds the pending short stop).
3. [ ] Home Continue Watching reflects server truth; local-only state is labeled, not promised.

## 5. S5 — Explicit mark watched/unwatched (single, season, show)

1. **Single:** Detail page / poster / card context menu / Search result → **Mark Watched**, then
   **Mark Unwatched**. Confirm Plex Web updates within ~10 s (settle 1.5 s + refetch).
2. **Bulk season:** Show → season chip context menu → **Mark Season Watched** / **Unwatched**.
   **Bulk show:** Show poster (Detail) or poster card/search row context menu → **Mark Show
   Watched** / **Unwatched**. Toast reports the episode count; leaf badges update optimistically
   and confirm in Plex Web / second client (Q9: Plex Web for the cross-client badge check).
3. [ ] No direct server PUTs remain (grep gate §0.3); Sync card counts show pending → 0.
4. [ ] Partial failures (e.g. disconnect mid-bulk) leave failed leaves visible in Settings →
   Sync with Retry/Discard; Retry all works; no duplicate play count for no-op Mark Watched on an
   already-watched item (server scrobble would bump count; product no-op keeps it stable —
   Q5 resolution).
5. [ ] Unwatched clears `viewCount`; local History records `Marked watched` / `Marked unwatched`.

## 6. S6 — Remote mark watched/unwatched from Plex Web

1. With the app open and idle on Home, mark an item watched/unwatched in Plex Web.
2. [ ] Home/Detail reflect the change within ≤ 15 s (10 s poll; SSE is a hint backstop only).
   Settings → Sync shows `Remote changes: Push hints + polling backstop` while streaming.
3. [ ] Trigger an app activation (switch away/back): reconcile happens (throttled ≥ 2 s) and
   Home refreshes; active local playback playhead for the same key is never clobbered (play
   `1142`, mark it watched remotely, verify the local player position is unchanged).

## 7. S7 — Simultaneous playback on two clients near threshold

1. (Q9: Plex Web is the second client.) Plex Web playing while Amberclad plays
   the same item near the threshold: allow both to cross.
2. [ ] Play count rises once per session effect (server last-writer semantics), no duplicate
   from stale retries; outbox drains (Sync card pending 0).

## 8. S8 — Offline/reconnect, remote already watched

> Offline **downloaded** playback is Phase 6 (not in this build). The outbox offline-queue path is
> unit-tested.

1. Disconnect the Mac from the network while playing → sync status shows offline / pending.
2. Reconnect → pending rows flush; if another device already marked the item watched while
   offline, no duplicate scrobble is sent (engine drops the completion; unit-covered).
3. [ ] Outbox ends empty; Sync card connectivity returns Online.
4. Fault-injection equivalents (unit-only): offline replay / remote-already-watched covered by
   `SyncEngineFaultInjectionTests`.

## 9. S9 — Quit / force-crash during playback

1. Play `1142` (or `20082`) for ~30 s, then quit normally (⌘Q). Quit should wait for the bounded
   flush (`terminationFlushTimeout` ≈ 1.2 s) and exit; diagnostics log
   `sync: termination flush ...`.
2. Relaunch → the app recovers the persisted session/playhead (`sync: recovered scope`); Resume
   shows the persisted position; the interrupted session was finalized as `stopped` at the
   persisted playhead (never zero) and flushed; no duplicate timeline/scrobble.
3. Force-crash during playback (Activity Monitor / `kill -9`), relaunch → same recovery; pending
   rows reconcile before resend; no double count.
4. [ ] Resume position within a few seconds of the quit position; outbox empty. Diagnostics show
   `sync: status ...` transitions without tokens.

## 10. S10 — Home users (deferred)

- **Not wired in this phase (Q10 deferred):** the Home-user picker is display-only; scope is
  `(activeServer.id, account.id)`. Do not expect switching. Store/engine scope isolation is
  unit-covered (`testHistoryScopeIsolated`, `testSignOutWipeLeavesOtherScopesUntouched`).
- [ ] Skipped / documented.

## 11. S11 — Token revocation / expiry with pending rows

1. Revoke the app's token in Plex account settings (or let a token expire) while offline rows
   are pending.
2. [ ] Sync pauses (`Sign-in needed` in the Sync card; rows are kept, not dropped); signing in
   again flushes pending state for the same scope.
3. [ ] No secrets/tokens in logs or diagnostics.

## 12. S12 — Switch servers / sign out (scoped wipe)

1. With the scope active (and ideally a pending row or history entries present), Settings →
   Account → **Sign Out**.
2. [ ] A modal confirmation alerts: "Sign Out and Wipe Local Data" / "Cancel". **Cancel** leaves
   the app signed in and wipes nothing.
3. Confirm → playback stops, the old scope flushes with a bounded timeout, credentials clear,
   and the account's scoped SQLite rows are deleted (logs
   `sync: sign-out wipe <server> — sessions N, rows N, mirror N, history N`). Other scopes (if
   any) are untouched.
4. [ ] After sign-out, sqlite has no rows for that scope; other server scopes keep theirs; no
   pending counts appear for the wrong scope.

## 13. S13 — Sleep / wake, network loss, relay-only

1. Play an item, then put the Mac to sleep (`pmset sleepnow` or Apple menu). While asleep:
   [ ] No phantom progress (server offset / `show 1142` stays at the sleep playhead). The app
   stops the hint stream on sleep.
2. Wake the Mac: [ ] `handleWake` reconciles remote changes first (`sync: status ...` / Sync card
   refreshes) then resumes playback if it was playing; the SSE stream reconnects
   (`hint stream starting`, remote mode returns to push when connected).
3. Wi-Fi → Ethernet / VPN loss: [ ] reconnect reconciles; queued rows flush; no stale in-flight
   update clobbers newer state. Relay-only: connectivity visible in Playback Info / Sync card.

## 14. S14 — Quality/version switch and back-to-back items

1. Start an item, switch version/quality (if available) or stop then immediately play another
   item. [ ] One logical session per item; previous item's `stopped` lands before the next
   `playing`; no extra scrobble; playhead preserved across switch.

## 15. S15 — Server restart/update or unknown fields

1. Restart PMS mid-session (or block it briefly). [ ] Client reconnects, surfaces actionable
   errors, tolerates unknown JSON/keep-alive frames (pings/comments/unknown event types ignored),
   and does not corrupt outbox/watch mirrors.
2. [ ] Sync card shows offline/polling fallback, then recovers; no crash.

## 16. S16 — Rewatch an already-watched item

1. Replay a watched item from the beginning to completion.
2. [ ] Server play count follows measured Plex semantics (one increment per completion; no
   duplicate from the previous session); resume/Continue Watching correct; local History shows
   the new play. Explicit Mark Watched on an already-watched item remains a product no-op
   (server would bump count — Q5).

## 17. S17 — Scrobble/unscrobble against delayed metadata (unit-only)

- Fault-injected lag/repeated refetch is **unit-only**:
  `testExplicitScrobbleUnchangedAfterSettleRetriesBoundedThenFails`,
  `testExplicitConflictWhenRemoteChangedAfterBase`,
  `testLostResponseAfterScrobbleCommitNeverDoubleCounts`,
  `testLostResponseAfterMayCompleteCommitNeverScrobbles`,
  `testConcurrentReconcileConfirmsRowWhileAckIsInFlightLeavesNoZombieRow`.
- Live proxy check: toggle Mark Watched/Unwatched and watch Settings → Sync: rows go
  pending → (sent, awaiting confirmation) → drained; a conflicting remote edit marks the row
  conflict with Retry/Discard. [ ] No duplicate scrobble before/after confirmation.

---

## 18. New-surfaces smoke checks (Wave B/C UI)

- [ ] **History route:** Sidebar → History shows merged local events + server-confirmed
      completions; per-row trash removes a local entry (server-confirmed rows show a
      "Server-confirmed" tag); **Clear local history** shows the exact text
      **"Does not change Plex watch state."**; clearing removes rows locally while Plex watch
      state on the server is unchanged.
- [ ] **Settings → Sync card** (between Playback and About): status dot + line, counts
      (Pending / Unconfirmed / Failed / Conflict), connection, remote mode (`Polling every 10 s`
      or `Push hints + polling backstop`), last confirmed relative time, last error (redacted).
      - **Refresh now** triggers a manual reconcile + Home reload (no ⌘R command was added;
        this button is the manual refresh surface).
      - **Retry / Discard** on failed/conflict rows (and **Retry all** if several); rows leave
        the list when resolved/discarded.
      - **Clear local history** matches the History view behavior + explanatory text.
- [ ] **Sidebar badge:** Settings row shows a small danger dot (icons-only) or count badge
      (expanded) when failed/conflict rows exist, with an accessibility label; no layout break in
      the 80 pt rail. Badge clears when rows resolve/discard.
- [ ] **SSE remote-mode indicator:** while streaming connected, Settings → Sync shows remote
      mode push; stop the server/stream → it falls back to `Polling every 10 s` without losing
      polling (status log shows `remote=polling`, connectivity offline then online). Reconnect →
      stream returns and mode shows push again. Lock/sleep tears the stream down; wake restores
      it after reconcile.
- [ ] **Q14 corrupt/future DB card:** with the app closed, corrupt `amberclad.sqlite` (or set
      `PRAGMA user_version` above 1) and relaunch → app still opens/plays; Settings → Sync shows
      "Sync is disabled" + redacted error + **Reset sync database** button only (never
      automatic). Tapping it deletes the DB (+ `-wal`/`-shm`), recreates v1, recovers the active
      scope, and returns the card to normal. Plex watch state is unchanged. (Verify no rename/
      move of the old file.)

---

## 19. Restore ep 1142 (required)

```sh
cd <repo>
python3 docs/phase-2/scripts/smoke-watch-state.py restore-1142
python3 docs/phase-2/scripts/smoke-watch-state.py show 1142
```

Expected restore target: `viewCount = 1`, `viewOffset = 1082000` (default; pass `--view-count 0`
for the canonical unwatched shape), `lastViewedAt` re-stamped (unavoidable).

---

## 20. Results log

| Field | Pre-smoke (recorded) | Post-smoke (recorded) |
| --- | --- | --- |
| `viewOffset` (1142) | | |
| `viewCount` (1142) | | |
| `lastViewedAt` (1142) | | |

| S | Result | Evidence / notes |
| --- | --- | --- |
| S1 Start playback | | |
| S2 Progress events | | |
| S3 Threshold exactly once | | |
| S4 Short stop / local-only | | |
| S5 Explicit single/bulk | | |
| S6 Remote changes + activation | | |
| S7 Two clients (Q9: Plex Web) | | |
| S8 Offline/reconnect | | (offline files Phase 6) |
| S9 Quit/crash recovery | | |
| S10 Home users | deferred (Q10) | |
| S11 Token expiry | | |
| S12 Server switch / sign out | | |
| S13 Sleep/wake/network | | |
| S14 Version switch/next | | |
| S15 Server restart/unknown frames | | |
| S16 Rewatch | | |
| S17 Lagging metadata (unit-only) | unit | |
| History route / Clear text | | |
| Settings Sync card | | |
| Sidebar badge | | |
| SSE remote-mode indicator | | |
| Q14 corrupt/future DB reset | | |
| Sandbox denials | | baseline empty |
| Token grep (source + DB + diagnostics) | | |

## 21. Explicitly out of scope

- Offline downloaded playback (Phase 6), mini player/theater/subtitle overlay (Phase 5), Plex HLS
  ungating, Home-user switching UI (Q10), downloads, watchlist/queues.
- WebSocket notifications (unverified; SSE + polling only).
