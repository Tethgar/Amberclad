# Phase 4 — Watch-state sync hardening increment

**Date:** 2026-12-25. **Scope:** Waves A (Steps 1–5), B (Steps 6–10), and C (Steps 11–15).
**Status:** all steps landed; `swift test` 248 green; `xcodebuild` Debug builds with zero Swift
warnings; the live S1–S17 smoke matrix is human-run ([SMOKE.md](SMOKE.md)) and owed; its
second client (Q9) is **Plex Web in a browser** on the same Mac — no second Amberclad build is
needed; the S10 Home-user switch is deferred (Q10).

## 1. What landed, by wave

### Wave A — durable core (Steps 1–5)

- **PlaybackKit/PlexKit:** `PlaybackMarker` `Codable`; `PlexServerClient.watchStateItem` (`GET
  /library/metadata/{key}?skipRefresh=1`, header-only token), `serverPrefs()`, timeline ack XML
  parser, `PlexWatchState` projection (`PlexWatchState.swift`, `PlexTimeline.swift`).
- **SyncKit:** `PlaybackSyncTracker` `Snapshot`/restore, `SyncCommand` identity + `.unscrobble`,
  `noteExternalViewCount`; `SyncOutbox.swift` (outbox model + coalescer), `SyncRetryPolicy.swift`
  (`RetryPolicy`, `SyncTiming`), `SyncStatus.swift`, `WatchStateMirror.swift`
  (`WatchStateMerge.effective`), `HistoryModels.swift` (`HistoryMerger`), `ExplicitIntent.swift`
  (`ExplicitIntentRules`, `WatchIntentPlanner`), `OutboxReconciler.swift`, `SyncRecovery.swift`
  (`RecoveryPlan`), `SyncEngine.swift` (actor: sessions, outbox execution, settle/recheck,
  explicit settle/conflict, reconciliation, recovery, scope lifecycle, termination/sleep/wake,
  history), `SyncStore.swift`, `SyncInMemoryStore.swift`, `RemoteMonitorLogic.swift`,
  `SyncTransport.swift` (`SyncFailureClassifier`).
- **AmbercladStore:** `SQLiteConnection.swift` (WAL, synchronous=NORMAL, foreign keys, busy
  timeout, prepared statements), `SQLiteMigrations.swift` (v1 schema, `user_version`,
  `.futureSchema` refuse-writes without touching bytes), `SQLiteSyncStore.swift` (atomic
  `commit`, scoped queries, `wipeScope`), `StoreLocation.swift` (sandbox Application Support).
- **Tests:** tracker snapshot, outbox coalescer (incl. 1,000-tick scale row), retry, mirror
  merge, history, explicit planner, reconciler, recovery, remote monitor logic, engine happy
  paths, engine fault injection (20 tests incl. deterministic seeded fuzz), SQLite store /
  migrations / history / engine-on-SQLite integration.

### Wave B — app rewiring (Steps 6–10)

- **`Amberclad/Sync/PlexSyncTransport.swift`:** `SyncTransport` over `PlexServerClient`
  (timeline with `sessionID`/`clientIdentifier`, `watchStateItem`, `setWatched`) + redacted
  last-ack telemetry.
- **`Amberclad/Sync/SyncCoordinator.swift`:** `@MainActor @Observable`; owns `SQLiteSyncStore`
  + `SyncEngine`, 1 s `step(now:)` pump, per-scope transport registry, crash recovery at
  activation, bounded `deactivate(scope:timeout:)`, reconciliation triggers
  (launch/activation ≥2 s throttle/reconnect/wake/manual), explicit intents, local history
  (`historyItems`, `clearLocalHistory`, `deleteHistoryEntry`), retry/discard, mirror overrides,
  `wipeScope`, `resetStore` (Q14), diagnostics, sleep/wake passthroughs, SSE hint stream
  lifecycle (Step 14). If the database cannot be opened/migrated the subsystem disables itself
  and the app stays usable.
- **`Amberclad/Sync/SyncStatusModel.swift`:** observable projection used by the Sync card,
  sidebar badge, and diagnostics.
- **`Amberclad/Playback/WatchSyncService.swift`:** reduced to a `@MainActor` session adapter
  over the coordinator with a generation token; no internal tick or retry.
