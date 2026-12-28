# Phase 6 SMOKE — offline downloads (live, human-run)

**Scope:** D0 build/unit gates + launch; D1–D5 original-download lifecycle (complete,
pause/resume, cancel, crash recovery, quit/resume); D6 offline launch (Downloads + offline
Library/Detail from SQLite); D7 Play Offline through AetherEngine; D8 offline HDR/DV/audio on
local files (**BLOCKED** — no DV items on the server, fixtures are local files; same posture as
Phase 5's deferred DV rows — **never passed**); D9 integrity (size/range/SHA-256, Verify on
demand, tamper detection); D10 stale part-key re-resolution; D11 disk-full; D12
permission-denied; D13 multi-part (fixture-dependent; synthetic unit-tested); D14 Plex-Pass
lapse / revoked token / restricted item surfacing (**BLOCKED/PENDING** — requires an
account-state change or a restricted test profile; **never passed** — 2026-12-27: the
restricted-item subcase is since live-verified, see the D14 addendum; Plex-Pass-lapse still
blocked); D15 server unreachable;
D16 entitlement reconcile on reconnect; D17 delete / Clear Finished / sign-out wipe; D18 custom
folder bookmark survival + stale recovery; D19 Compatible variant end-to-end via
`/downloadQueue` (**READY to run** — Step 16 fixtures captured 2026-12-27; media-ready shape
provisional; toggle default **off**); D20 offline watch-state queue → reconnect flush (`offline=1`,
original `updated`; ep 1142 pre/post/restore).

Rules carried from Phase 2/4/5:

- The app plays through the persistent AetherEngine host; **no route change may ever reload the
  surface** (no black flash, no new `load` event, no duplicate sync session) — offline playback
  reuses the same host path.
- Tokens never appear in logs/diagnostics/URLs (`X-Plex-Token` header-only rule); the download
  transport keeps the bearer in-process (no `nsurlsessiond`).
- Watch-state writes use ep 1142 ("The Crossing") with pre-state/restore via
  `python3 docs/phase-2/scripts/smoke-watch-state.py preflight|show 1142` (D20 only; restore
  after).
- **No live server calls are part of the implementation pass**; every row below is human-run
  against the test server or a local-file fixture, after the build gates.

## D0. Build + unit gates + launch

```sh
cd <repo>/Packages/AmbercladCore && swift test
# 654 tests, 0 failures (PlexKit 81, PlaybackKit 257, SyncKit 172, AmbercladStore 31,
# DownloadsKit 113) — see DOWNLOADS-INCREMENT.md §3/§8
cd <repo>
xcodegen generate
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build    # zero compiler warnings
```

Launch with captured stdout/stderr (keep a terminal open):

```sh
APP=~/Library/Developer/Xcode/DerivedData/Amberclad-*/Build/Products/Debug/Amberclad.app
LOG=$TMPDIR/amberclad/amberclad-stdout.log
ERR=$TMPDIR/amberclad/amberclad-stderr.log
pkill -9 -x Amberclad 2>/dev/null
open -n $APP --stdout "$LOG" --stderr "$ERR"
```

Launch log should show `downloads: store ready — amberclad.sqlite` alongside the existing
`sync: store ready` line (schema v2 migrates on first launch; second launch logs no migration).
Sidebar shows the Downloads row; badge 0. stderr empty.

## D1. Download → complete (original, small movie)

1. Open a small movie's detail page → **Download** (actions-row menu).
2. Downloads page (sidebar row): row appears **Queued** → **Downloading** with a % bar and
   `.part` size; sidebar badge increments.
3. On completion: row moves to **Completed** with size + date; poster "Offline" badge appears
   on the detail page and library card; Play Offline plays it (D7).
4. File lands in the container root (`Application Support/Amberclad/Downloads`) or the chosen
   custom folder; name `<Title (Year)> [<ratingKey>] - Original.<container>`.
5. Log: no token/header text; artwork saved under `Amberclad/artwork/`.

## D2. Pause / resume

1. Mid-download, **Pause** on the row: status **Paused**; `.part` stays on disk
   (`Amberclad/.partial/<id>.part`). The in-flight transfer fully stops — no
   further `.part` growth (the transport observes the cancellation and the sink
   is invalidated; fix-round hardening).
2. **Resume**: status returns to Downloading and continues **from the `.part` offset** (not
   from 0) — the resumed bytes total matches the final size; a 206 (not 200) is the wire truth
   (probe if needed; unit-covered).
3. Pause during a **Compatible** row stops polling the queue; resume re-polls (D19).

## D3. Cancel (partial removed)

1. Mid-download, **Cancel**: row disappears; the `.part` file is **deleted** and a
   stale transfer cannot resurrect it (the sink is invalidated; fix-round
   hardening); a Compatible row also DELETEs its queue item (probe/queue list
   shows the item gone).
