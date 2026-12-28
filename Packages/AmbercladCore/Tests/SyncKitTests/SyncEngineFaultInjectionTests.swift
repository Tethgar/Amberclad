import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Step 4: fault injection — lost responses, crashes mid-send,
/// crash points between network and persist, clock jumps, racing sessions,
/// and seeded interleavings. The invariant under test is always M1–M5:
/// no sequence may produce two completion effects.
final class SyncEngineFaultInjectionTests: XCTestCase {
    private typealias D = EngineTestDefaults

    // MARK: - Helpers

    private struct ThresholdFixture {
        var tracker: PlaybackSyncTracker
        var first: SyncCommand
        var scrobble: SyncCommand
    }

    /// Tracker state right after the first past-threshold report was ignored
    /// and the refetch emitted the single automatic scrobble.
    private func thresholdFixture(now: TimeInterval = 1000) -> ThresholdFixture {
        let sid = D.sessionID
        var tracker = PlaybackSyncTracker(scope: D.scope, sessionID: sid, ratingKey: D.key,
                                          durationMs: D.duration, startTimeMs: 2_500_000,
                                          viewCountAtStart: 0, policy: D.policy,
                                          heartbeatInterval: 10, now: now)
        let first = tracker.handle(.started, now: now)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore, now: now)
        let scrobble = tracker.refetchResult(viewCount: 0)[0]
        return ThresholdFixture(tracker: tracker, first: first, scrobble: scrobble)
    }

    private func sessionRecord(_ snapshot: PlaybackSyncTracker.Snapshot,
                               state: SyncSessionState = .active) -> SyncSessionRecord {
        SyncSessionRecord(sessionID: snapshot.sessionID, scope: snapshot.scope,
                          ratingKey: snapshot.ratingKey, state: state, snapshot: snapshot,
                          updatedAt: 1000)
    }

    private func persistedRow(_ rowID: String, kind: OutboxRow.Kind, status: OutboxRow.Status,
                              payload: OutboxPayload, mayComplete: Bool = false,
                              explicit: Bool = false, commandID: Int,
                              base: ServerWatchBase? = ServerWatchBase(viewCount: 0),
                              settleAfter: Int? = nil,
                              sessionID: UUID? = D.sessionID) -> OutboxRow {
        OutboxRow(rowID: rowID, seq: 0, sessionID: sessionID, scope: D.scope, ratingKey: D.key,
                  kind: kind, status: status, payload: payload, mayComplete: mayComplete,
                  explicit: explicit, offline: false, eventEpoch: 1000, commandID: commandID,
                  base: base, attempts: 0, nextAttemptAt: nil, sentAt: 1000, settleAfter: settleAfter,
                  confirmedAt: nil, lastError: nil, createdAt: 1000, updatedAt: 1000)
    }

    private func itemViewCount(_ transport: ScriptedTransport) async -> Int {
        await transport.item(D.key).viewCount
    }

    // MARK: - Lost responses

    func testDuplicateSendIdempotentByServerState() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // establish the session
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)

        // The may_complete report applies server-side, but the response is lost.
        await transport.queueFault(.lostResponseAfterApply)
        await engine.step(now: 1010)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kind, .timeline)
        XCTAssertEqual(rows.first?.mayComplete, true)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 1)
        XCTAssertEqual(rows.first?.nextAttemptAt, 1011)
        let itemAfterLoss = await transport.item(D.key)
        XCTAssertEqual(itemAfterLoss.viewCount, 1, "the lost-response report actually applied")

        // Retry reconciles against server state first: the applied completion
        // is confirmed and the row deleted — the report is never re-applied.
        await engine.step(now: 1011)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "no scrobble after the server already completed")
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "started + the completed report; never resent")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    func testLostResponseAfterScrobbleCommitNeverDoubleCounts() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: 2_500_000, now: 1000)
        // ignore ack → refetch (count 0) → automatic scrobble whose response is lost.
        await transport.queueFaults([nil, nil, .lostResponseAfterApply])
        await engine.step(now: 1000)

        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "the lost-response scrobble committed exactly once")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertEqual(setWatched.count, 1, "never blindly retried")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "confirm-first refetch resolved the ambiguous scrobble")
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)

        // Later steps never add a second completion.
        await engine.step(now: 1001)
        await engine.step(now: 1020)
        let itemAfter = await transport.item(D.key)
        XCTAssertEqual(itemAfter.viewCount, 1)
        let setWatchedAfter = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedAfter.count, 1)
    }

    func testLostResponseAfterMayCompleteCommitNeverScrobbles() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // established session
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)

        // The past-threshold report completes server-side; the response is lost.
        await transport.queueFault(.lostResponseAfterApply)
        await engine.step(now: 1010)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 1)
        let itemAfterLoss = await transport.item(D.key)
        XCTAssertEqual(itemAfterLoss.viewCount, 1)

        // Retry reconciles first: count already bumped → completion handled, no scrobble.
        await engine.step(now: 1011)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "already completed → never scrobble on top")
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    func testLostResponseAfterProgressReconciledWithoutDuplicateEffect() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: 100_000, now: 1000)
        await engine.step(now: 1000) // started report acked (offset 100 000)

        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        await transport.queueFault(.lostResponseAfterApply)
        await engine.step(now: 1002) // progress applied (300 000) but response lost
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 1)
        let itemAfterLoss = await transport.item(D.key)
        XCTAssertEqual(itemAfterLoss.viewOffsetMs, 300_000)
        XCTAssertEqual(itemAfterLoss.viewCount, 0)

        // Reconcile sees the progress already stored; the resend is idempotent:
        // same offset, no completion, no scrobble.
        await engine.step(now: 1003)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 300_000, "no duplicate/regressive effect")
        XCTAssertEqual(item.viewCount, 0, "progress never completes the item")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 0)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 1, "reconciled against server state before resending")
    }

    // MARK: - Crash mid-send (persisted `sending`)

    func testCrashMidSendScrobbleRecoversViaRefetchFirst() async throws {
        // Case A: the scrobble committed server-side before the crash.
        let fixture = thresholdFixture(now: 1000)
        let storeA = SyncInMemoryStore()
        let scrobbleRow = persistedRow("scrobble-1", kind: .scrobble, status: .sending,
                                       payload: .explicit, explicit: false,
                                       commandID: fixture.scrobble.id,
                                       base: ServerWatchBase(viewCount: 0))
        try await storeA.commit(SyncCommit(upsertSessions: [sessionRecord(fixture.tracker.snapshot())],
                                           upsertRows: [scrobbleRow]))
        let transportA = ScriptedTransport()
        await transportA.setItem(D.key, viewCount: 1, lastViewedAt: 5_000)
        let engineA = makeEngine(store: storeA, transport: transportA)
        await engineA.activateScope(D.scope, now: 2000)
        await engineA.recover(scope: D.scope, now: 2000)

        var rows = await engineA.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.refetch],
                       "recovery replaces the ambiguous scrobble with a confirm-first refetch")
        XCTAssertEqual(rows.first?.status, .pending)
        let beforeStep = await transportA.setWatchedCalls()
        XCTAssertTrue(beforeStep.isEmpty, "recovery itself never blindly retries the scrobble")

        await engineA.step(now: 2000)
        rows = await engineA.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let afterStep = await transportA.setWatchedCalls()
        XCTAssertTrue(afterStep.isEmpty, "refetch confirmed the applied scrobble — no retry")
        let itemA = await transportA.item(D.key)
        XCTAssertEqual(itemA.viewCount, 1)
        let fetchesA = await transportA.fetchCalls()
        XCTAssertEqual(fetchesA.count, 1, "recovery went through the read-only refetch")
        let timelineA = await transportA.timelineCalls()
        XCTAssertTrue(timelineA.isEmpty, "no timeline report was replayed")
        let historyA = await engineA.history(scope: D.scope)
        XCTAssertEqual(historyA.filter { $0.event == .completed }.count, 1)

        // Case B: the scrobble did not commit — the refetch confirms no completion
        // and exactly one scrobble is sent.
        let storeB = SyncInMemoryStore()
        try await storeB.commit(SyncCommit(upsertSessions: [sessionRecord(fixture.tracker.snapshot())],
                                           upsertRows: [scrobbleRow]))
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: storeB, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)
        var rowsB = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsB.map(\.kind), [.scrobble], "confirm-first refetch emitted exactly one scrobble")
        XCTAssertEqual(rowsB.first?.status, .sentUnconfirmed)
        let setB = await transportB.setWatchedCalls()
        XCTAssertEqual(setB.count, 1)
        await engineB.step(now: 2001)
        rowsB = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rowsB.isEmpty)
        let itemB = await transportB.item(D.key)
        XCTAssertEqual(itemB.viewCount, 1)
        let setBAfter = await transportB.setWatchedCalls()
        XCTAssertEqual(setBAfter.count, 1)
    }

    func testCrashMidSendMayCompleteRecoversViaRefetchFirst() async throws {
        // Tracker snapshot with the may_complete report still unacknowledged.
        var tracker = PlaybackSyncTracker(scope: D.scope, sessionID: D.sessionID, ratingKey: D.key,
                                          durationMs: D.duration, startTimeMs: 0,
                                          viewCountAtStart: 0, policy: D.policy,
                                          heartbeatInterval: 10, now: 1000)
        _ = tracker.handle(.started, now: 1000)
        let first = tracker.handle(.progress(timeMs: D.belowThreshold), now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id,
                                ack: .progress(viewCount: 0, viewOffset: D.belowThreshold), now: 1000)
        let crossing = tracker.handle(.tick(timeMs: D.pastThreshold), now: 1010)[0]
        XCTAssertTrue(crossing.mayComplete)
        let report = try XCTUnwrap(crossing.timelineReport)
        let snapshot = tracker.snapshot()
        let row = persistedRow("may-1", kind: .timeline, status: .sending,
                               payload: .timeline(report), mayComplete: true,
                               commandID: crossing.id,
                               base: ServerWatchBase(viewCount: 0, viewOffsetMs: D.belowThreshold,
                                                     lastViewedAt: nil))

        // Case A: the report applied server-side before the crash.
        let storeA = SyncInMemoryStore()
        try await storeA.commit(SyncCommit(upsertSessions: [sessionRecord(snapshot)], upsertRows: [row]))
        let transportA = ScriptedTransport()
        await transportA.setItem(D.key, viewCount: 1, lastViewedAt: 5_000)
        let engineA = makeEngine(store: storeA, transport: transportA)
        await engineA.activateScope(D.scope, now: 2000)
        await engineA.recover(scope: D.scope, now: 2000)
        var rows = await engineA.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.refetch], "may_complete recovery is refetch-only")
        await engineA.step(now: 2000)
        rows = await engineA.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let setA = await transportA.setWatchedCalls()
        XCTAssertTrue(setA.isEmpty, "count bumped → never scrobble")
        let timelineA = await transportA.timelineCalls()
        XCTAssertTrue(timelineA.isEmpty, "the may_complete report is never replayed")
        let itemA = await transportA.item(D.key)
        XCTAssertEqual(itemA.viewCount, 1)
        let historyA = await engineA.history(scope: D.scope)
        XCTAssertEqual(historyA.filter { $0.event == .completed }.count, 1)

        // Case B: server still at base → refetch confirms no completion → one scrobble.
        let storeB = SyncInMemoryStore()
        try await storeB.commit(SyncCommit(upsertSessions: [sessionRecord(snapshot)], upsertRows: [row]))
        let transportB = ScriptedTransport()
        await transportB.setItem(D.key, viewCount: 0, viewOffsetMs: D.belowThreshold)
        let engineB = makeEngine(store: storeB, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)
        var rowsB = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsB.map(\.kind), [.scrobble])
        let timelineB = await transportB.timelineCalls()
        XCTAssertTrue(timelineB.isEmpty, "never resends the may_complete timeline; the refetch decides")
        await engineB.step(now: 2001)
        rowsB = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rowsB.isEmpty)
        let itemB = await transportB.item(D.key)
        XCTAssertEqual(itemB.viewCount, 1)
        let setB = await transportB.setWatchedCalls()
        XCTAssertEqual(setB.count, 1)
    }

    func testCrashMidSendPassiveReconcilesThenResends() async throws {
        var tracker = PlaybackSyncTracker(scope: D.scope, sessionID: D.sessionID, ratingKey: D.key,
                                          durationMs: D.duration, startTimeMs: D.belowThreshold,
                                          viewCountAtStart: 0, policy: D.policy,
                                          heartbeatInterval: 10, now: 1000)
        let command = tracker.handle(.started, now: 1000)[0]
        let report = try XCTUnwrap(command.timelineReport)
        let row = persistedRow("passive-1", kind: .timeline, status: .sending,
                               payload: .timeline(report), mayComplete: false,
                               commandID: command.id,
                               base: ServerWatchBase(viewCount: 0, viewOffsetMs: nil,
                                                     lastViewedAt: nil))
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertSessions: [sessionRecord(tracker.snapshot())],
                                          upsertRows: [row]))
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .pending, "a sending passive row is reconciled before resend")

        await engine.step(now: 2000)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let calls = await transport.allCalls()
        XCTAssertEqual(calls.count, 2, "one reconcile read, then one resend")
        if case .fetch(let ratingKey) = calls[0].kind {
            XCTAssertEqual(ratingKey, D.key)
        } else {
            XCTFail("expected the reconcile read first, got \(calls[0].kind)")
        }
        if case .timeline(let state, let timeMs, _, _, _, _) = calls[1].kind {
            XCTAssertEqual(state, "playing")
            XCTAssertEqual(timeMs, D.belowThreshold)
        } else {
            XCTFail("expected the passive timeline resend second, got \(calls[1].kind)")
        }
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.belowThreshold)
        XCTAssertEqual(item.viewCount, 0)
    }

    func testCrashAfterAckBeforePersistReplaysWithoutDoubleCount() async throws {
        // The server applied the completion and sent the ack, but the process
        // died before persisting the ack: the persisted tracker snapshot still
        // has the report pending and the row is still `sending`.
        var tracker = PlaybackSyncTracker(scope: D.scope, sessionID: D.sessionID, ratingKey: D.key,
                                          durationMs: D.duration, startTimeMs: 0,
                                          viewCountAtStart: 0, policy: D.policy,
                                          heartbeatInterval: 10, now: 1000)
        _ = tracker.handle(.started, now: 1000)
        let first = tracker.handle(.progress(timeMs: D.belowThreshold), now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id,
                                ack: .progress(viewCount: 0, viewOffset: D.belowThreshold), now: 1000)
        let crossing = tracker.handle(.tick(timeMs: D.pastThreshold), now: 1010)[0]
        let report = try XCTUnwrap(crossing.timelineReport)
        let snapshot = tracker.snapshot()
        XCTAssertNotNil(snapshot.pending[crossing.id], "the ack never made it into the snapshot")
        let row = persistedRow("may-ack-1", kind: .timeline, status: .sending,
                               payload: .timeline(report), mayComplete: true,
                               commandID: crossing.id,
                               base: ServerWatchBase(viewCount: 0, viewOffsetMs: D.belowThreshold,
                                                     lastViewedAt: nil))
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertSessions: [sessionRecord(snapshot)], upsertRows: [row]))
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, lastViewedAt: 5_000)
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)
        await engine.step(now: 2000)
        await engine.step(now: 2001)

        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let timeline = await transport.timelineCalls()
        XCTAssertTrue(timeline.isEmpty, "the old report is never replayed after a confirmed count bump")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "never scrobbles on top of the applied completion")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    func testCrashAfterRefetchBeforePersistReissuesReadOnlyRefetch() async throws {
        // The ack (ignore → awaiting refetch) was persisted; the refetch row was
        // left `sending` when the process died.
        var tracker = PlaybackSyncTracker(scope: D.scope, sessionID: D.sessionID, ratingKey: D.key,
                                          durationMs: D.duration, startTimeMs: 2_500_000,
                                          viewCountAtStart: 0, policy: D.policy,
                                          heartbeatInterval: 10, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        let refetchCommands = tracker.acknowledge(commandID: first.id, ack: .ignore, now: 1000)
        XCTAssertEqual(refetchCommands.map(\.kind), [.refetch])
        XCTAssertEqual(tracker.awaitingRefetchReason, .afterIgnore)
        let report = try XCTUnwrap(first.timelineReport)
        let snapshot = tracker.snapshot()

        let mayRow = persistedRow("may-1", kind: .timeline, status: .sentUnconfirmed,
                                  payload: .timeline(report), mayComplete: true,
                                  commandID: first.id,
                                  base: ServerWatchBase(viewCount: 0, viewOffsetMs: 257_362,
                                                        lastViewedAt: nil),
                                  settleAfter: 9_000)
        let refetchRow = persistedRow("refetch-1", kind: .refetch, status: .sending,
                                      payload: .refetch, commandID: 0,
                                      base: nil)
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertSessions: [sessionRecord(snapshot)],
                                          upsertRows: [mayRow, refetchRow]))
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 0, viewOffsetMs: 257_362)
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.refetch], "a persisted sending refetch is re-issued as a read")
        XCTAssertEqual(rows.first?.status, .pending)
        let timelineBefore = await transport.timelineCalls()
        XCTAssertTrue(timelineBefore.isEmpty)

        await engine.step(now: 2000)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 1, "exactly one read-only refetch reissued")
        let timeline = await transport.timelineCalls()
        XCTAssertTrue(timeline.isEmpty, "no timeline report was resent")
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.scrobble], "confirmed no completion → one scrobble")
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)

        await engine.step(now: 2001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    // MARK: - Remote changes / offline / races

    func testRemoteAlreadyWatchedBeforeOfflineReplayDropsCompletion() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)

        // Offline: the threshold report cannot be sent.
        await transport.queueFault(.transport)
        await engine.step(now: 1010)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .pending)
        let statusOffline = await engine.status(scope: D.scope)
        XCTAssertEqual(statusOffline.connectivity, .offline)

        // While offline, another device watches the item to completion.
        await transport.setViewCount(D.key, 1)
        await transport.setViewOffset(D.key, nil)
        await transport.setItem(D.key, lastViewedAt: 5_000)

        let timelineBeforeReconnect = await transport.timelineCalls()
        XCTAssertEqual(timelineBeforeReconnect.count, 2, "started + the failed offline threshold attempt")

        // Reconnect reconciles before replaying anything.
        await engine.reconcile(reason: .reconnect, now: 1020)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "the queued completion row is dropped: server already watched")
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)

        await engine.step(now: 1020)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "only the failed offline attempt; nothing replayed")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "no scrobble on an already-watched remote item")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    func testOfflineQueueThresholdCrossingProducesSingleCompletion() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // established session

        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)
        await transport.queueFault(.transport)
        await engine.step(now: 1010) // offline: threshold report stays queued
        let statusOffline = await engine.status(scope: D.scope)
        XCTAssertEqual(statusOffline.connectivity, .offline)

        // More offline progress: coalesces behind the pending may_complete row.
        await engine.handle(.tick(timeMs: 2_530_000), sessionID: D.sessionID, now: 1020)
        let queuedWhileOffline = await engine.rows(scope: D.scope)
        XCTAssertGreaterThanOrEqual(queuedWhileOffline.count, 1)
        XCTAssertTrue(queuedWhileOffline.contains { $0.mayComplete && $0.status == .pending })

        // Reconnect and flush: the threshold report completes once; the queued
        // follow-up progress behind it never produces a second completion.
        await engine.step(now: 1030)
        await engine.step(now: 1031)
        await engine.step(now: 1040)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "exactly one completion effect after the offline queue replayed")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "the server's own rule completed it; no scrobble")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    func testTwoSessionsThresholdRaceCountsOnce() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        let sid1 = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
        let sid2 = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

        await D.begin(engine, sessionID: sid1, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        await D.begin(engine, sessionID: sid2, startTimeMs: D.belowThreshold, now: 1001)
        await engine.step(now: 1001)
        // Both sessions are established; both cross the threshold.
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: sid1, now: 1010)
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: sid2, now: 1011)
        let racing = await engine.rows(scope: D.scope)
        XCTAssertEqual(racing.count, 2)
        XCTAssertEqual(racing.first?.mayComplete, true, "the first session's threshold report is completion-shaped")
        XCTAssertEqual(racing.first?.sessionID, sid1)
        XCTAssertEqual(racing.last?.sessionID, sid2)
        XCTAssertEqual(racing.last?.mayComplete, false,
                       "the racing second session's row queues behind as a plain progress report")
        XCTAssertGreaterThan(racing[1].seq, racing[0].seq)

        await engine.step(now: 1011)

        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "two racing sessions still produce one completion effect")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "no scrobble on top of the server completion")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let timeline = await transport.timelineCalls()
        let sid2CompletionReports = timeline.filter { call in
            if case .timeline(let state, let timeMs, _, _, _, let session) = call.kind {
                return session == sid2 && state == "playing" && timeMs >= D.pastThreshold
            }
            return false
        }
        XCTAssertTrue(sid2CompletionReports.isEmpty,
                      "the second session's completion-shaped report is dropped, never sent")
        let history = await engine.history(scope: D.scope)
        let completed = history.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 2, "one completed entry per session, none duplicated")
        XCTAssertEqual(Set(completed.compactMap(\.sessionID)), [sid1, sid2])
    }

    func testStaleRetryNeverOvertakesNewerSeqForSameKey() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)

        // Row A (older seq): a progress report that fails twice and backs off to 1004.
        await transport.queueFaults([.transport, .transport])
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1001)
        await engine.step(now: 1001) // attempts 1, next 1002
        await engine.step(now: 1002) // reconcile fetch fails → attempts 2, next 1004
        var rows = await engine.rows(scope: D.scope)
        let rowA = try XCTUnwrap(rows.first)
        XCTAssertEqual(rowA.status, .pending)
        XCTAssertEqual(rowA.attempts, 2)
        XCTAssertEqual(rowA.nextAttemptAt, 1004)

        // Row B (newer seq): an explicit scrobble queued behind A, due immediately.
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1003)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.timeline, .scrobble])
        XCTAssertGreaterThan(rows[1].seq, rows[0].seq)

        // While the older row is in backoff the newer row must not overtake it.
        await transport.resetCalls()
        await engine.step(now: 1003)
        let callsWhileBlocked = await transport.allCalls()
        XCTAssertTrue(callsWhileBlocked.isEmpty, "newer row waits for the older pending row of the same key")

        // When the older row is due again it is sent first, then the newer row.
        await engine.step(now: 1004)
        let calls = await transport.allCalls()
        let timelineIndex = calls.firstIndex { if case .timeline = $0.kind { return true }; return false }
        let setIndex = calls.firstIndex { if case .setWatched = $0.kind { return true }; return false }
        XCTAssertNotNil(timelineIndex, "older timeline row sent in its seq order")
        XCTAssertNotNil(setIndex, "newer scrobble row sent after it")
        if let timelineIndex, let setIndex {
            XCTAssertLessThan(timelineIndex, setIndex)
        }
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.last?.report?.timeMs, 300_000)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)

        await engine.step(now: 1006)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    func testClockJumpBackwardDoesNotReorderOrStall() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)

        await transport.queueFault(.transport)
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1001)
        await engine.step(now: 1001)
        var rows = await engine.rows(scope: D.scope)
        let row = try XCTUnwrap(rows.first)
        let originalSeq = row.seq
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.nextAttemptAt, 1002)

        // The wall clock jumps backward by 101 seconds.
        await engine.step(now: 900)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "the row is not lost or reordered by the clock jump")
        XCTAssertEqual(rows.first?.seq, originalSeq, "seq ordering is clock-jump proof")
        XCTAssertEqual(rows.first?.nextAttemptAt, 901,
                       "the pending schedule is rebased relative to the new clock, not stalled")

        // One logical second later the retry is due and flushes.
        await engine.step(now: 901)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "retry is not stalled by the backward clock jump")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 300_000)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 3)
    }

    func testServerRestartMidSessionReconciles() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // established: server offset 257 362

        // The server restarts mid-session: the progress report fails with a transport error.
        await transport.queueFault(.transport)
        await engine.handle(.seeked(timeMs: 600_000), sessionID: D.sessionID, now: 1002)
        await engine.step(now: 1002)
        let statusOffline = await engine.status(scope: D.scope)
        XCTAssertEqual(statusOffline.connectivity, .offline)
        let rowsAfterFailure = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterFailure.first?.status, .pending)

        // Reconnect: fetch the (restarted) server state and reconcile; the active
        // session keeps owning the playhead, so the row stays queued.
        await engine.reconcile(reason: .reconnect, now: 1003)
        let rowsAfterReconcile = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterReconcile.count, 1, "active session's passive row is kept for resend")
        let statusOnline = await engine.status(scope: D.scope)
        XCTAssertEqual(statusOnline.connectivity, .online)

        // Next pump resends the latest playhead and confirms it.
        await engine.step(now: 1003)
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 600_000, "server has the reconciled playhead")
        XCTAssertEqual(item.viewCount, 0, "no phantom completion from the restart")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 0)
    }

    func testUnknownAckFieldsToleratedAsUnknownAck() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)

        // The parser turns an unrecognized playbackState into `.unknown`, and the
        // engine treats it as a plain 2xx: row deleted, session continues.
        XCTAssertEqual(TimelineAckParser.parse(Data("<MediaContainer size=\"0\" playbackState=\"mystery\"/>".utf8)),
                       .unknown("mystery"))
        await transport.queueAck(.unknown("playbackState=mystery"))
        await engine.step(now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "an unknown ack is still a 2xx: row deleted")
        let status = await engine.status(scope: D.scope)
        XCTAssertNil(status.lastError, "unknown ack fields are not an error")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
        let storedRaw1 = try await store.loadSessions(scope: D.scope).first
        let stored = try XCTUnwrap(storedRaw1)
        XCTAssertTrue(stored.snapshot.pending.isEmpty, "the pending report was consumed by the ack")
        XCTAssertFalse(stored.snapshot.completionHandled)

        // The session continues normally: the next heartbeat report is sent and acked.
        await engine.step(now: 1010)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "session keeps reporting after the unknown ack")
        let online = await engine.status(scope: D.scope)
        XCTAssertEqual(online.connectivity, .online)
    }

    // MARK: - Recovery of interrupted sessions

    func testInterruptedSessionFinalizedAsStoppedAtPersistedPlayhead() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1001)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // started report sent + acked; no rows remain
        await engine.handle(.progress(timeMs: 250_000), sessionID: D.sessionID, now: 1001)
        let rowsBeforeCrash = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsBeforeCrash.isEmpty, "crash point: active session with no outbox rows")

        // Crash → restart from the durable state.
        let restarted = await store.copyForRestart()
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: restarted, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)

        let timeline = await transportB.timelineCalls()
        XCTAssertEqual(timeline.count, 1, "recovery emits the single final stopped report")
        XCTAssertEqual(timeline.first?.report?.state, "stopped")
        XCTAssertEqual(timeline.first?.report?.timeMs, 250_000, "stopped at the persisted playhead")
        let item = await transportB.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 250_000, "the final position is stored mid-item")
        let rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let recordRaw2 = try await restarted.loadSessions(scope: D.scope).first
        let record = try XCTUnwrap(recordRaw2)
        XCTAssertEqual(record.state, .ended)
        XCTAssertEqual(record.snapshot.mode, .stopped)
        let setWatched = await transportB.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty)
    }

    func testRecoveryNeverReportsZeroPosition() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        // Started at time 0: nothing was ever reported (never report time 0).
        await D.begin(engine, startTimeMs: 0, now: 1000)
        let rowsBefore = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsBefore.isEmpty)
        let timelineBefore = await transport.timelineCalls()
        XCTAssertTrue(timelineBefore.isEmpty)

        let restarted = await store.copyForRestart()
        let transportB = ScriptedTransport()
        let engineB = makeEngine(store: restarted, transport: transportB)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)
        await engineB.step(now: 2010)

        let timeline = await transportB.timelineCalls()
        XCTAssertTrue(timeline.isEmpty, "finalizing at playhead 0 emits nothing (no zero-position report)")
        XCTAssertTrue(timeline.allSatisfy { ($0.report?.timeMs ?? 0) > 0 })
        let rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "no row was created with a zero position")
        let recordRaw3 = try await restarted.loadSessions(scope: D.scope).first
        let record = try XCTUnwrap(recordRaw3)
        XCTAssertEqual(record.state, .ended)
        let status = await engineB.status(scope: D.scope)
        XCTAssertEqual(status.pending, 0)
    }

    func testRestartWithPersistedSendingScrobbleNeverBlindlyRetries() async throws {
        let fixture = thresholdFixture(now: 1000)
        let scrobbleRow = persistedRow("scrobble-sending", kind: .scrobble, status: .sending,
                                       payload: .explicit, explicit: false,
                                       commandID: fixture.scrobble.id,
                                       base: ServerWatchBase(viewCount: 0))
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertSessions: [sessionRecord(fixture.tracker.snapshot())],
                                          upsertRows: [scrobbleRow]))
        // The scrobble had committed before the crash (lost response window).
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, lastViewedAt: 5_000)

        let restarted = await store.copyForRestart()
        let engine = makeEngine(store: restarted, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)
        await engine.step(now: 2000)
        await engine.step(now: 2001)
        await engine.step(now: 2010)

        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "a persisted sending scrobble is never blindly retried")
        let timeline = await transport.timelineCalls()
        XCTAssertTrue(timeline.isEmpty)
        let fetches = await transport.fetchCalls()
        XCTAssertGreaterThanOrEqual(fetches.count, 1, "recovery confirmed via refetch first")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "never double-counted")
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    // MARK: - Seeded interleavings

    private struct SeededGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        }

        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double((state >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
        }
    }

    func testSeededInterleavingsNeverProduceTwoCompletionEffects() async throws {
        for seed in 0..<24 {
            var rng = SeededGenerator(seed: UInt64(seed) + 1)
            let transport = ScriptedTransport()
            var faults: [ScriptedTransport.Fault?] = []
            for _ in 0..<40 {
                let roll = rng.next()
                if roll < 0.50 {
                    faults.append(nil)
                } else if roll < 0.65 {
                    faults.append(.transport)
                } else if roll < 0.80 {
                    faults.append(.lostResponseAfterApply)
                } else if roll < 0.90 {
                    faults.append(.http(500))
                } else {
                    faults.append(.http(503))
                }
            }
            await transport.queueFaults(faults)

            var currentStore = SyncInMemoryStore()
            var engine = makeEngine(store: currentStore, transport: transport)
            await engine.activateScope(D.scope, now: 1010)
            await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
            let sid = D.sessionID
            var now: TimeInterval = 1000
            await engine.step(now: now)
            for i in 0..<140 {
                now = 1000 + Double(i + 1)
                if i == 2 {
                    // Move the playhead past the threshold; the next heartbeat reports it.
                    await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: sid, now: now)
                }
                if i == 11, seed % 2 == 0 {
                    // Crash mid-flight and recover from the durable copy.
                    currentStore = await currentStore.copyForRestart()
                    engine = makeEngine(store: currentStore, transport: transport)
                    await engine.activateScope(D.scope, now: now)
                    await engine.recover(scope: D.scope, now: now)
                }
                await engine.step(now: now)
            }

            // Converge: end the session, retry any failed rows, let settles run.
            await engine.endSession(sessionID: sid, timeMs: D.midItem, now: now + 1)
            for _ in 0..<90 {
                now += 1
                await engine.step(now: now)
                let rows = await engine.rows(scope: D.scope)
                if rows.isEmpty { break }
                for row in rows where row.status == .failed || row.status == .conflict {
                    await engine.retry(rowID: row.rowID, now: now)
                }
            }

            let item = await transport.item(D.key)
            XCTAssertEqual(item.viewCount, 1, "seed \(seed): exactly one completion effect")
            let setCalls = await transport.setWatchedCalls()
            XCTAssertLessThanOrEqual(setCalls.count, 1, "seed \(seed): never two scrobbles")
            let rows = await engine.rows(scope: D.scope)
            let remaining = rows.map { "\($0.kind.rawValue):\($0.status.rawValue)" }
            XCTAssertTrue(rows.isEmpty, "seed \(seed): outbox converges, left \(remaining)")
            let history = await engine.history(scope: D.scope)
            let completed = history.filter { $0.event == .completed }
            XCTAssertEqual(completed.count, 1, "seed \(seed): one completed history entry")
        }
    }
}