- **`Amberclad/Playback/PlaybackCoordinator.swift`:** passes `HistoryItemSnapshot` at start;
  awaits `endSession`; `stopForScopeChange()` stops playback then deactivates/flushes the old
  scope; `prepareForQuit()`/`terminating()`; sleep/wake hooks (`systemWillSleep` feeds
  `.paused`, pauses host, `systemDidWake` resumes); effective-resume planning from the mirror
  merge (local-only label only when the server lacks the position).
- **`Amberclad/AppState.swift`:** activates/deactivates sync around `selectServer`/
  `resetSession`; `effectiveWatchState(for:)`, `isWatched/progressFraction/remainingText`
  read-path helpers consuming `syncMirrorOverrides` (refreshed on loadHome/activation/
  invalidation/explicit transitions); confirmed scoped sign-out wipe (NSAlert); serialized
  reset task awaiting on restore/sign-in/activation (m13); History/Sync card actions; Q14 reset.
- **`Amberclad/AppDelegate.swift`:** `NSApplicationDelegate`; `applicationShouldTerminate`
  fast-paths `.terminateNow` when nothing is live, else runs `prepareForQuit` →
  `prepareForTermination` → bounded `flushForTermination` before replying; sleep/wake observers
  on `NSWorkspace.shared.notificationCenter`, activation on the default center.
- **`Amberclad/AmbercladApp.swift`, `Views/RootView.swift`:** delegate adaptor; single-source
  lifecycle notifications.
- **Views read path:** `DetailView`, `Components` (`PosterCard`/`ContinueCard`), `SearchView`
  use the effective merge instead of raw server metadata. CW/On Deck artwork geometry untouched
  (posterSafe `GeometryReader` + pinned 300×168.75 card).
- **Tests added:** `SyncEngineLifecycleTests` (sleep/wake/termination/crash recovery),
  `SyncEngineScopeWipeTests` (scope-switch block/bounded flush/switch-back/wipe isolation),
  `ScopeWipeTests` (SQLite scoped wipe counts + reopen).

### Wave C — user-visible sync features (Steps 11–13) and close-out (Steps 14–15)

- **Step 11 — explicit intents (single + bulk):** `AppState.setWatched(ratingKey:watched:item:
  then:)` routes through `SyncCoordinator.markWatched/markUnWatched` (engine
  `enqueueExplicit`) — no direct server writes remain; optimistic toast + immediate mirror
  refresh, confirmation via coordinator explicit-row transition invalidation. Bulk
  `setWatched(container:watched:then:)` resolves episode leaves via `children(ratingKey:)`
  (`WatchIntentPlanner.leaves`, show expands through seasons) and enqueues one explicit intent
  per leaf with a count toast; partial failures surface in Sync Status. Call sites updated in
  `DetailView` (action row, episode rows, show poster + season chips), `Components`
  (`PosterCard`/`ContinueCard`, show/season menus), `SearchView` (row + show/season menus).
- **Step 12 — History UI:** new `Amberclad/Views/HistoryView.swift` (merged
  `sync.historyItems()` list, event icons/labels, per-row remove for locally stored rows,
  "Clear local history" with the exact text **"Does not change Plex watch state."**);
  `Route.history`, `ContentArea`, `SidebarView` History row.
- **Step 13 — Sync Status UI:** expanded `SyncStatusModel` (status line, pending/unconfirmed/
  failed/conflict counts, relative last-confirmed, connectivity, remote mode, failed/conflict
  rows, store error); `SettingsView` `syncCard` between Playback and About with Retry/Discard
  (+ Retry all), **Refresh now** (`manualRefresh` + Home reload; Q11 — the manual-reconcile
  surface, no ⌘R), Clear local history, and Q14 disabled state with redacted error + explicit
  **Reset sync database** action; `SidebarView` Settings badge/dot with accessibility label
  (icons-only dot uses the same frame); redacted status-transition `Log.note` lines in
  `SyncCoordinator`.
