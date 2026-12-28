# Phase 6 — Offline downloads increment (P0 sub-track)

**Date:** 2026-12-27. **Scope:** the required-P0 offline downloads sub-track per
`downloads-plan.md` (planner 2026-12-27): original-part downloads with HTTP Range resume,
schema v2 + `SQLiteDownloadsStore`, offline launch (cached session + token vault), offline
playback through the existing AetherEngine path, offline watch-state queuing/flush, entitlement
reconciliation, the Compatible (server-transcoded) `/downloadQueue` variant (default **off**),
the Downloads page + item-surface actions, and Settings → Downloads. Steps 1–14 of the plan's
§7 landed in this change; Step 15 (verification gate) ran with this increment; Step 16 (live
probe pass against `<test-server>:32400`) ran as a **separate follow-up** after the sub-track
commit (2026-12-27) — results in §8.

**Status:** Steps 1–14  (this pass = implementation + unit tests +
build; no live server calls); the Step 16 live-probe follow-up landed afterward (captured
fixtures + tightened models + tests). `swift test` **654 green, 0 failures** (PlexKit 81,
PlaybackKit 257, SyncKit 172, AmbercladStore 31, DownloadsKit 113 — baseline 480 + 174 new);
`xcodebuild` Debug builds with **zero Swift compiler warnings**. The live smoke matrix
([SMOKE.md](SMOKE.md), D0–D20) is human-run and **pending**; D8 (offline HDR/DV local files)
and D14 (Plex-Pass-lapse / restricted items) are explicitly **blocked** *(D14's
restricted-item subcase superseded 2026-12-27 — live-verified, see the Addendum at
the end)*; D19 (Compatible
variant) is **ready to run** — the Step 16 probe captured the `/downloadQueue` wire shapes
([fixtures/](fixtures/README.md), results in §8); the DV Profile 5 server-refusal and the
media-ready 2xx shape remain fixture-blocked/provisional.

## 1. What landed, by step

### Step 1 — PlexKit: Codable metadata + part-download request builder

- `PlexModels.swift`: `Encodable` added to `PlexStream`, `PlexMarker`, `PlexChapter`,
  `PlexTag`, `PlexPart`, `PlexMedia`, `PlexMetadata` (symmetric `CodingKeys`, optionals encoded
  only when non-nil — absent keys stay absent); `PlexMetadata` gains tolerant
  `librarySectionID` / `librarySectionTitle`.
- **(new)** `PlexDownloadRequests.swift`: `PlexDownloadRequestBuilder.partRequest(client:partKey:rangeStart:ifRange:)`
  reuses `playbackRequest(forPartKey:)` URL resolution and `PlaybackRequest.forTransport()`;
  `Range: bytes=<start>-` only when `rangeStart > 0`, optional `If-Range`; bearer in headers
  only, never in a URL or a description.
- Tests: `PlexMetadataCodableTests` (fixture round-trips incl. markers/chapters/streams),
  `PlexDownloadRequestTests` cases in `PlaybackRequestTests` (Range/If-Range/identity headers,
  token not in URL, headers not in `description`).

### Step 2 — DownloadsKit target: models, snapshot, pure policies, store protocol, transport seam

- `Package.swift`: new Foundation-only target `DownloadsKit` (depends on `PlexKit` only;
  CryptoKit allowed for SHA-256) + `DownloadsKitTests`; `AmbercladStore` depends on it.
- **(new)** `DownloadModels.swift` (`DownloadScope`, `DownloadVariant`, `DownloadStatus`,
  `DownloadAvailability`, `DownloadFailureKind`, redacted `DownloadError`, `DownloadRecord`,
  `DownloadQueueState`, `DownloadProgress`, `DownloadPreferences` — defaultVariant `.original`,
  compatibleEnabled `false`, autoResumeOnLaunch `true`, maxConcurrent 2 clamped 1…3),
  `DownloadSnapshot.swift` (immutable item capture + `DownloadWatchPolicy`),
  `DownloadPaths.swift` (sanitisation, final/`.part`/artwork relative paths),
  `DownloadRangePolicy.swift` (206/200/416, ETag/`If-Range`, total vs `Part.size`),
  `DownloadStateMachine.swift`, `DownloadIntegrity.swift` (streaming SHA-256 + on-demand
  verify), `DownloadSpacePolicy.swift`, `DownloadStore.swift` + `InMemoryDownloadsStore.swift`,
  `DownloadTransport.swift` (`DownloadHTTPRequest`, `DownloadSink`, `DownloadTransferring`,
  `TransferError`).
- Tests: `DownloadRangePolicyTests`, `DownloadPathsTests`, `DownloadModelsCodableTests`,
  `DownloadSnapshotTests`, `DownloadStateMachineTests`, `DownloadIntegrityTests`,
  `DownloadSpacePolicyTests`, `DownloadPreferencesTests`.

### Step 3 — AmbercladStore: schema v2 + `SQLiteDownloadsStore`

- `SQLiteMigrations.swift`: `currentVersion = 2`; `version2Statements` (`downloads` +
  `download_queue_state` + three indexes) run **additively inside the existing migration
  transaction** (`IF NOT EXISTS` keeps a retried migration harmless); v3+ still refused
  (`.futureSchema`).
- **(new)** `SQLiteDownloadsStore.swift`: `public actor` over one connection to the same
  `amberclad.sqlite` as sync (WAL + busy timeout make the second connection safe); every
  statement scope-bound (`server_id` + `user_uuid` in every WHERE); full-row upsert;
  `wipeScope` clears rows **and** `download_queue_state` and returns counts only (the store
  never touches the filesystem).
- `MigrationTests` updated (v2 expectations, fresh→v2, **v1-with-rows→v2 preservation**,
  idempotent reopen); **(new)** `DownloadStoreTests` (CRUD, scope isolation, unique
  `(rating_key, media_index, part_index, variant)` conflict, section query, queue state,
  single-scope wipe, **no token sentinel in DB bytes**).

### Step 4 — DownloadsKit: engine (original-part) + URLSession transport

- **(new)** `URLSessionDownloadTransport.swift`: foreground `URLSession` dataTask + delegate
  writing chunks into `.part` (serial internal queue; ephemeral, no cache/cookies; never logs
  headers). **Not** a background `URLSessionDownloadTask` — the token would be handed to
  `nsurlsessiond` outside the redaction boundary (plan §5 rationale table).
- **(new)** `DownloadEngine.swift`: actor with injected store/transport/fileSystem/
  rootProvider/resolve/artwork/now/sleep. Resume truth is the **`.part` file length**, never a
  column. Before **every** start/resume it re-resolves the part by `ratingKey` from live
  metadata (stored `part_key` is diagnostics only). 200-on-Range → restart; 416 → complete or
  restart; ETag/`If-Range` mismatch → restart; total ≠ `Part.size` → `sizeMismatch` failure
  (no final file); disk-full/permission-denied mapped to `DownloadFailureKind`; bounded
  concurrency (default 2, preference 1–3), one task per id; crash/relaunch recovery
  (`downloading` → `queued` when the `.part` is resumable, else `paused`); SHA-256 on
  completion; atomic `.part` → final rename; artwork captured before the terminal upsert.