2. Completed **Delete** removes the final file + row; **Clear Finished** (confirm alert)
   removes every completed file + row; active downloads untouched.

## D4. Crash recovery (kill -9 mid-download)

1. Start a large download; `pkill -9 -x Amberclad` mid-transfer.
2. Relaunch: the row reactivates (**queued** if the `.part` is resumable, else **paused**) and
   the engine **auto-resumes from the `.part` offset** after re-resolving the part key by
   ratingKey (auto-resume on launch is the default preference).
3. Final file completes with the correct size + SHA-256 (no corruption from the kill).

## D5. Quit mid-download → relaunch resume

1. Start a download, quit normally (⌘Q): `prepareForTermination` cancels transfers and
   normalises `downloading` rows (`downloading` → `queued`/`paused`); the `.part` survives.
2. Relaunch: resume continues from the offset (same assertions as D4, via the ordinary quit
   path instead of a kill).

## D6. Offline launch (no network)

1. Disconnect the network (or stop the server — D15 covers the server-stopped variant), then
   relaunch Amberclad.
2. The app reaches `.ready` from the cached session + token vault (log: `restore: offline
   session`); connectivity shows offline; **no sign-in screen**.
3. **Downloads** page opens with completed rows; **Play Offline** works (D7).
4. **Library**: the section grid renders from SQLite snapshots (offline feed); the
   **"Available Offline"** chip narrows to downloaded items; **Detail** pages render from the
   captured snapshot (show pages show empty seasons/episodes — expected, D-13.1); **Home**
   shows the offline card.
5. Without a vault token for the server, expect the sign-in fallback + `.unknown` connectivity
   (known gap; downloads playback unaffected).

## D7. Play Offline (MKV through AetherEngine)

1. With a completed download, **Play Offline** (Downloads row, detail pill, or episode menu).
2. PlayerTopBar shows the **"Offline · Downloaded"** chip; Playback Info (⌘I) shows the same
   chip + the source line ("Playing a downloaded file from this Mac…").
3. Playback renders through the **same** persistent AetherEngine host (no reload/black flash);
   seek/pause/mini/full-screen behave as live (Phase 2/5 rows unchanged).
4. Works **online and offline** alike (the launch carries `downloadID`; the coordinator resolves
   the local-file plan from the snapshot).

## D8. Offline HDR / DV / audio on local files — BLOCKED / PENDING

**Do not mark passed.** No DV items exist on the test server (Phase 0 inventory: zero DV
items; fixture acquisition still in flight), and the downloaded files here are server-original
copies, not the lab fixtures. HDR10/audio-route spot checks on a downloaded HDR title are
optional and non-closing; the DV/HDR matrix rows need the acquisition/lab session (Q8 posture,
same as Phase 5 H3–H10). Revisit after the fixture upload unblocks.

## D9. Integrity (size / range / SHA-256 / Verify / tamper)

1. **Verify** on a completed row (Downloads page): verdict row — file, size and SHA-256 all
   match.
2. **Tamper**: truncate or modify the completed file, then **Verify** → the verdict fails with
   the honest reason (missing / size mismatch / SHA-256 mismatch).
3. Resume arithmetic (206 + `Content-Range` total == `Part.size`, ETag/`If-Range` restart,
   416 handling) is unit-covered (`DownloadRangePolicyTests`/`DownloadEngineTests`); wire
   confirmation was captured by the Step 16 `part-range` probe (206, `Content-Range` total ==
   `Part.size`, two-range concat SHA-256 parity — fixtures/ + DOWNLOADS-INCREMENT.md §8).

## D10. Stale part-key re-resolution

1. Unit-covered: the engine re-resolves the part by `ratingKey` before **every** start/resume;
   a resolver returning a new key is used and the stored `part_key` never rides a request
   (`DownloadEngineTests`).
2. Live (probe `part-key-refresh` — ran 2026-12-27): refetch metadata and compare the part key;
   on ep 1142 the key was **stable** (`keysStable: true`, captured fixture) — re-resolution
   remains the safety net, and the fresh key is what the download uses.

## D11. Disk-full

1. Fill a small disk image (or point a custom folder at a nearly-full volume), enqueue a large
   download: the **pre-check** refuses with "Not enough disk space…" (no row churn), or a
   mid-transfer write failure maps to `diskFull` — the row **fails with the `.part` kept for
   retry** (transient) or fails terminally per the kind; **no final file is ever created on
   failure**.
2. Free space, **Retry**: the download resumes/completes.

## D12. Permission-denied

1. Point the custom folder at a read-only volume (or revoke its bookmark): downloads fail with
   the `permissionDenied` kind + an actionable message; the engine **never silently falls back
   to the container** for existing rows.