- **Step 14 — probe-gated SSE hint source (Q1 passed):** `PlexKit/PlexNotifications.swift`
  (`PlexNotificationEvent`, `PlaySessionStateNotification`, `TimelineEntry`, `SSEParser`,
  tolerant decoder, `openNotificationStream`); `SyncKit/RemoteHints.swift` (`HintSource`,
  `SSEHintSource`, `RemoteHintMapper` with own-echo filtering + coarse state,
  `RemoteHintConnection` reconnect loop, 2 s → 30 s backoff reset after connect, `.push` only
  while connected, `.polling` on failure/end/cancellation); engine `setRemoteMode(_:)` and mode
  reset on activation/deactivation. Mapped hints reuse the existing
  `SyncEngine.handleRemoteHint` → `RemoteMonitorState` debounce → `reconcileScope` path (no
  second reconciliation implementation). Coordinator starts/stops the stream with
  activate/deactivate/sleep/wake/reset, generation-guarded mode/hint application. Polling is
  never disabled by the hint source and remains the correctness backstop (SSE carries
  session-state hints only; scrobbles/unscrobbles are invisible).
- **Step 15 — audit + docs:** every §8.3 S-row has a SyncKit counterpart (map below); all
  Step 4 fault-injection tests exist; the deterministic seeded interleaving fuzz already exists
  (`SyncEngineFaultInjectionTests.testSeededInterleavingsNeverProduceTwoCompletionEffects`,
  24 seeds, injected `SeededGenerator` faults, crash/recover mid-run, exactly-one completion
  assertions) — no new fuzz added. Fixtures added under `docs/phase-4/fixtures/`.

## 2. Deviations and verifier-minor dispositions

| Item | Disposition / rationale |
| --- | --- |
| M-A (orphan explicit rows) | Explicit intent rows (`sessionID == nil`) are never orphans; recovery routes pending/sending explicit rows through reconcile-before-send; engine `retry` clears the orphan flag. |
| M-B (coalescer vs live explicit) | Coalescer never overwrites in-flight explicit rows; automatic scrobble is a no-op while an explicit scrobble/unscrobble is live; engine-side suppression also guards completion-shaped timeline rows. |
| M-C (`lastExplicitUnscrobbleAt` kill switch) | Stamp is session-scoped: `beginSession` lifts a past stamp (unless an unscrobble is still live), confirming explicit unscrobble re-stamps anchored at intent time, explicit mark-watched clears it; stamp survives end/recover/deactivation. |
| Base snapshot `lastViewedAt` | Engine base snapshots leave `lastViewedAt` unconstrained (nil); our own timeline writes restamp it server-side while the mirror learns it only from metadata reads, so a captured value caused false conflicts on recovered explicit intents. `viewCount`/`viewOffset` remain conflict signals. |
| m1–m4 | Nil-base merge (`base.viewCount.map{...} ?? true`), removed dead `blockedScopes`, timeline ack only transitions rows still `.sending`, WAL pragma deferred until after `user_version` validation. |
| m5 | Comment at `recover` reconstruction: cleared-history tombstones are ignored; after Clear local history + restart the unwatch stamp is not reconstructed (bounded; only guards auto-completion; new session lifts it; never touches Plex state). History text kept accurate. |
| m10 | Comments at `beginSession` lift and `recover` reconstruction: the rewatch lift is in-memory; a crash after the lift re-derives the stamp from history until the next new session (bounded, not a kill switch). |
| m13 | Sign-out/token-expiry resets are chained in `AppState.sessionResetTask` and awaited at the start of `restoreSession`, `completeSignIn`, `selectServer`, and `activateSyncIfPossible`. |
| m15 | Dead `Format.isWatched/progressFraction/remainingText` helpers deleted from `Components.swift`. |
| m16 | Pending explicit unwatch owns the key: `AppState.progressFraction`/`remainingText` return nil and `PlaybackCoordinator` skips the effective resume while optimistic `.explicit` unwatched mirror is pending. `WatchStateMerge.effective` semantics unchanged. |
| m17 | `AppDelegate` termination task replies `toApplicationShouldTerminate: true` even if `self` vanished. |
| Sign-out flow | `AppState.signOut()` presents an `NSAlert` confirmation; Cancel aborts sign-out and wipes nothing; confirm deactivates/flushes then wipes every known account scope. Token expiry resets without wipe (no confirmation). |
| History per-row remove | Store/engine already supported single-entry `deleteHistory` tombstones (no package addition). Server-synthesized completions have no local row and are tagged "Server-confirmed" instead of showing remove. |
| Bulk leaves | `WatchIntentPlanner.leaves` filters episodes; for a show the app resolves one level of seasons first because `/library/metadata/{show}/children` returns seasons on PMS 1.43.6. |
| Q14 reset | Only exposed/shown while the store is disabled; explicit tap only; closes handle, deletes `amberclad.sqlite` + `-wal`/`-shm` (never moves/renames), recreates v1, re-activates and recovers the last requested scope. |
| SSE debounce | `RemoteHintConnection` intentionally does not reimplement debounce; mapped hints go to the engine's existing `handleRemoteHint`/`RemoteMonitorState` trailing debounce → `reconcileScope`. |
| SSE frames | `PlaySessionStateNotification` decoder accepts both object and array payload shapes, stringified numbers, missing optional fields, and ignores ping/comment/unknown event types. Byte-level line splitting is used for CRLF/blank-line fidelity. |
| Wave C review m1 | SSE reconnect reset ordering fixed: after failures raise the backoff, a stream that connects and then drops waits `baseDelay` again (old ordering slept the elevated delay once). New regression test `testReconnectAfterFailureThenConnectedStreamResetsWait` (fails on the old ordering: `[2, 4, 8]`). |
| Wave C review m2/m3 | Cosmetic no-op toast count and possible near-duplicate History rows documented as known gaps in §5 (no code change this round). |
| Wave C review m4 | `.timeline` frames carry no `clientIdentifier`, so a self timeline hint cannot be echo-filtered; it only triggers an idempotent reconcile. Accepted (PMS emitted zero timeline frames in the probe). |
| Wave C review M1/m5 | Q9 disposition corrected in §1 status and §5 (Plex Web is the designated second client; cross-client rows still owed live); SMOKE §0.1 log ordering matches the code. |