- Tests: `DownloadEngineTests` with `ScriptedDownloadTransport` + fake filesystem/clock/sleeper
  (complete, pause/resume offset, crash auto-resume, cancel removes part, **stale part-key
  re-resolution**, 200-restart, 416, ETag change, size mismatch, disk full, permission denied,
  bounded concurrency, delete/clearFinished, wipe file list, artwork); **(new)**
  `DownloadEngineSQLiteTests` (reopen mid-transfer).

### Step 5 — PlexKit: offline session cache + per-server token vault

- **(new)** `SessionCache.swift`: `CachedSession` (account summary, servers incl. connections,
  home users, sections, active server, last base URL, savedAt) + atomic JSON write; load
  returns nil on missing/corrupt; **no token field**.
- **(new)** `ServerTokenVault.swift`: Keychain-backed per-server token store
  (`serverToken.<serverID>`) with injectable read/write closures for tests; never returns
  another server's token.
- Tests: `SessionCacheTests` (round-trip, atomic write, corrupt/missing → nil, no token in
  JSON), `ServerTokenVaultTests` (in-memory backend isolation).

### Step 6 — App: coordinator, folder bookmark, entitlements, lifecycle

- `project.yml` + `Amberclad.entitlements`: `com.apple.security.files.user-selected.read-write`
  **in both** (container default needs no entitlement; a user-chosen folder needs the
  security-scoped bookmark).
- **(new)** `DownloadLocationStore.swift`: bookmark create/resolve (`.withSecurityScope`,
  regenerate on stale, scoped access started once per process), UserDefaults key
  `amberclad.downloads.location`, container default `Application Support/Amberclad/Downloads`,
  `resolveRoot(kind:)`, `pickFolder()` (NSOpenPanel, main-thread only).
- **(new)** `DownloadsCoordinator.swift` (`@MainActor @Observable` façade mirroring
  `SyncCoordinator`): owns store/engine/location/preferences; observable `records`,
  `activeCount`/`failedCount`, `storageSummary`, `locationState`
  (`.container/.custom/.unavailable(message)`), `storeError` (redacted; subsystem disables
  itself like sync — every method a safe no-op); engine `resolve` built from
  `AppState.serverRequest { fullItem }` + the request builder, artwork from the image loader.
- `AppState.swift`: `downloads` created in init; server switch deactivates then re-activates;
  sign-out wipe covers downloads rows + files (container and custom roots) after confirmation;
  sleep/wake hooks; successful-request reconnect hook. `AppDelegate.swift`:
  `prepareForTermination()` before the sync flush.

### Step 7 — App: offline launch

- `restoreSession()`: on non-token-expiry failure, rebuild account/servers/home-users/sections
  from `CachedSession`, attach per-server tokens from `ServerTokenVault`, provisional
  `activeBaseURL`, `phase = .ready`, sync activation attempted (transport fails truthfully →
  `.offline`); cache + vault written on every successful sign-in/server-select/library load.
  `selectServer` does not clear a cached base until a probe wins. `isOffline` from
  `syncStatusModel.connectivity == .offline`; `offlineSyncClient()`/`playbackClient()` prefer
  the live base+token, else cached base + vault token, else a sentinel base that fails as
  transport.

### Step 8 — Offline playback + watch-state flush

- `PlaybackModels.swift`: `PlaybackLaunch.downloadID: String? = nil`.
- `PlaybackPlanner.swift`: `localFile(url:settings:startPosition:item:…) ` overload reusing
  `ExpectedMediaFacts` projection, P7 policy, and audio/dynamic-range labels so local files get
  the same truthful labels/warnings as server streams.
- `PlaybackCoordinator.swift`: `resolveDownloadPlan` branch when `downloadID` is set (record
  must be completed + file exists; snapshot item + captured `DownloadWatchPolicy`; live client
  when online, offline client otherwise); `private(set) var isLocalPlayback` (set only for
  `.localFile` plans); artwork from downloads; live `serverPrefs` skipped when offline.
  `PlaybackHost.load` needs no branch — `.localFile` already flows through.
- Tests: PlaybackKit `localFile` additions (+3); **(new)** SyncKit
  `OfflineQueueFlushTests` (+2): offline transport → rows carry `offline` + original `updated`;
  reconnect flush sends `offline=1` with exactly one completion effect (no duplicate scrobble).
  **No `SyncEngine` change** — offline is derived from truthful transport failures.

### Step 9 — Entitlement reconciliation on reconnect

- `DownloadsCoordinator.reconcileEntitlements()`: per distinct completed ratingKey,
  `fullItem` → 404 → `remoteRemoved`; 403/restricted → `restricted`; size/ETag drift →
  `sourceChanged`; success → `ok`. **Never deletes files.** Hooked from wake, activation, and
  after a successful request following offline. Drift signal is **byte-size/ETag metadata
  only** (no server-side content hash probe).
- Tests: `AvailabilityPolicyTests` (pure mapping).

### Step 10 — PlexKit: `/downloadQueue` client + models

- **(new)** `PlexDownloadQueue.swift`: `PlexDownloadQueueItem` (id, tolerant status decode —
  unknown values stay raw strings, `DecisionResult` kept as a **raw string**, transcode
  progress/size, error text, media info), request builders + `PlexServerClient` extension:
  `downloadQueue(clientIdentifier:)`, `addDownloadQueueItems`, `downloadQueueItems`,
  `downloadQueueItem`, `deleteDownloadQueueItem`, `restartDownloadQueueItem`,
  `downloadQueueMediaRequest` (token-free `(url, headers)` pair), and
  `downloadQueueMediaAttempt` (one-byte readiness probe; 503 + integer-seconds `Retry-After` →
  `.backpressure`, ready → `.ready(data:)`). Header-only token; media pair never carries the
  bearer in a URL.
- **(new)** `PlexDownloadQueueTests` (`StubURLProtocol`, wire headers asserted): URL
  paths/queries/methods, tolerant status decode, 503+Retry-After, error-text extraction.
  **Fixtures were provisional** at this step (OpenAPI v1.2.5 sketch) — superseded by the
  Step 16 captured fixtures (§8); the suite now loads the published fixtures (20 tests).

### Step 11 — DownloadsKit: Compatible-variant lifecycle + app adapter

- **(new)** `DownloadQueueClient.swift` (protocol: `ensureQueue`/`addItem`/`itemState`/
  `deleteItem`/`restartItem`/`mediaRequest`), `CompatibleQueuePolicy.swift` (pure: poll
  intervals 5/10/1 s + 300 s clamp, queue-status → `DownloadStatus` map, `Retry-After`
  handling, DV-P5 block predicate), `DownloadEngine+Compatible.swift` (`enqueueCompatible` —
  **DV Profile 5 rejected before any queue request**; duplicate guard; `partSize` nil until
  the server reports size; `runCompatibleCycle` — queue-id persistence per scope, item
  association, poll-gated by `queuePollAfter`, media probe, then the same byte-fetch machinery
  with Content-Length/SHA-256 validation; `error`/`expired` → failed with server text; gone
  item → re-add; cancel → DELETE item + delete bytes; retry → restart + re-poll; pause stops
  polling).
- **(new)** `Amberclad/Downloads/DownloadQueueAdapter.swift`:
  `PlexDownloadQueueClientAdapter` over `AppState.serverRequest` (candidate failover, winner
  pinning, token-expiry handling apply exactly as elsewhere); `addItem` falls back to listing
  items and matching by ratingKey when the server answers a bare 200; `mediaRequest` pairs the
  token-free media URL/headers with the one-byte attempt probe and discards the probe bytes.