2. A dead bookmark shows Settings' "could not be resolved" row + **Reset**; existing rows wipe
   store-side with files orphaned (known gap — clean manually).

## D13. Multi-part item — fixture-dependent

1. Synthetic/unit-covered: one row per part (` (Part i of n)` suffix in the filename), unique
   index per `(ratingKey, media, part, variant)`.
2. Live (needs a multi-part item on the server or a lab fixture): all parts download; offline
   playback plays parts **in order as separate sessions** (no gapless — documented limitation);
   the Downloads page groups them by ratingKey.

## D14. Plex-Pass lapse / revoked token / restricted item — BLOCKED / PENDING

> **Update 2026-12-27:** restricted-item subcase **LIVE-VERIFIED** (addendum below);
> revoked-token subcase covered by existing rows + the Step 16 401 capture; the
> Plex-Pass-lapse subcase remains blocked. D14 overall stays PENDING.

**Do not mark passed.** Requires an account-state change (Plex Pass lapse) or a restricted test
profile that this environment cannot produce. Record only what is feasible: revoking the
server token should surface `.needsAuth`/token-expiry behaviour (existing Phase 2/4 rows) and
downloads keep playing offline; a 403/404 reconcile outcome is unit-covered
(`AvailabilityPolicyTests`). The Step 16 `entitlement` probe verified 200/401/404 (401/404
captured as fixtures); the exists-but-restricted case stays **blocked** — no restricted profile
is observable here. Revisit with a controlled account test.

### D14 addendum (2026-12-27) — restricted item LIVE-VERIFIED

The restricted profile the paragraph above could not produce now exists: managed user
**Test** (`restricted=yes`, `guest=no`, no password; "Older Kid" rating restriction;
library access limited to TV Shows), created 2026-12-27. Evidence was captured with two
new gated probe commands (no data mutation — `as-user` performs only
the standard home-user switch, whose transient session expires server-side): `home-users`
(sanitized profile listing) and `as-user <ratingKey> --user <name>` (switch → per-user
token → single metadata GET; switch/per-user tokens memory-only, never printed or
persisted). Fixtures
published in `fixtures/` (`home-users.json`, `as-user-6972.json`, `as-user-1142.json`).

| Probe (as user) | Item | HTTP | Meaning |
| --- | --- | --- | --- |
| `as-user 6972 --user Test` | "5th Passenger" (Movies) | **404** | **The D14 signal** — the item exists but library access hides it; the user sees the server (fixture: `serverVisibleToUser=true`, `userOwnedServer=false`). |
| `as-user 1142 --user Test` | "The Crossing" (TV Shows) | 200 | Positive control — the rating passes the Older Kid filter; the 404 above is the library-access restriction, not a broken profile. |
| `as-user 6972 --user Guest` | "5th Passenger" (Movies) | 200 | Guest is profile-`restricted` but server access was enabled 2026-12-27 — entitled on the tested item; not a restricted-item source. |
| `as-user 1142 --user User A` / `--user User B` | "The Crossing" (TV Shows) | 200 | Non-admin unrestricted users: full entitlement. |

**Wire-shape finding:** for the library-restricted item PMS answered **404**, not 403
(observed on PMS 1.43.6.11212) — it hides existence. The client cannot distinguish
"restricted" from "removed", and both map to `.remoteRemoved`
(`DownloadRangePolicy.failureKind`, `DownloadEngine.mapEntitlementOutcome`;
unit-covered in `AvailabilityPolicyTests`).
`.restricted` arises at the reconcile layer from 403/401 (the range-failure layer maps
401→`.auth`, 403→`.restricted`); the live capture is 401 only (Step 16 `entitlement`
probe, bad token) — 403 is unit-covered and was not observed on this server.

**Revoked token:** covered by the existing Phase 2/4 rows + the Step 16 401 capture (no
separate live revocation performed). **Plex-Pass lapse:** still **blocked** — Plex Pass
ties to the main account; needs an account-admin change. D14 stays **PENDING** until
that subcase is exercised.

## D15. Server unreachable (server stopped)

1. Stop the server, keep the app running: sync connectivity flips **offline** (truthful
   transport failures); Home shows the offline card; Library/Detail fall back to snapshots on
   reload; Downloads + Play Offline unaffected.
2. Restart the server: reconnect hooks re-activate sync, entitlement reconciliation runs
   (D16), and watch-state flushes (D20 when queued).

## D16. Entitlement reconcile on reconnect

1. With completed downloads, remove an item from the server (or use a restricted probe item):
   on reconnect its row gains the **Removed from server** / **Restricted** badge; the **file is
   kept** (reconciliation never deletes); a size/ETag change shows **Source changed**.