## 3. Verification

| Command | Result |
| --- | --- |
| `cd Packages/AmbercladCore && swift test` | **248 tests, 0 failures** — SyncKit 170, PlexKit 37, PlaybackKit 23, AmbercladStore 18 |
| `xcodegen generate` | project regenerated cleanly (no warning) |
| `xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug -destination 'platform=macOS,arch=arm64' build` | `** BUILD SUCCEEDED **`, 0 errors, only the pre-existing AppIntents metadata note |
| Token grep gate `rg -n "X-Plex-Token\|token=" Packages/AmbercladCore/Sources/AmbercladStore Amberclad/Sync Amberclad/Playback/WatchSyncService.swift` | no matches (tokens live only in header-building code paths in PlexKit / `PlexSyncTransport`) |
| `PlexFixtureDecodingTests.testWatchStateRequestUsesVerifiedPUTContract` | unchanged and passing |
| Live S1–S17 matrix | **not run in this increment** (human-run; see [SMOKE.md](SMOKE.md)) |

Unit coverage added for Step 14: `SSEParserTests` (8: recorded playing fixture, ping/comments,
timeline entry, unknown events, multi-line data/CRLF, header-only request/token-free URL,
stubbed stream frames + HTTP 401) and `RemoteHintTests` (4: own-echo filtering + mapping,
mapping/debounce through engine path, failure fallback to polling + backoff 2→4 and reset,
reconnect wait ordering after a connected stream).

## 4. §8.3 S-row → SyncKit counterpart audit