- `DownloadsCoordinator.swift`: adapter created in init, installed via
  `setCompatibleQueueClient` **before every `engine.activate`** (see deviation D-11.9).
- Tests: **(new)** `CompatibleQueueTests` (17): full lifecycle, Retry-After honored + clamped,
  error/expired terminal with server text, gone-item re-add, pause stops polling + resume
  completes, cancel → DELETE, retry → restart, queue id persisted per scope, DV P5 blocked
  before any request, profile-8 not blocked, 5 pure-policy suites.

### Step 12 — App UI: Downloads page, controls, Settings card, route

- **(new)** `DownloadsView.swift` (HistoryView shell pattern): Active section (queued /
  downloading % via `.part` size / paused / failed + error text; Pause/Resume/Cancel/Retry),
  Completed section (size/date/availability badge; Play Offline/Reveal in Finder/Verify with
  verdict row/Delete), storage summary header (used + free), Clear Finished with confirm alert,
  offline banner, empty state.
- **(new)** `DownloadControls.swift`: `DownloadControls` menu button (Download / Download
  Compatible (Beta) — the latter **only** when the preference is ON and the item is not DV P5;
  Play Offline / Remove Download when rows exist) + shared `@MainActor DownloadActions`
  (multi-part enqueue loop, toast wording, newest-record pick) used by every surface.
- `AppState.swift`: `Route.downloads`; `playDownloaded(record:)` (launch carries `downloadID`;
  same push/activate/start pattern as `play`). `RootView.swift`: `.downloads` case.
  `SidebarView.swift`: Downloads row (badge = active + failed, singular/plural-aware hint).
- `SettingsView.swift`: downloads card — location row (path + Change…/Reset, `.unavailable`
  messaging), storage summary, default-variant picker + Compatible toggle (default **off**,
  kept consistent — see D-12.2), Reveal Folder, Clear Finished (confirm).
- `Components.swift`: `PosterCard` optional `downloadedBadge` corner chip ("Offline").
- `DownloadsCoordinator.swift`: `enqueue(item:variant:)` routes `.compatible` →
  `engine.enqueueCompatible` (D-12.1); `removeDownloaded(ratingKey:)`; `progress(for:)`
  (`.part` length vs expected total); `updateLocation()`.

### Step 13 — App UI: download actions + offline surfaces

- `DetailView.swift`: actionsRow gains Play Offline pill (when downloaded) + `DownloadControls`
  menu; poster + episode-still "Offline" badge (`DownloadedBadgeChip`); episode context menu
  gains Download / Download Compatible (Beta) / Play Offline / Remove Download; `load()` falls
  back to `downloads.snapshotItem(ratingKey:)` when the server request fails and a playable
  download exists (seasons/episodes stay empty — server-only; see D-13.1).
- `LibraryView.swift`: client-side **"Available Offline"** chip (filter over loaded items by
  playable rating keys, with its own empty state); `reload()` sources
  `downloads.sectionItems(sectionID:)` snapshots (deduped by ratingKey) when `app.isOffline`
  and the request fails; PosterCard badge pass-through.