2. Unchanged items reconcile to ok silently; the pass is bounded/throttled (no request storm).

## D17. Delete / Clear Finished / sign-out wipe

1. Row **Delete**: file + row gone (confirm-free, single row). **Clear Finished**: confirm
   alert → all completed files + rows gone; actives untouched; storage summary drops.
2. **Sign-out** (confirmed): downloaded files + rows wipe for the scope across **both** the
   container and custom roots; the confirmation text mentions downloaded files; DB carries no
   token bytes (unit-covered sentinel).

## D18. Custom folder bookmark

1. Settings → Downloads → **Change…**: pick a folder; new downloads land there; **Reveal
   Folder** opens it; the path shows in the card.
2. Relaunch: the bookmark resolves (scoped access starts once per process); downloads resume
   into it.
3. Move/delete the folder outside the app: Settings shows the unresolved message; **Reset**
   returns to the container default (existing rows wipe store-side; files orphaned — known
   gap); no silent container fallback for existing rows.

## D19. Compatible variant end-to-end — READY to run (Step 16 fixtures captured)

**Do not mark passed until this row is human-run.** Step 16 fixtures landed 2026-12-27
([fixtures/](fixtures/README.md)); the media-ready 2xx shape remains provisional and the DV
Profile 5 server-refusal is fixture-blocked. The feature is default **off** until the user
enables it. Run:

1. Settings → Downloads: turn **Allow Compatible (transcoded)** on; the detail/episode menus
   offer **Download Compatible (Beta)** (never for DV Profile 5 items — the menu hides it and
   the engine re-checks before any request).
2. Enqueue: row labelled **"Compatible (transcoded)"**, never "Original"; queue id persists per
   scope; the row polls (processing cadence — media GET 404-during-processing keeps polling per the
captured fixtures; 503 + `Retry-After` clamped 1…300 s is still honoured),
   and on `available` fetches the media through the download transport (size + SHA-256
   validated).
3. Server `error`/`expired` → row **failed** with the server's text; **Retry** restarts the
   queue item; **Cancel** DELETEs the item + removes bytes; a gone item is re-added.
4. Verify against the captured fixtures in [fixtures/](fixtures/README.md) — the decoders were
   tightened to them in Step 16; the media-ready 2xx shape remains provisional, so treat any
   new observation as fixture evidence before trusting it.

## D20. Offline watch-state queue → reconnect flush

1. **Pre-flight (ep 1142 protocol):**
   `python3 docs/phase-2/scripts/smoke-watch-state.py preflight` then `show 1142` — capture the
   pre-state.
2. Offline (server stopped or network down): play ep 1142 (live-cached metadata or a downloaded
   copy), let watch state accrue (progress/scrobble attempts): rows queue with `offline = 1`
   and the **original `updated`** timestamps (unit-covered: `OfflineQueueFlushTests` — exactly
   one completion effect on flush, no duplicate scrobble).
3. Reconnect: the flush sends `offline=1` rows; `show 1142` after — confirm exactly the
   expected effects; **restore** with `restore-1142` per the preflight protocol.
4. The Sync card's connectivity/issue rows reflect the offline window honestly (`.offline`,
   then confirmed).

## Live-probe pass (ran 2026-12-27 — env-gated, after the sub-track commit)

`Tools/AmberProbe` subcommands `part-range`, `part-key-refresh`, `download-queue`, `entitlement`
against `<test-server>:32400` ran under `AMBERCLAD_LIVE_PROBE=1` (macOS + Windows platform
runs; every created queue item deleted — cleanup verified: zero transcode sessions, zero
leftover items). Sanitized JSON landed in [fixtures/](fixtures/README.md) (no tokens, no
`X-Plex-*` values; deep-scanned before publication) and the queue models/tests were tightened
to the observed shapes. Per-item results: [DOWNLOADS-INCREMENT.md](DOWNLOADS-INCREMENT.md) §8
(§7 is the historical open-items record). Remaining: DV Profile 5 server-refusal (no DV items)
and the media-ready 2xx shape (unobserved) stay blocked/provisional.

## Status summary

| Row | Status |
| --- | --- |
| D0 | Gates green in-repo (654/0; build zero warnings); launch pending human run |
| D1–D7, D9–D13, D15–D18, D20 | PENDING (human-run) |
| D8 | **BLOCKED** (no DV items on the server; local-file fixtures only) — never passed |
| D14 | **BLOCKED/PENDING** (needs account-state change or restricted profile) — never passed *(2026-12-27: restricted-item subcase live-verified — see the D14 addendum; Plex-Pass-lapse still blocked)* |
| D19 | **READY to run** (Step 16 fixtures captured 2026-12-27; models tightened; media-ready shape provisional; toggle default off) |