| S | Counterpart tests (SyncKitTests unless noted) |
| --- | --- |
| S1 | `SyncEngineTests.testSessionStartEmitsPlayingReportAndDeletesRowOn2xx` |
| S2 | `PlaybackSyncTrackerTests.testPauseResumeSeekAreImmediate`, `testStoppedMidItemSendsFinalStoppedReport`, `SyncEngineLifecycleTests.testSleepPausesAndPersistsWithoutPhantomProgress` |
| S3 | `PlaybackSyncTrackerTests.testThresholdCrossingCompleteAckRefetchesAndNeverScrobbles`, `SyncEngineTests.testMayCompleteAckCompleteRefetchesAndDeletesWithoutScrobble`, `testScrobbleEnqueuedOnlyAfterConfirmedNoCompletion` |
| S4 | `PlaybackSyncTrackerTests.testEndedBelowThresholdSendsStopped`, `WatchStateMergeTests.testLocalOnlyShortStopFlagged`, `SyncEngineLifecycleTests.testPrepareForTerminationPersistsStoppedBeforeFlush` |
| S5 | `SyncEngineTests.testExplicitScrobbleSettleConfirmsAndDeletes`, `testExplicitUnscrobbleConfirmsAfterSettle`, `testExplicitConflictWhenRemoteChangedAfterBase`, `testBulkIntentPartialFailureKeepsFailedLeavesVisible`, `ExplicitIntentPlannerTests.testLeavesFiltersEpisodesFromChildren`, `testMarkWatchedOnServerWatchedIsNoOp` |
| S6 | `RemoteMonitorLogicTests.testPollDueEveryTenSecondsWhileActive`, `testHintForActiveKeyDoesNotOverwritePlayhead`, `testHintRequestsHubInvalidation`, `RemoteHintTests.testHintMapsToRatingKeyAndDebounces`, `testHintSourceFailureFallsBackToPolling` |
| S7 | `SyncEngineFaultInjectionTests.testTwoSessionsThresholdRaceCountsOnce`, `testStaleRetryNeverOvertakesNewerSeqForSameKey` |
| S8 | `SyncEngineFaultInjectionTests.testRemoteAlreadyWatchedBeforeOfflineReplayDropsCompletion`, `testOfflineQueueThresholdCrossingProducesSingleCompletion`, `SyncEngineTests.testOfflineEnqueuedRowSentWithOfflineFlagAndOriginalUpdated` (offline playback files are Phase 6) |
| S9 | `SyncEngineLifecycleTests.testPrepareForTerminationPersistsStoppedBeforeFlush`, `testTerminationFlushTimeoutLeavesDurableRow`, `testCrashRecoveryRestoresPlayheadAndFinalizesSession`, `SyncEngineFaultInjectionTests.testInterruptedSessionFinalizedAsStoppedAtPersistedPlayhead`, `testRecoveryNeverReportsZeroPosition` |
| S10 | Not wired (Q10 deferred: Home-user switching UI non-goal). Scope isolation covered by `SyncEngineTests.testHistoryScopeIsolated`, `testStatusCountsScopedAndErrorsRedacted`, `SyncEngineScopeWipeTests.testSignOutWipeLeavesOtherScopesUntouched`, `HistoryLogTests.testInMemoryStoreAssignsPerScopeSeqIsolatesScopesAndCopiesForRestart` |
| S11 | `SyncEngineTests.test403AndTokenExpiredParkScopeKeepingRows`, `testReauthResumesFlush` |
| S12 | `SyncEngineScopeWipeTests` (4 tests), `SyncEngineTests.testScopeDeactivationBlocksOldScopeRows` |
| S13 | `SyncEngineLifecycleTests.testSleepPausesAndPersistsWithoutPhantomProgress`, `testWakeReconcilesBeforeResumingSend`, `RemoteMonitorLogicTests.testPollImmediateOnActivationAndReconnect`, `SyncEngineTests.testTransportFailureBacksOffWithoutLosingRow` |
| S14 | `SyncEngineTests.testLateStopForFinishedSessionIsIgnored`, `testStartedAndStoppedRecordedInOrder`, `PlaybackSyncTrackerTests.testEndedBelowThresholdThenUserExitEmitsOneStoppedReport` |
| S15 | `SyncEngineFaultInjectionTests.testServerRestartMidSessionReconciles`, `testUnknownAckFieldsToleratedAsUnknownAck`, `PlexKitTests/SSEParserTests.testUnknownEventTypeIgnored` |
| S16 | `SyncEngineTests.testExplicitScrobbleSettleConfirmsAndDeletes`, `testMarkWatchedOnAlreadyWatchedIsNoOp`, measured Q5: server scrobble on watched bumps play count; Mark Watched stays a product no-op |
| S17 | `SyncEngineTests.testExplicitScrobbleUnchangedAfterSettleRetriesBoundedThenFails`, `testExplicitConflictWhenRemoteChangedAfterBase`, `SyncEngineFaultInjectionTests.testLostResponseAfterScrobbleCommitNeverDoubleCounts`, `testLostResponseAfterMayCompleteCommitNeverScrobbles`, `SyncEngineFixRoundTests.testConcurrentReconcileConfirmsRowWhileAckIsInFlightLeavesNoZombieRow` |