- `HomeView.swift`: offline state card (home hubs need the server; downloads and the library
  pages' saved copies keep working).
- `PlayerChrome.swift` (`PlayerTopBar`) + `PlaybackInfoSheet.swift`: **"Offline · Downloaded"**
  chip gated on `playback.isLocalPlayback` (set only for local-file plans — never for server
  streams) + Playback Info source line ("Playing a downloaded file from this Mac…").

### Step 14 — Docs (this change)

- `README.md` status/documents/progress updates; this increment; [SMOKE.md](SMOKE.md)
  (D0–D20); [fixtures/README.md](fixtures/README.md) as a placeholder at this step —
  replaced by the captured-fixture descriptions in the Step 16 pass (§8).

## 2. Deviations ledger

### D-4.x — data-model deviations from the plan's §4 sketch (consolidated)

| # | Deviation | Why / effect |
| --- | --- | --- |
| D-4.1 | Artwork lives at `<root>/Amberclad/artwork/<downloadID>-poster.jpg` / `-backdrop.jpg` (plan §4.2 sketched flat `artwork/poster.jpg` / `artwork/backdrop.jpg`) | The `Amberclad/` namespace separates app-managed files from user-visible media, and the id prefix makes every artwork pair collision-free across rows; `DownloadPaths.artworkRelativePath` owns the layout. |
| D-4.2 | Multi-part final names carry a ` (Part i of n)` suffix (the plan's naming sketch had none) | Without it, two parts of one item would resolve to the same final path; the suffix is clamped (`min(partCount, max(partIndex + 1, 1))`) and only appears when `partCount > 1`. |
| D-4.3 | `PlexDownloadRequestBuilder.partRequest` returns a bare `(url, headers)` tuple and delegates header assembly to `PlaybackRequest.forTransport()` (the plan sketched assembling `identity.headers(token:)` + `Accept: */*` inline) | The tuple keeps the engine's resolve closure terse; `forTransport()` is the single place playback and download requests agree on transport headers; the bearer still rides headers only and never in a URL or description. |
| D-4.4 | `DownloadRecord` carries a typed `snapshot: DownloadSnapshot` and is `Codable + Hashable + Identifiable`; the store persists the snapshot as a JSON BLOB | One typed value gives offline playback a single decode path (item + media/part indices + streams + markers/chapters + watch policy) and keeps records comparable for tests; volatile completion facts (hash/size/dates) stay in columns. |
| D-4.5 | All time fields are `Int` Unix epoch seconds; the engine clock stays `@Sendable () -> TimeInterval` and converts at the boundary | Integer seconds are DB-friendly and match the sync store's conventions; the injected `TimeInterval` clock keeps deterministic tests exact. |
| D-4.6 | `DownloadError` (redacted `LocalizedError` thrown to the UI: `insufficientSpace`/`sizeMismatch`/`itemNotFound`/`invalidTransition`/`storeFailure`/`transferFailure`/`queueFailure`) is distinct from the persisted `DownloadFailureKind` (`diskFull`/`permissionDenied`/`sizeMismatch`/`auth`/`restricted`/`remoteRemoved`/`network`/`serverError`) | The plan conflated "error mapping to `DownloadFailureKind`" with the error surface; separating them keeps every thrown message redacted while the persisted kind stays a stable classification for retries/UI. |
| D-4.7 | The snapshot's watch policy is one Codable `DownloadWatchPolicy` value exposed via a `watchPolicy` accessor (plan §4.2 listed two loose fields) | Offline playback rebuilds the identical threshold/behaviour policy in one decode instead of reassembling fields; the capture happens at enqueue. |

### Step 10 deviations (PlexKit `/downloadQueue`) — four

| # | Deviation | Why / effect |
| --- | --- | --- |
| D-10.1 | Added `downloadQueueMediaAttempt(queueID:itemID:rangeHeader:)` — a one-byte range probe beyond the plan's surface | Lets the app distinguish "still transcoding" (503 + `Retry-After`) from "ready" without streaming; the engine re-fetches through the download transport, which owns Range/If-Range and integrity. |
| D-10.2 | `PlexDownloadQueueTests` assert wire **headers** through `StubURLProtocol`, not just URLs | The header-only bearer rule is the security-critical contract; asserting it on the wire (and that the token never enters a URL) is the test that matters. |
| D-10.3 | `DecisionResult` and queue statuses stay **raw strings** (no enums) | Unknown server values must not break decoding; tolerant status mapping lives in `CompatibleQueuePolicy`, and the raw value is what the UI surfaces. |
| D-10.4 | `Retry-After` parsed as **integer seconds only** (HTTP-date form → nil) | The provisional shapes show integer seconds; a date-form hint degrades to the status poll cadence instead of guessing. |

### Step 11 deviations (Compatible lifecycle) — nine

| # | Deviation | Why / effect |
| --- | --- | --- |
| D-11.1 | The `DownloadQueueClient` protocol has **no `items(queueID:)` method**; gone-item recovery re-adds via `addItem` (the adapter falls back to `downloadQueueItems` + ratingKey match on a bare 200) | Supersedes the earlier "re-associate via `client.items`" direction: one fewer wire dependency, and the re-add path is already exercised by the duplicate guard. |
| D-11.2 | Swift extensions can't add stored properties → surgical `DownloadEngine.swift` additions (`compatibleQueueClient`, `inFlightCycles`) + visibility widening of reused members (`private` → `internal`) | The extension files (`DownloadEngine+Compatible.swift`) need the claim set and deps; `private` is file-scoped in Swift, so reused helpers are internal, not public — the public API surface is unchanged. |
| D-11.3 | `CompatibleMediaRequest.ready` carries `expectedSize` (nil → the item-state transcode size); step 10's `downloadQueueMediaAttempt` returns `.ready(data:)` with no url/headers, so the adapter uses a **two-call shape** (`downloadQueueMediaRequest` for the pair + the 1-byte attempt for readiness) and discards the probe bytes | The probe answers the cheap 503-vs-ready question; the byte fetch always goes through the download transport. |
| D-11.4 | The DV-P5 predicate reads `PlexStream.dolbyVisionProfile == 5` directly (video stream `streamType == 1` first), mirroring PlaybackKit's tolerant projection — no PlaybackKit dependency, not `ExpectedMediaFacts` | DownloadsKit depends on PlexKit only; the predicate must stay pure and dependency-free for tests. |
| D-11.5 | `retryDelay(statusCode:retryAfterSeconds:)` returns **nil unless 503 + hint** (clamped 1…300 s); the caller then applies the status cadence (processing → 5 s, default → 10 s) | A nil hint must not silently become a fixed default — the status cadence is the honest fallback. |
| D-11.6 | `inFlightCycles` claim set (synchronous `insert(record.id).inserted` under actor isolation + `defer` remove) | Overlapping pumps (scheduled re-pump + user-action pump) would otherwise double-poll, and a stale backpressure upsert could clobber a `.downloading` row — the exact bug that failed `testBackpressureHonorsRetryAfterHint` before the fix. All cycle writes go through `freshQueuedRecord` (re-read, only while `.queued`). |
| D-11.7 | Test determinism idiom: engine `sleep` is a no-op + fixed `ClockBox`, `advanceAndPump` drives one cycle at a time (the `queuePollAfter` gate blocks spurious re-pumps); `NSLock` only in synchronous helpers; no `await` inside XCTest autoclosures | The settled "sleeper advances clock" plan couldn't express gated cycles deterministically; this shape does. (`NSLock.unlock` is unavailable from async lexical contexts; `await` in autoclosure args fails to compile.) |
| D-11.8 | Compatible default-OFF is enforced in the **UI** (Step 12), not the engine; the adapter is always installed and the engine never falls back to original bytes when the queue is unavailable | The engine would accept either variant — the UI simply never offers Compatible until the user opts in (live-probe gated, plan §9). "Never original" is a hard engine invariant. |
| D-11.9 | The adapter install is duplicated at `activate(scope:)` **and** `systemDidWake()` | `deactivate()` preserves `compatibleQueueClient` (persistent actor state), so one install would usually suffice — but an offline launch (`prepareOfflineFeed`) never runs `activate(scope:)`, and wake can be the engine's first activation. The setter is idempotent and zero-cost; the comment at the wake site documents this. |

### Step 12 deviations — three

| # | Deviation | Why / effect |
| --- | --- | --- |
| D-12.1 | `DownloadsCoordinator.enqueue(item:variant:)` routes `.compatible` → `engine.enqueueCompatible` | The plain `engine.enqueue` never branched on variant; a compatible row through the plain path would skip the DV-P5 pre-block and queue-id association. |
| D-12.2 | The Settings default-variant picker and the Compatible toggle stay consistent: selecting Compatible as the default switches the toggle on; switching the toggle off resets the default to Original | Avoids a dead "default is Compatible but it's disabled" state; both controls write the same persisted `DownloadPreferences`. |
| D-12.3 | Default-OFF enforcement lives in `DownloadControls` + the episode context menu (gate: `preferences.compatibleEnabled && !isBlockedDolbyVisionProfile5`) | See D-11.8 — the UI is the offering gate; the Settings toggle defaults off as a user preference (readiness ≠ enablement; the Step 16
fixtures have since been captured, §8). |

### Step 13 notes (build-verified; live verification landed later via Step 16, §8)

| # | Note | Why / effect |
| --- | --- | --- |
| D-13.1 | The Detail offline fallback leaves seasons/episodes empty (their empty state renders) | Season/children lists are server-only; a show snapshot still renders metadata/synopsis/poster and the download actions. |
| D-13.2 | The Library offline feed dedupes multi-part rows to one card (ratingKey dedupe) | Paging is meaningless offline; the mirror holds one item card per ratingKey regardless of part count. |
| D-13.3 | Player chips gate on `playback.isLocalPlayback`, set only for `.localFile` plans | The chip can never claim offline for a server stream. |
| D-13.4 | Context-menu `Button` actions are synchronous, so async download work is wrapped in `Task`; shared logic lives in `@MainActor DownloadActions` | Actions row, episode menu, and library surfaces all produce identical toasts and the same multi-part loop. |

### Fix round — independent-verifier findings (post-Step-14)

The first gate pass landed green (644/0); the independent verifier then returned
one Major (blocker) and three Minors. All four are fixed in this round, with new
deterministic tests and no change to the public API surface.

- **Major — cancellation-observing transport + engine/sink hardening.** The
  production `URLSessionDownloadTransport.run` now observes task cancellation at
  every event boundary (and once more after the stream ends): on cancellation it
  stops the URLSession task + session, finishes the delegate stream, and throws
  `CancellationError` — never `sink.didFail(.transport)`. `PartTransferSink`
  gained an `invalidated` flag (the engine calls `invalidate()` on pause/cancel/
  delete/wipe/deactivate) so that **even a transport that does not observe
  cancellation** cannot append to, complete, or fail the `.part` of a paused or
  removed row. The engine tracks `activeSinks` + per-row `transferGenerations`;
  a transfer reports its generation and only the current one clears the
  bookkeeping or finalizes, so a stale writer (superseded by pause/cancel/resume)
  can neither append nor clobber the live task. `classifySetupError` now returns
  an Optional and yields nil for `CancellationError` and `TransferError.cancelled`
  — a cancellation is never recorded as a `.network` failure. This also fixes the
  pre-existing adjacent bug where a dead setup-failure task never left
  `activeTasks` (the pump then skipped the row): bookkeeping is now cleared when
  the generation matches. New `NonCancellableDownloadTransport` double +
  `DownloadCancellationTests` pin the four invariants: (a) no `.part` growth
  after pause, (b) no `.part` resurrection after cancel, (c) a stale generation
  cannot append/finalize after a resume, (d) a cancelled outcome is not a
  `.network` failure.
- **Minor 1 — sentinel test made real.** `DownloadStoreTests`' DB-bytes test was
  vacuous (the sentinel was never written). It now drives a token-shaped
  sentinel through the shared `PlexRedactor` and persists the redacted result,
  asserting the redactor strips it, the bytes stay sentinel-free, and the
  redacted message round-trips faithfully.
- **Minor 2 — upsert scope guard.** `SQLiteDownloadsStore.upsert`'s
  `ON CONFLICT(id) DO UPDATE` could move a row across scopes on a same-id
  collision; it is now guarded by `WHERE downloads.server_id = excluded.server_id
  AND downloads.user_uuid = excluded.user_uuid`, so a cross-scope collision is a
  no-op that leaves the other scope's row intact. New
  `testCrossScopeIdCollisionCannotMoveOrOverwrite`.
- **Minor 3 — `partSize == nil` note.** Recorded in §5: `finalizeCompleted`
  skips the exact-size check when `partSize` is nil (Compatible rows learn their
  total only at queue completion); the hash is still recorded.

### Polish round — residual verifier findings (post-fix-round)

The re-verifier returned PASS-with-minors: three residual Minors in the generation-tracking
code (one pre-existing). All three are fixed in this round — two new deterministic tests in
`DownloadCancellationTests`, no change to the public API surface. A later verifier pass
confirmed all three closed and both tests discriminating, and found one more Minor in the
pruning design these fixes introduced (Minor D below) — also closed, with a test.

- **Minor A — `transferGenerations` bookkeeping leak.** The map was never pruned on
  `cancel` / `delete` / `wipeScope` / `deactivate` (nor when a transfer finished), so it
  accumulated one entry per row id for the engine's lifetime. It is now pruned on all four
  user-action paths (`removeValue` / `removeAll`) and at the generation-matched cleanup sites
  in `handleTransferOutcome` / `handleSetupFailure` (a retry's `beginTransfer` starts a fresh
  generation). **Verified by code review only:** the map is private actor state with no
  existing diagnostics/snapshot hook, and row ids are unique UUIDs never reused through the
  public API, so no behavioral proxy exists — adding public API just for the test was
  explicitly out of scope.
- **Minor B — generation bump timing.** The generation only advanced in `beginTransfer`, so
  an old-generation outcome could still finalize or fail a row across a pause/cancel/resume
  window — most sharply, a gen1 `.throw` reaching `handleSetupFailure` (which gated only
  bookkeeping) could clobber a live gen2 `.downloading` row to `.failed`. Now `pause` advances
  the generation (`retireGeneration`), `startRecord` advances it *before* the resolve await,
  and `handleSetupFailure` gates its **whole** handler on the generation (stale → early
  return); cancel/delete/wipe/deactivate prune instead, which also makes any earlier
  generation stale (`nil != generation`). New test
  `testStaleSetupFailureCannotClobberResumedTransfer`: gen1 holds then throws
  `.http(500, "STALE-GEN1")`, pause, resume with a paced gen2 (206 append + spam to an exact
  total) — the stale throw must not fail the live row, and gen2 completes cleanly.
  Discrimination confirmed: without the gate the test fails with the row `.failed` carrying
  `"STALE-GEN1"`.
- **Minor C (pre-existing) — pause during the resolve await.** `.queued → paused` is a legal
  transition, but `startRecord` did not re-check the row after its resolve await, so a pause
  landing mid-resolve was overwritten by the `.downloading` upsert plus a transfer that had
  no sink yet to invalidate. `startRecord` now re-reads the row after the await and aborts
  when it is no longer startable — no `.downloading` upsert, no transfer. (`.failed` stays
  startable: a transient backoff retry legitimately begins from `.failed`, matching `pump`'s
  eligibility.) New test `testPauseDuringResolveIsNotOverwritten`, built on a gated suspending
  resolver double (`GatedResolveStub`) and a backgrounded `enqueue`: the row stays `.paused`,
  no `.part` is created, and no transfer request is issued. Discrimination confirmed: without
  the re-check the test fails with the row `.downloading` and a recorded request.
- **Minor D (later verifier pass) — generation numbers reused after a prune.** The Minor
  A/B/C fixes prune map entries (user-action paths + generation-matched finishes), but
  `retireGeneration` / `beginTransfer` derived the next number as `(map ?? 0) + 1` from the
  *dict values* — after any prune, numbering restarts at 1 while an older in-flight
  (non-cancellable) transfer can still hold a low number, so its late outcome can **match**
  the new transfer's generation. Verifier's reachable sequence: T2 (gen 2) → pause → resume
  T5 → T5 fails transiently (prunes the entry) → retry renumbers nil→1→2, reusing T2's
  number; T2's late outcome then matches T2′, clears its bookkeeping, and either clobbers
  the row (`.throw` verdict) or leaves it stuck `.downloading` (nil verdict). Sleep/wake
  (`deactivate` → `removeAll`) reaches the same reuse. Production exposure was limited — the
  real URLSession transport observes cancellation, so old outcomes land promptly and are
  stale-rejected before any prune resets numbering — but defending against non-cancellable
  writers is the purpose of this mechanism, so the invariant must hold unconditionally.
  Fix (verifier-specified): an engine-level monotonic counter `nextGeneration`
  (actor-isolated); `retireGeneration` and `beginTransfer` both increment and use it —
  numbers are never derived from dict values, so pruning can never reuse a number. The dict
  still maps rowId → *current* generation for the equality gate, and `nil != generation`
  staleness semantics are preserved. New test
  `testGenerationNumbersAreNeverReusedAfterPrune`: T2 holds (ignores pause's cancellation),
  pause, resume T5, T5 fails transiently (prunes), retry, T2′ (paced to an exact total)
  completes cleanly, then T2's late `.throw` is released. Pre-fix the reused gen-2 number
  matches T2′ → clears its bookkeeping and clobbers the row to `.failed` "STALE-T2"; post-fix
  the outcome is unconditionally stale → rejected at the gate and T2′ completes. The retry is
  driven explicitly (`engine.retry`) because the fixed test clock never reaches the backoff
  epoch — it takes the identical `pump → startRecord → beginTransfer` path a backoff pump
  takes, so the prune-then-renumber reuse is exercised exactly. Discrimination confirmed:
  reverting the counter makes the test fail with the row `.failed` carrying "STALE-T2" and
  never reaching `.completed`.

## 3. Verification

| Command | Result |
| --- | --- |
| `cd Packages/AmbercladCore && swift test` (final gate, post-polish-round-D) | **652 tests, 0 failures** — PlexKit 79, PlaybackKit 257, SyncKit 172, AmbercladStore 31, DownloadsKit 113. Baseline 480 (Phase 5 close) + **172 new**: steps 1–14 contributed PlexKit +41 (steps 1/5/10), PlaybackKit +3 (step 8 `localFile`), SyncKit +2 (step 8 offline flush), AmbercladStore +12 (steps 3/4), DownloadsKit +106 (steps 2/4/9 = 89, step 11 +17); the verifier fix round added DownloadsKit +4 (`DownloadCancellationTests`) and AmbercladStore +1 (cross-scope id collision); the polish rounds added DownloadsKit +3 (stale-setup-failure + pause-during-resolve + generation-reuse-after-prune). **(Step 16 probe follow-up, post-commit: 654/0 — PlexKit 81; see §8.)** |
| Per-step gates during implementation | Steps 1–10 verified with the plan's `T`/`B` commands at each step (recorded in the implementation sessions: PlexKit 79, PlaybackKit 257, SyncKit 172, AmbercladStore 30, DownloadsKit 89 at step 10 close; every `xcodebuild` Debug **BUILD SUCCEEDED**, zero warnings). Step 11 core: `swift test --filter DownloadsKitTests` → **106/0** (89 + 17 `CompatibleQueueTests`). Steps 11 app-side through 13: `B` → **BUILD SUCCEEDED**, zero compiler warnings after fixing two argument-label calls, six unnecessary `await`s, one catch-parameter shadow (`self.error`), one missing `DownloadedBadgeChip()` reference, and three async closures inside synchronous `Button` actions (wrapped in `Task`). |
| `xcodegen generate` churn check | `project.pbxproj` **+37/−2**: the −2 is the AetherEngine `Frameworks` entry regenerated under a new UUID (re-added identically); everything else is purely additive — 5 new app files (`DownloadLocationStore`, `DownloadQueueAdapter`, `DownloadsCoordinator`, `DownloadsView`, `DownloadControls`), the `DownloadsKit` product dependency, and the `Downloads` group. `project.yml` +6 (product dep, entitlement key + comment); `Amberclad.entitlements` +2 (the key). No spurious edits. |
| `xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug -destination 'platform=macOS,arch=arm64' build` | `** BUILD SUCCEEDED **`, zero Swift compiler warnings (only the benign pre-existing `appintentsmetadataprocessor` note). |
| `xcodebuild … clean build` (polish-round gate) | `** BUILD SUCCEEDED **`, zero Swift compiler warnings (same benign `appintentsmetadataprocessor` note only); `DownloadEngine.swift` confirmed recompiled (`SwiftCompile normal arm64 Compiling DownloadEngine.swift`). |
| Token grep gate `rg -n "X-Plex-Token\|token=" Amberclad/Downloads/ Sources/DownloadsKit/ PlexDownloadQueue.swift PlexDownloadRequests.swift SessionCache.swift ServerTokenVault.swift` | Only doc comments stating the header-only rule; no token literals, no token-in-URL patterns. |
| DB-bytes token sentinel | Covered by `DownloadStoreTests.testDatabaseBytesContainNoTokenSentinel`: a token-shaped sentinel is run through the shared `PlexRedactor`, the redacted result is persisted, and no token bytes land in the SQLite file. |
| Live smoke matrix D0–D20 | **PENDING** — human-run ([SMOKE.md](SMOKE.md)); D8/D14 blocked *(D14 restricted-item subcase superseded 2026-12-27 — see Addendum)*, D19 **ready to run** (Step 16 fixtures captured). Sub-track implementation: **no live server calls**; the Step 16 probe ran separately (§8). |

Pre-existing, out of scope: `SyncEngineSQLiteIntegrationTests.swift:120` "variable 'engine' was
never mutated" warning — untouched (predates this track; not a Phase 6 regression).

## 4. Decisions

| Decision | Applied as |
| --- | --- |
| Transport | Custom Range-resuming foreground `URLSession` dataTask behind `DownloadTransferring` — **not** background `URLSessionDownloadTask`: the token would be persisted by `nsurlsessiond` outside the redaction boundary, the system temp file lives in the daemon's container, and resume blobs are opaque/invalidatable. Resume truth = `.part` length; a background transport can be added later behind the same protocol (plan §5 table). |
| Storage shape | One `downloads` table with a `variant` discriminator + queue columns + a per-scope `download_queue_state` table; the downloads store opens the **same** `amberclad.sqlite` as sync (WAL + busy timeout make the second connection safe; `BEGIN IMMEDIATE`, short transactions). `wipeScope` clears queue state store-side. A sibling table was rejected (~30 duplicated columns). |
| Offline launch | `CachedSession` (non-secret) + Keychain per-server token vault → `.ready` with a provisional base URL; the sync scope activates and the transport fails truthfully → `.offline`. A separate "Offline" screen was rejected (would fork routing and the playback/sync stacks). |
| Offline playback hook | `PlaybackLaunch.downloadID` + a `resolveDownloadPlan` branch — the **same** `PlaybackPlanner → EngineLoadPlan → PlaybackHost → AetherEngine` + session/sync path as streaming. A parallel `startOffline(...)` was rejected (would fork the session state machine PLAN §7.1 requires to be shared). |
| Compatible gating | Default **off** in the UI (D-12.3/D-11.8); DV Profile 5 blocked client-side before any request (Plex cannot transcode it); never labelled original; enable only after the live probe captures fixtures (done 2026-12-27 — §8; enabling remains a user choice). |
| Entitlements | `com.apple.security.files.user-selected.read-write` in **both** `project.yml` and `Amberclad/Amberclad.entitlements`; container default needs no entitlement; custom folder via security-scoped bookmark (regenerated on stale; access started once per process). |
| Reconciliation | Reconnect-only, bounded, metadata-only (size/ETag); **never deletes files**; removed/restricted items surface badges, files stay. |
| Test discipline | XCTest only (all 45+ test files); core stays Foundation-only (CryptoKit allowed); app files thin (no app test target — testable logic lives in core); injected clock/sleeper/transport/filesystem; `NSLock` only in synchronous helpers. |

## 5. Known gaps / risks

- **Coarse `.network` mapping:** resolve throws while offline map to `.network` until retries
  exhaust — no per-HTTP-status refinement in the resolve path yet (transient vs terminal is
  decided by the retry budget, not the status).
- **`finalizeCompleted` skips the exact-size check when `partSize` is nil:**
  Compatible rows only learn their total once the server's queue item completes,
  so there is nothing to compare against at finalize; the `.part` is still
  renamed and the SHA-256 recorded. Original-part rows always carry a `partSize`,
  so the size-mismatch guard applies to them.
- **Offline restore without a vault token:** the cached session restores the library, but the
  sync scope cannot activate without a token → connectivity reports `.unknown` and watch-state
  queuing stays unavailable; downloads playback is unaffected.
- **Dead custom-folder bookmark:** a stale/unresolvable bookmark wipes the scope's rows and
  queue state (store-side), leaving the files orphaned on disk until the folder is recovered or
  cleaned manually — the UI offers Reset and never silently falls back to the container for
  existing rows.
- **Multi-part items:** one row per part; offline playback plays parts **in order as separate
  sessions** (no gapless) — a documented limitation, not a defect.
- **Step 9 drift signal is byte-size/ETag metadata only:** `sourceChanged` never proves content
  identity (no server-side hash probe exists to compare against).
- **Detail offline fallback** leaves seasons/episodes empty (server-only; D-13.1).
- **DV/HDR local-file verification cannot close in this pass:** no DV items on the test server;
  the fixtures are local files — SMOKE D8 is blocked (as Phase 5's DV rows were).
- **Compatible API shapes:** were provisional until the Step 16 live probe captured fixtures
  (done 2026-12-27 — §8; models/tests tightened to the captured shapes; D19 ready-to-run).
  Still open: the media-ready 2xx shape (media GET returns 404-during-processing) and the
  DV Profile 5 server refusal (no DV items on the server). Tolerant decoders degrade to
  nil/raw strings rather than breaking.
- **Schema downgrade:** a v2 database opened by a pre-v2 build yields `.futureSchema` (sync
  disabled by design). Rollback = restore a v1 backup, or
  `PRAGMA user_version=1; DROP TABLE downloads; DROP TABLE download_queue_state;`.
- **Two SQLite connections** (sync + downloads) on one WAL file: safe with `BEGIN IMMEDIATE` +
  busy timeout; keep transactions short.
- **No app-target tests:** coordinator/adapter/UI code is build-verified only; every testable
  decision lives in core targets and is unit-tested.
- **Token exposure:** headers only in memory; engine logs redacted; tests assert no token bytes
  in SQLite and no token in URLs/descriptions; the chosen transport keeps the bearer
  in-process (never handed to `nsurlsessiond`).
- **Narrow duplicate-start race during the resolve await (pre-existing; narrowed, not closed):**
  two overlapping pumps can both pass `startRecord`'s post-resolve re-check for the same row,
  because the re-check happens before `beginTransfer` registers `activeTasks`; `pump`'s
  `activeTasks[record.id] == nil` guard narrows the window but does not close it. Verifier
  classified it pre-existing/accepted.
- **`handleSetupFailure`'s stale branch does not re-pump (benign asymmetry):**
  `handleTransferOutcome`'s stale branch calls `pump()` before returning, while the
  generation gate in `handleSetupFailure` simply returns. Benign — a live transfer or a user
  action drives the next pump. Verifier accepted.
- **Cosmetic retry-attempts drift (pre-existing; backoff-only):** the `.downloading` upsert in
  `startRecord` uses the pre-resolve `record` snapshot, so `attempts` can drift by one across
  a resolve-await window. Cosmetic, affects only the backoff ladder; verifier accepted.

## 6. File map (new / primary modified)

- **PlexKit (new):** `PlexDownloadRequests.swift`, `PlexDownloadQueue.swift`,
  `SessionCache.swift`, `ServerTokenVault.swift`.
- **PlexKit (modified):** `PlexModels.swift` (Encodable + section fields),
  `PlexPlaybackRequests.swift` (`forTransport()`).
- **DownloadsKit (new target):** `DownloadModels.swift`, `DownloadSnapshot.swift`,
  `DownloadPaths.swift`, `DownloadRangePolicy.swift`, `DownloadStateMachine.swift`,
  `DownloadIntegrity.swift`, `DownloadSpacePolicy.swift`, `DownloadStore.swift`,
  `InMemoryDownloadsStore.swift`, `DownloadFileSystem.swift`, `DownloadTransport.swift`,
  `URLSessionDownloadTransport.swift`, `DownloadEngine.swift`, `DownloadQueueClient.swift`,
  `CompatibleQueuePolicy.swift`, `DownloadEngine+Compatible.swift`.
- **AmbercladStore (new/modified):** `SQLiteDownloadsStore.swift` (new);
  `SQLiteMigrations.swift` (v2).
- **PlaybackKit (modified):** `PlaybackModels.swift` (`downloadID`), `PlaybackPlanner.swift`
  (`localFile` overload).
- **SyncKit:** no source change; new `OfflineQueueFlushTests`.
- **App – Downloads (new):** `DownloadLocationStore.swift`, `DownloadsCoordinator.swift`,
  `DownloadQueueAdapter.swift`.
- **App (modified):** `AppState.swift` (route, `playDownloaded`, coordinator ownership,
  offline launch, wake/reconnect hooks), `AppDelegate.swift` (termination flush),
  `PlaybackCoordinator.swift` (`resolveDownloadPlan`, `isLocalPlayback`, snapshot artwork/policy),
  `project.yml` + `Amberclad.entitlements` (DownloadsKit dep + entitlement),
  `Views/RootView.swift`, `SidebarView.swift`, `SettingsView.swift`, `Components.swift`
  (PosterCard badge), `DetailView.swift`, `LibraryView.swift`, `HomeView.swift`,
  `Views/Player/PlayerChrome.swift`, `Views/Player/PlaybackInfoSheet.swift`; **(new)**
  `Views/DownloadsView.swift`, `Views/DownloadControls.swift`.
- **Tests (new):** PlexKit — `PlexMetadataCodableTests`, `SessionCacheTests`,
  `ServerTokenVaultTests`, `PlexDownloadQueueTests`; AmbercladStore — `DownloadStoreTests`,
  `DownloadEngineSQLiteTests` (+ `MigrationTests` updates); DownloadsKitTests —
  `DownloadRangePolicyTests`, `DownloadPathsTests`, `DownloadModelsCodableTests`,
  `DownloadSnapshotTests`, `DownloadStateMachineTests`, `DownloadIntegrityTests`,
  `DownloadSpacePolicyTests`, `DownloadPreferencesTests`, `DownloadEngineTests`,
  `AvailabilityPolicyTests`, `CompatibleQueueTests`; SyncKit — `OfflineQueueFlushTests`;
  PlaybackKit — `localFile` additions.
- **Docs:** `README.md`, `docs/phase-6/DOWNLOADS-INCREMENT.md`, `docs/phase-6/SMOKE.md`,
  `docs/phase-6/fixtures/README.md`.

## 7. Live-probe pass — open items (Step 16, separate, env-gated)

> **Step 16 has run** (2026-12-27, after the sub-track implementation) — this section is the
> historical open-items record; the results and per-item mapping are in §8.

Run only with `AMBERCLAD_LIVE_PROBE=1` against `<test-server>:32400` (PMS 1.43.6.11212) using
`Tools/AmberProbe` with the existing owner-only state; **never** in this pass. New AmberProbe
subcommands per plan §8: `part-range`, `part-key-refresh`, the `download-queue` flow, and
`entitlement`. Confirmations needed before Compatible leaves default-off and the provisional
fixtures are replaced ([fixtures/](fixtures/README.md)):

1. Queue wire shapes: status values, raw `DecisionResult` strings, the transcode-session block,
   add/items/delete/restart request+response shapes.
2. The media endpoint honors `Range: bytes=0-0` and answers 503 + `Retry-After` while
   transcoding (vs streaming/erroring); `Retry-After` is integer seconds.
3. `add` returns an item view or a bare 200 (exercises the ratingKey listing fallback).
4. Plex actually refuses to transcode DV Profile 5 (the client-side block is a guard).
5. One queue id per client identifier is stable across sessions.
6. Entitlement probes: bad token → 401; removed/invalid key → 404; restricted text capture.

All captured fixtures must be sanitized (no tokens, no `X-Plex-*` values) before committing.

## 8. Step 16 live-probe result (2026-12-27, after the sub-track commit)

Ran with `AMBERCLAD_LIVE_PROBE=1` against `<test-server>:32400` (PMS 1.43.6.11212) via
`Tools/AmberProbe` — four new env-gated subcommands (`part-range`, `part-key-refresh`,
`download-queue`, `entitlement`); without the variable they refuse to make server calls
(demonstrated). `download-queue` ran twice (macOS default identity + `--platform Windows` to
exercise the decision whitelist); every created queue item was DELETEd — cleanup verified
twice over (`GET /transcode/sessions` → `size:0`, `GET /downloadQueue/1/items` → `size:0`).

### Observed vs. provisional (§7 item mapping)

| # | §7 open item | Result |
| --- | --- | --- |
| 1 | Queue wire shapes | **Confirmed** — queue id at `MediaContainer.DownloadQueue[0].id` (server-level; the cleanup path addressed queue `1` — refines the per-client-identifier guess); add → `AddedQueueItems[{key,id}]`; items → `DownloadQueueItem[{id,key,queueId,status,…}]`; item ids **monotonic** (never reused after delete); statuses `deciding`/`processing`/`error`/`done`; capitalized `TranscodeSession` block (av1→h264, opus→aac, mkv→mp4, `context:"static"`, hw vaapi, progress/size/speed/duration/remaining); item DELETE → **204 empty body**. |
| 2 | Media endpoint Range + 503/Retry-After | **Partially** — `Range: bytes=0-0` → 206 with `Content-Range` total == `Part.size`, `Accept-Ranges: bytes`, ETag present, header-only token accepted, two-range concat SHA-256 == single-range SHA-256 (the integrity model validated live). During processing the media GET returns **404** (not 503 + `Retry-After`); the ready-state 2xx shape is **unobserved** (the 1.5 GB transcode outlasted the bounded 16 s window) → **provisional**; the 503+`Retry-After` path stays honored in code (clamped 1…300 s). |
| 3 | add → item view or bare 200 | **Confirmed** — `AddedQueueItems` item view. |
| 4 | Plex refuses DV Profile 5 | **BLOCKED** — zero DV items on the server (same root as D8); the client-side block remains the guard. Never fabricate. |
| 5 | Queue id stable per client identifier | **Refined** — the queue is server-level (`DownloadQueue[0].id`), not per-client; item ids are monotonic within it. |
| 6 | Entitlement probes | **Confirmed** — valid token+key → 200; bad token → **401**; nonexistent key → **404**. Exists-but-restricted → **BLOCKED** (restricted profile unobservable — the D14 gap). *(Superseded 2026-12-27: restricted profile now exists — managed user **Test**; the `as-user` probe captured HTTP **404** for a Movies item — see the Addendum at the end.)* |

**Platform nuance (new evidence):** the decision honors the platform whitelist — a macOS client
identity gets `status:"error"`, `error:"decisionError"`, `generalDecisionCode:2004`;
Windows/iOS/Android/tvOS identities get the transcode decision with a live `TranscodeSession`.
The Windows `DownloadQueueItem` fixture carries the full `DecisionResult` + `TranscodeSession`
shapes and proves the download queue transcodes (not just copies).

### Sanitization

The server echoes the probe's client identifier in response bodies; the probe now redacts it
(`redactClientIdentifier` + `redactedBodyPreview`), and no `X-Plex-*` raw values or state.json
content land in any fixture or log. Pre-redaction runs had printed the full client identifier
into temp-dir logs/staging — every staged artifact and log was then scanned (account JWT,
client identifier, device private key; values extracted to shell variables, `grep -rlF`
filenames-only, never printed) and scrubbed before publication; the repo scan is clean, and
the transient `TranscodeSession.key` UUID is redacted to `<redacted-session-id>` (deleted
session, zero analytical value; keeps tracked files dash-UUID-free). The 8-char identifier
prefix remains acceptable per the Phase 0 convention.

### Model/test tightening

- `PlexDownloadQueue.swift`: `.done` status added (`isTerminal`/`isInProgress` updated); new
  `PlexDownloadQueueDecision` + `PlexTranscodeSession` decoders (capitalized block);
  `PlexDownloadQueueItem` restructured to the captured shape with the engine-facing
  `ratingKey`/`transcodeProgress`/`transcodeSize`/`errorText` **derived** (the Step-11 adapter
  compiles unchanged); the container decodes all three captured list keys alongside the
  tolerant `id`/`ID`/`Metadata`; `resolvedQueueID` reads `DownloadQueue[0].id` first; the media
  attempt maps the observed 404-while-processing → `.backpressure(nil)` (keep polling), still
  honors 503+`Retry-After`, and labels the 2xx-ready path provisional. Two mid-edit bugs found
  and fixed: the container field was dropped during the restructure, and a local/property name
  collision needed `self.container`.
- `CompatibleQueuePolicy.swift`: `.done → .downloading` mapping + `"done"` label (both
  exhaustive switches updated).
- `PlexDownloadQueueTests.swift` 18 → **20**: loads the published fixtures and pins the queue-id
  location, the `AddedQueueItems` shape, monotonic item ids (2→3), `decisionError`/2004, the
  `TranscodeSession` decode, the 204-DELETE, and media 404 ≠ 503 — plus tolerance for the
  provisional shapes. `CompatibleQueueTests.swift`: `.done` policy assertions.

### Publication + gates

- 9 sanitized fixtures + a describing README in `docs/phase-6/fixtures/` (DV P5
  fixture-blocked + media-ready provisional recorded).
- `Tools/AmberProbe` `swift build` → clean, zero errors/warnings.
- `swift test` → **654/0** (PlexKit 81, PlaybackKit 257, SyncKit 172, DownloadsKit 113,
  AmbercladStore 31 — baseline 480 + 174).
- `xcodebuild` Debug → **BUILD SUCCEEDED**, zero Swift compiler warnings (benign
  `appintentsmetadataprocessor` note only); `PlexDownloadQueue.swift` +
  `CompatibleQueuePolicy.swift` confirmed recompiled. No project-file changes → no
  `xcodegen` regeneration needed.
- D19 ungated to ready-to-run (SMOKE); the Compatible **toggle stays default-off** (user
  preference — readiness ≠ enablement). DV P5 server-refusal + the media-ready shape stay
  blocked/provisional.

---

## Addendum (2026-12-27): D14 restricted-item subcase LIVE-VERIFIED

Supersedes the "exists-but-restricted BLOCKED" claims above (status summary, gate-table
D0–D20 row, §8 probe row 6): the restricted test profile now exists — managed user
**Test** (`restricted=yes`; "Older Kid" rating restriction; TV-Shows-only library
access), created 2026-12-27. Two new gated `Tools/AmberProbe` commands (no data mutation —
`as-user` performs only the standard home-user switch)
captured the evidence — `home-users` (sanitized profile listing) and
`as-user <ratingKey> --user <name>` (switch → per-user token → one metadata GET;
switch/per-user tokens memory-only, never printed or persisted):

- `as-user 6972 --user Test` (Movies item "5th Passenger") → **HTTP 404** — the
  restricted-item signal. **Wire-shape finding:** PMS answered 404 (not 403) for the
  library-restricted item — it hides existence (observed on PMS 1.43.6.11212); the
  reconcile layer maps 404 → `.remoteRemoved` and 403/401 → `.restricted`, the
  range-failure layer maps 401 → `.auth` and 403 → `.restricted` (unit-covered) — the
  observed shape matches both.
- `as-user 1142 --user Test` (TV Shows item "The Crossing") → 200 entitled — positive
  control (the rating passes the Older Kid filter, so the 404 is the library-access
  restriction, not a broken profile).
- Guest → server-visible + 200 after the 2026-12-27 server-access change;
  User A/User B → 200 (non-admin unrestricted).

Published fixtures (evidence captures, not test inputs): `fixtures/home-users.json`,
`fixtures/as-user-6972.json` (Test → 404), `fixtures/as-user-1142.json` (Test → 200
control; library-section UUID redacted per the tracked-files convention). D14 overall
stays **PENDING**: the Plex-Pass-lapse subcase remains blocked (main-account change).
Full matrix in `SMOKE.md` D14 addendum.