## 5. Known gaps / risks

- Live S1–S17 remains human-run and owed. **Q9 resolved (2026-12-25): Plex Web in a browser on
  this Mac is the designated second client** — no second Amberclad/QA build is required. The
  live cross-client rows (S7 and the cross-client badge check) still have to be run; the
  own-echo filter is unit-covered (`RemoteHintMapper` drops frames whose `clientIdentifier` is
  this device's; `.playSession` frames carry it, `.timeline` frames do not — a self `.timeline`
  hint can only trigger an idempotent reconcile, accepted). Cross-device `.playSession` frames
  arrive with the other identifier and flow through the normal hint path.
- Home-user switching (S10) is not wired; scope key exists (`serverID`, `userID`) and isolation
  is tested at the store/engine layer.
- Offline downloaded playback (S8) is Phase 6; outbox offline flag/queue replay is covered.
- SSE carries session-state hints only; scrobble/unscrobble is invisible to push. Polling (10 s
  foreground) is the mandatory backstop and must never be removed for correctness.
- `stopped` end-proximity boundary, multi-device conflict resolution, and 429 `Retry-After` are
  unmeasured (Q2/Q6/Q12); defaults follow measured 1.43.6 window rules and retry policy.
- App target has no unit-test target; app-level wiring (SSE lifecycle, NSAlert sign-out, Q14
  reset, Sync card, History route) is verified by build + the human smoke runbook.
- Bulk show/season toasts count requested leaves, not engine-inserted rows: a leaf already in
  the target state is a verified no-op (no write, no row) but is still included in the toast
  count; `enqueueExplicit` returns no per-row result to filter on. Cosmetic; revisit if the
  count matters in practice.
- History can show a near-duplicate "Completed" pair for one item: the local row's ack clock
  and the mirror-synthesized row's server timestamp can differ by a second, and the merger
  dedupes on `(ratingKey, event, occurredAt)`. Clearing local history leaves the
  server-synthesized row by design. Watch during the live matrix (m3); dedupe on
  `(ratingKey, event)` with a timestamp window is the candidate fix if it bites.

## 6. File map (new / primary modified)

- **PlexKit:** `PlexNotifications.swift` (new), `PlexWatchState.swift`, `PlexTimeline.swift`
  (additions), `PlexServerClient.swift`, `PlexModels.swift`.
- **PlaybackKit:** `PlaybackMarkers.swift` (Codable).
- **SyncKit:** `PlaybackSyncTracker.swift`, `SyncOutbox.swift`, `SyncRetryPolicy.swift`,
  `SyncStatus.swift`, `WatchStateMirror.swift`, `HistoryModels.swift`, `ExplicitIntent.swift`,
  `OutboxReconciler.swift`, `SyncRecovery.swift`, `SyncEngine.swift`, `SyncStore.swift`,
  `SyncInMemoryStore.swift`, `SyncTransport.swift`, `RemoteMonitorLogic.swift`, `RemoteHints.swift`
  (new), `WatchPolicy.swift`.
- **AmbercladStore:** `SQLiteConnection.swift`, `SQLiteMigrations.swift`,
  `SQLiteSyncStore.swift`, `StoreLocation.swift`.
- **App:** `Amberclad/Sync/{SyncCoordinator,PlexSyncTransport,SyncStatusModel}.swift`,
  `Amberclad/AppState.swift`, `Amberclad/AppDelegate.swift`, `Amberclad/AmbercladApp.swift`,
  `Amberclad/Playback/{PlaybackCoordinator,WatchSyncService,PlaybackDiagnostics}.swift`,
  `Amberclad/Views/{DetailView,Components,SearchView,HistoryView,SettingsView,SidebarView,RootView}.swift`,
  `Amberclad/Log.swift` call sites.
- **Tests:** `SyncKitTests/*` (incl. new `SyncEngineLifecycleTests`, `SyncEngineScopeWipeTests`,
  `RemoteHintTests`), `PlexKitTests/SSEParserTests.swift`, `AmbercladStoreTests/ScopeWipeTests.swift`,
  plus existing `SyncStoreTests`, `MigrationTests`, `HistoryStoreTests`,
  `SyncEngineSQLiteIntegrationTests`.
- **Docs/fixtures:** `docs/phase-4/SYNC-INCREMENT.md`, `docs/phase-4/SMOKE.md`,
  `docs/phase-4/fixtures/sse-{playing,ping,timeline}-frame.txt`.

## 7. Sign-in identity rotation addendum (2026-12-25)

**Symptom (post-Phase-4, live):** after signing out, "Sign in with Plex" opened the browser
auth page, the user clicked **Sign In**, and the page answered "We were unable to complete this
request." The app stayed on "Waiting for authorization…" until the PIN expired.

**What was measured (live, 2026-12-25):**

- The auth form's Sign In click sends `PUT https://clients.plex.tv/api/v2/pins/link`
  (`code=<pin>`, the browser session's `X-Plex-Token`). For a client identifier that had signed
  in before it returns **HTTP 401 `{"code":1001,"message":"User could not be authenticated"}`**.
  A brand-new client identifier linked **204** with the very same browser token. Reproduced
  across four previously-used identifiers (the app's original one, the Phase-0 probe's, and two
  test identities re-used after a successful sign-in) and eight fresh identifiers that all
  worked. This is a Plex server rule, not a browser/session problem.
- The same PIN linked through the API with an Amberclad device token still answered 204, and
  the app's then-current stored key produced **HTTP 422 `{"code":1096,"message":"The jwk sent
  with this pin was not saved on the device, most likely because its kid belongs to another
  device. Sign in again with a new key"}`** when polled. A fresh keypair for the same client
  identifier polled fine (`authToken` issued).
- `DELETE https://plex.tv/api/v2/users/signout` (identity headers + token) revokes the token
  (204 → token 401 afterwards) but does not clear the identifier's "already used" state.
- Re-registering a new key for a device invalidates account tokens previously issued to that
  device (the old token's `thumbprint` no longer matches).

**Fix (`PlexAuth.createPinChallenge`):** every sign-in now generates a fresh device identity —
client identifier + Ed25519 signing key + key id, re-created together (defaults + two Keychain
writes; a partial failure is repaired by the next rotation) — before creating
the PIN. `PlexAuth.currentIdentity` is a thread-safe snapshot updated at rotation, so
`PlexSyncTransport`, `PlexServerClient`, `signedDeviceJWT` and the timeline `clientIdentifier`
all follow the new identity. `WatchSyncService`/`PlaybackCoordinator` read the identifier
through a live closure (`auth.currentIdentity.clientIdentifier`) instead of capturing it at
launch. A fresh key can never collide with a previous `kid` (the 1096 condition), and a fresh
client identifier always passes the browser link.

**Deviation from PLAN §4.4 ("reuse one identifier forever"):** forced by the server rule
above. The identifier is now stable for a signed-in session (restored across relaunches from
UserDefaults) but rotates on each sign-in. Each sign-out → sign-in enrolls a new "Amberclad"
device entry in the Plex account; old entries remain (no un-enroll API is known — community
reports say removing the device does not clear the key reference), so periodic cleanup happens
in the Plex account's authorized-devices settings if desired. No new-device email was observed
during the sign-in tests.

**Live verification:** re-launch → Sign in with Plex → new identity `56c00a61-…` created, PIN
authorized in the browser ("Thanks! You have successfully signed in.") → `sign-in complete:
account 'Owner'` → Home loaded, sync scope activated/recovered. Signed out via Settings
(confirmation + scoped wipe), signed in again → new identity `f5a2464f-…`, same clean
completion. `swift test` 247/247 green at the time of the fix (SyncKit 169, PlexKit 37, PlaybackKit 23, AmbercladStore
18; no new unit tests: the rotation is Keychain + network bound; covered by the live end-to-end
run), `xcodebuild` zero warnings.
