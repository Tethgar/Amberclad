import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Fix-round regression coverage:
/// - M-A: explicit-intent rows (sessionID == nil) are never orphaned; pending
///   explicit intents reconcile-then-send after a restart; orphan semantics for
///   rows with a non-nil sessionID whose session is missing are preserved.
/// - M-B: an explicit unscrobble suppresses automatic completion end-to-end.
/// - m3: a delayed ack never resurrects a row confirmed by a concurrent reconcile.
final class SyncEngineFixRoundTests: XCTestCase {
    private typealias D = EngineTestDefaults
    private let scope = EngineTestDefaults.scope
    private let key = EngineTestDefaults.key

    private func seedMirror(_ store: SyncInMemoryStore, watched: Bool, count: Int,
                            lastViewedAt: Int? = nil) async throws {
        let mirror = WatchStateRow(scope: D.scope, ratingKey: D.key, positionMs: 0,
                                   durationMs: D.duration, watched: watched, playCount: count,
                                   lastViewedAt: lastViewedAt, serverWatched: watched,
                                   serverPlayCount: count, serverLastViewedAt: lastViewedAt,
                                   serverSyncedAt: 900, localUpdatedAt: 900, source: .server,
                                   title: "The Crossing")
        try await store.commit(SyncCommit(upsertMirror: [mirror]))
    }

    // MARK: - M-A: explicit intents survive restarts

    func testRestartSendsPendingExplicitScrobbleOnceAndConfirms() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        try await seedMirror(store, watched: false, count: 0)
        let engineA = makeEngine(store: store, transport: transport)
        await engineA.activateScope(D.scope, now: 1010)
        await engineA.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        let queued = await engineA.rows(scope: D.scope)
        XCTAssertEqual(queued.map(\.kind), [.scrobble])
        XCTAssertNil(queued.first?.sessionID, "explicit rows carry no playback session")
        XCTAssertEqual(queued.first?.status, .pending)

        // Crash before the row is sent: restart from the durable copy.
        let restarted = await store.copyForRestart()
        let engineB = makeEngine(store: restarted, transport: transport)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        let rowsAfterRecover = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterRecover.map(\.kind), [.scrobble],
                       "explicit rows are not orphaned by recovery")
        XCTAssertEqual(rowsAfterRecover.first?.status, .pending)

        await engineB.step(now: 2000)
        let rowsAfterSend = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterSend.map(\.kind), [.scrobble])
        XCTAssertEqual(rowsAfterSend.first?.status, .sentUnconfirmed)
        var setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "the pending explicit intent is sent after restart")
        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)

        await engineB.step(now: 2002) // explicit settle window (1.5 s, rounded up)
        let rowsFinal = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rowsFinal.isEmpty, "the explicit row is confirmed and deleted")
        setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "sent exactly once")
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "no double effect")
        let history = await engineB.history(scope: D.scope)
        let marked = history.filter { $0.event == .markedWatched }
        XCTAssertEqual(marked.count, 1)
        XCTAssertEqual(marked.first?.ratingKey, D.key)
        let mirrorRaw1 = try await restarted.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw1)
        XCTAssertFalse(mirror.pending)
        XCTAssertTrue(mirror.watched)
        XCTAssertEqual(mirror.playCount, 1)
    }

    func testRestartSendsPendingExplicitUnscrobbleOnceAndConfirms() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1_500)
        try await seedMirror(store, watched: true, count: 1, lastViewedAt: 1_500)
        let engineA = makeEngine(store: store, transport: transport)
        await engineA.activateScope(D.scope, now: 1010)
        await engineA.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        let queued = await engineA.rows(scope: D.scope)
        XCTAssertEqual(queued.map(\.kind), [.unscrobble])
        XCTAssertEqual(queued.first?.base?.viewCount, 1)
        XCTAssertNil(queued.first?.sessionID)

        let restarted = await store.copyForRestart()
        let engineB = makeEngine(store: restarted, transport: transport)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)
        let rowsAfterSend = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterSend.map(\.kind), [.unscrobble])
        XCTAssertEqual(rowsAfterSend.first?.status, .sentUnconfirmed)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)
        let firstCall = try XCTUnwrap(setCalls.first)
        if case .setWatched(let ratingKey, let watched) = firstCall.kind {
            XCTAssertEqual(ratingKey, D.key)
            XCTAssertFalse(watched, "the pending intent was an unwatch")
        } else {
            XCTFail("expected a setWatched call, got \(firstCall.kind)")
        }
        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0)

        await engineB.step(now: 2002)
        let rowsFinal = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rowsFinal.isEmpty)
        let setCallsAfter = await transport.setWatchedCalls()
        XCTAssertEqual(setCallsAfter.count, 1, "sent exactly once")
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0)
        XCTAssertNil(item.lastViewedAt)
        let history = await engineB.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .markedUnwatched }.count, 1)
        let mirrorRaw2 = try await restarted.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw2)
        XCTAssertFalse(mirror.pending)
        XCTAssertFalse(mirror.watched)
        XCTAssertEqual(mirror.playCount, 0)
    }

    func testRestartConfirmsAlreadyAppliedExplicitIntentWithoutSecondWrite() async throws {
        // Scrobble already applied server-side before the crash.
        let storeA = SyncInMemoryStore()
        let transportA = ScriptedTransport()
        await transportA.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 5_000)
        try await seedMirror(storeA, watched: false, count: 0)
        let engineA = makeEngine(store: storeA, transport: transportA)
        await engineA.activateScope(D.scope, now: 1010)
        await engineA.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        let restartedA = await storeA.copyForRestart()
        let engineB = makeEngine(store: restartedA, transport: transportA)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        await engineB.step(now: 2000)
        await engineB.step(now: 2002)

        let rowsA = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rowsA.isEmpty, "already applied → confirmed and deleted")
        let setA = await transportA.setWatchedCalls()
        XCTAssertTrue(setA.isEmpty, "no second write for an already-applied intent")
        let fetchesA = await transportA.fetchCalls()
        XCTAssertEqual(fetchesA.count, 1, "one read-only reconcile before deciding")
        let itemA = await transportA.item(D.key)
        XCTAssertEqual(itemA.viewCount, 1, "no double effect")
        let historyA = await engineB.history(scope: D.scope)
        XCTAssertEqual(historyA.filter { $0.event == .markedWatched }.count, 1,
                       "confirmation still recorded once")
        let mirrorARaw3 = try await restartedA.mirror(scope: D.scope, ratingKey: D.key)
        let mirrorA = try XCTUnwrap(mirrorARaw3)
        XCTAssertFalse(mirrorA.pending)
        XCTAssertTrue(mirrorA.watched)
        XCTAssertEqual(mirrorA.playCount, 1)

        // Unscrobble already applied server-side before the crash.
        let storeU = SyncInMemoryStore()
        let transportU = ScriptedTransport()
        try await seedMirror(storeU, watched: true, count: 1, lastViewedAt: 1_500)
        let engineU = makeEngine(store: storeU, transport: transportU)
        await engineU.activateScope(D.scope, now: 1010)
        await engineU.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        await transportU.setItem(D.key, viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil)
        let restartedU = await storeU.copyForRestart()
        let engineUB = makeEngine(store: restartedU, transport: transportU)
        await engineUB.activateScope(D.scope, now: 2000)
        await engineUB.recover(scope: D.scope, now: 2000)
        await engineUB.step(now: 2000)
        await engineUB.step(now: 2002)

        let rowsU = await engineUB.rows(scope: D.scope)
        XCTAssertTrue(rowsU.isEmpty)
        let setU = await transportU.setWatchedCalls()
        XCTAssertTrue(setU.isEmpty, "already applied unwatch → no second write")
        let itemU = await transportU.item(D.key)
        XCTAssertEqual(itemU.viewCount, 0)
        let historyU = await engineUB.history(scope: D.scope)
        XCTAssertEqual(historyU.filter { $0.event == .markedUnwatched }.count, 1)
    }

    func testRetryOnFailedExplicitIntentReconcilesThenSends() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        try await seedMirror(store, watched: false, count: 0)
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        await transport.queueFault(.http(400)) // client error → failed, stays visible
        await engine.step(now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .failed)
        XCTAssertEqual(rows.first?.kind, .scrobble)
        let failedID = try XCTUnwrap(rows.first?.rowID)

        await engine.retry(rowID: failedID, now: 1001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .pending)

        await engine.step(now: 1001) // reconcile read, then send → sent_unconfirmed, settle 1003
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .sentUnconfirmed)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 2, "the failed 400 attempt was recorded + the one retry")

        await engine.step(now: 1003)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let setCallsFinal = await transport.setWatchedCalls()
        XCTAssertEqual(setCallsFinal.count, 2, "settle confirmation performs no extra write")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .markedWatched }.count, 1)
    }

    func testRetryClearsOrphanFlagForMissingSessionRow() async throws {
        let missingSession = UUID()
        let report = TimelineReport(ratingKey: D.key, state: "playing", timeMs: 100_000,
                                    durationMs: D.duration, updated: 1000, offline: false)
        let orphanRow = OutboxRow(rowID: "orphan-1", sessionID: missingSession, scope: D.scope,
                                  ratingKey: D.key, kind: .timeline, status: .failed,
                                  payload: .timeline(report), mayComplete: false, explicit: false,
                                  offline: false, eventEpoch: 1000, commandID: 1,
                                  base: ServerWatchBase(viewCount: 0, viewOffsetMs: nil,
                                                        lastViewedAt: nil),
                                  attempts: 1, lastError: "HTTP 500", createdAt: 1000,
                                  updatedAt: 1000)
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertRows: [orphanRow]))
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)
        await engine.step(now: 2000)

        let beforeRetry = await transport.allCalls()
        XCTAssertTrue(beforeRetry.isEmpty,
                      "a row with a missing session record is never sent automatically")
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.rowID), ["orphan-1"])

        // User Retry re-admits the row: the orphan flag is cleared, the row is
        // reconciled against the server and then sent.
        await engine.retry(rowID: "orphan-1", now: 2001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .pending)
        await engine.step(now: 2001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "retry cleared the orphan flag: reconcile-before-send confirmed it")

        let calls = await transport.allCalls()
        XCTAssertEqual(calls.count, 2, "one reconcile read, then one send")
        if case .fetch(let ratingKey) = calls[0].kind {
            XCTAssertEqual(ratingKey, D.key)
        } else {
            XCTFail("expected the reconcile read first, got \(calls[0].kind)")
        }
        if case .timeline(let state, let timeMs, _, _, _, _) = calls[1].kind {
            XCTAssertEqual(state, "playing")
            XCTAssertEqual(timeMs, 100_000)
        } else {
            XCTFail("expected the re-admitted timeline send, got \(calls[1].kind)")
        }
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 100_000)
    }

    func testOrphanRowsWithMissingSessionStayReconcileOnlyNeverSent() async throws {
        let missingA = UUID()
        let missingB = UUID()
        let report = TimelineReport(ratingKey: D.key, state: "playing", timeMs: 120_000,
                                    durationMs: D.duration, updated: 1000, offline: false)
        let orphanTimeline = OutboxRow(rowID: "orphan-timeline", sessionID: missingA,
                                       scope: D.scope, ratingKey: D.key, kind: .timeline,
                                       status: .pending, payload: .timeline(report),
                                       mayComplete: false, explicit: false, offline: false,
                                       eventEpoch: 1000, commandID: 1,
                                       base: ServerWatchBase(viewCount: 0, viewOffsetMs: nil,
                                                             lastViewedAt: nil),
                                       createdAt: 1000, updatedAt: 1000)
        let orphanScrobble = OutboxRow(rowID: "orphan-scrobble", sessionID: missingB,
                                       scope: D.scope, ratingKey: D.key, kind: .scrobble,
                                       status: .sending, payload: .explicit, mayComplete: false,
                                       explicit: false, offline: false, eventEpoch: 1000,
                                       commandID: 2,
                                       base: ServerWatchBase(viewCount: 0, viewOffsetMs: nil,
                                                             lastViewedAt: nil),
                                       createdAt: 1000, updatedAt: 1000)
        let store = SyncInMemoryStore()
        try await store.commit(SyncCommit(upsertRows: [orphanTimeline, orphanScrobble]))
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 2000)
        await engine.recover(scope: D.scope, now: 2000)
        await engine.step(now: 2000)
        await engine.reconcile(reason: .manualRefresh, now: 2001)
        await engine.step(now: 2002)

        let timelineCalls = await transport.timelineCalls()
        XCTAssertTrue(timelineCalls.isEmpty, "orphan timeline rows are reconcile-only, never sent")
        let setWatchedCalls = await transport.setWatchedCalls()
        XCTAssertTrue(setWatchedCalls.isEmpty, "orphan scrobble rows are reconcile-only, never sent")
        let fetches = await transport.fetchCalls()
        XCTAssertGreaterThanOrEqual(fetches.count, 1, "reconcile still reads the server state")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(Set(rows.map(\.rowID)), ["orphan-timeline", "orphan-scrobble"],
                       "orphan rows stay durable and visible for reconciliation/cleanup")
        let history = await engine.history(scope: D.scope)
        XCTAssertTrue(history.isEmpty, "orphan rows never produce confirmed history")
    }

    // MARK: - M-B: explicit unscrobble suppresses automatic completion end-to-end

    func testExplicitUnscrobbleSuppressesAutomaticCompletionAcrossThreshold() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1_500)
        try await seedMirror(store, watched: true, count: 1, lastViewedAt: 1_500)
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)

        // A watched item is being re-watched when the user marks it unwatched.
        await engine.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        await D.begin(engine, startTimeMs: D.belowThreshold, viewCountAtStart: 1, now: 1000)
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)
        let queued = await engine.rows(scope: D.scope)
        XCTAssertEqual(queued.map(\.kind), [.unscrobble, .timeline])
        XCTAssertFalse(queued.contains { $0.mayComplete },
                       "the completion-shaped threshold report is suppressed at birth behind the explicit unscrobble")
        XCTAssertTrue(queued.allSatisfy { $0.eventEpoch <= 1000 },
                      "the queued timeline row is only the earlier below-threshold progress report")

        await engine.step(now: 1010) // unscrobble sent → sent_unconfirmed (settle 1012)
        let afterSend = await engine.rows(scope: D.scope)
        XCTAssertEqual(afterSend.map(\.kind), [.unscrobble, .timeline],
                       "below-threshold progress waits behind the in-flight explicit intent")
        let itemAfterUnscrobble = await transport.item(D.key)
        XCTAssertEqual(itemAfterUnscrobble.viewCount, 0)

        await engine.step(now: 1012) // settle confirms the unwatch; only the plain progress report is sent
        await engine.step(now: 1030) // a later past-threshold heartbeat is suppressed too
        await engine.endSession(sessionID: D.sessionID, timeMs: 2_500_000, now: 1031)
        await engine.step(now: 1031)

        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0, "the item ends unwatched per the user's intent")
        let timelineCalls = await transport.timelineCalls()
        XCTAssertEqual(timelineCalls.count, 1, "only the earlier below-threshold progress report was sent")
        XCTAssertTrue(timelineCalls.allSatisfy { ($0.report?.timeMs ?? Int.max) < D.pastThreshold },
                      "no completion-shaped report is ever sent while the explicit unwatch stands")
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "only the explicit unscrobble was written")
        if let first = setCalls.first, case .setWatched(_, let watched) = first.kind {
            XCTAssertFalse(watched)
        } else {
            XCTFail("expected one explicit unscrobble call")
        }
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .markedUnwatched }.count, 1)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 0,
                       "the automatic completion never happened")
        var rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let mirror = await engine.mirrorOverrides(scope: D.scope)
        XCTAssertEqual(mirror[D.key]?.watched, false)
        XCTAssertEqual(mirror[D.key]?.pending, false)
        let storedSessions = try await store.loadSessions(scope: D.scope)
        XCTAssertEqual(storedSessions.first?.snapshot.completionHandled, false)

        // A later explicit mark-watched lifts the suppression and completes normally.
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1040)
        await engine.step(now: 1040)
        await engine.step(now: 1042)
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let historyAfter = await engine.history(scope: D.scope)
        XCTAssertEqual(historyAfter.filter { $0.event == .markedWatched }.count, 1)
        let setCallsAfter = await transport.setWatchedCalls()
        XCTAssertEqual(setCallsAfter.count, 2, "the explicit watch was written once")
    }

    // MARK: - m3: delayed ack never resurrects a concurrently confirmed row

    func testConcurrentReconcileConfirmsRowWhileAckIsInFlightLeavesNoZombieRow() async throws {
        let store = SyncInMemoryStore()
        let inner = ScriptedTransport()
        let gate = AckGate()
        let gated = GatedTransport(inner: inner, gate: gate)
        let engine = SyncEngine(store: store, transportProvider: { _ in gated }, random: { 0.5 })
        await engine.activateScope(D.scope, now: 1010)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // started report sent + acked
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)

        // The may_complete send applies on the server, then its ack is held in flight.
        await gate.arm()
        let stepTask = Task { await engine.step(now: 1010) }
        await gate.waitForArrival()

        // Meanwhile a reconcile pass reads the completed server state and confirms the row.
        await engine.reconcile(reason: .manualRefresh, now: 1010)
        let rowsDuringFlight = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsDuringFlight.isEmpty, "reconcile confirmed and removed the in-flight row")
        let historyDuringFlight = await engine.history(scope: D.scope)
        XCTAssertEqual(historyDuringFlight.filter { $0.event == .completed }.count, 1)

        // The delayed ack now lands: it must not resurrect the deleted row.
        await gate.release()
        await stepTask.value

        let rowsAfterAck = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterAck.isEmpty, "the delayed ack leaves no zombie row behind")
        let item = await inner.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "exactly one completion effect")
        let setWatched = await inner.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "no scrobble after the confirmed completion")
        let timeline = await inner.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "started + the one completion-shaped report")
        let historyAfter = await engine.history(scope: D.scope)
        XCTAssertEqual(historyAfter.filter { $0.event == .completed }.count, 1,
                       "no duplicate completed history entry from the late ack")
        let storedRaw4 = try await store.loadSessions(scope: D.scope).first
        let stored = try XCTUnwrap(storedRaw4)
        XCTAssertTrue(stored.snapshot.completionHandled)

        // The completed session keeps emitting nothing afterwards (no zombie work).
        await engine.handle(.paused(timeMs: 2_450_000), sessionID: D.sessionID, now: 1020)
        await engine.step(now: 1020)
        let rowsAfterPause = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterPause.isEmpty, "an already-completed session keeps emitting nothing")
    }

    // MARK: - M-C: the unwatch suppression stamp is session-scoped, not a kill switch

    private func thresholdTimelineCount(_ transport: ScriptedTransport,
                                        sessionID: UUID) async -> Int {
        let calls = await transport.timelineCalls()
        return calls.filter { call in
            if case .timeline(let state, let timeMs, _, _, _, let session) = call.kind {
                return session == sessionID && state == "playing" && timeMs >= D.pastThreshold
            }
            return false
        }.count
    }

    /// T1: after an explicit unwatch suppresses session A's completion, a NEW
    /// playback session for the same key is a rewatch intent — it lifts the
    /// suppression and completes normally.
    func testNewSessionAfterExplicitUnwatchLiftsCompletionSuppression() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1_500)
        try await seedMirror(store, watched: true, count: 1, lastViewedAt: 1_500)
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1010)
        let sidA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
        let sidB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

        // Session A: an explicit unwatch suppresses its completion-shaped reports.
        await D.begin(engine, sessionID: sidA, startTimeMs: D.belowThreshold, viewCountAtStart: 1, now: 1000)
        await engine.step(now: 1000) // started report (below threshold) sent; sidA established
        await engine.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)],
                                     scope: D.scope, now: 1005)
        await engine.step(now: 1005) // unscrobble sent → sent_unconfirmed (settle 1007)
        await engine.step(now: 1007) // settle confirms the unwatch
        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0, "the explicit unwatch landed")

        // Threshold crossing + ended completion-shaped final report during session A: suppressed.
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: sidA, now: 1012)
        await engine.step(now: 1012)
        await engine.endSession(sessionID: sidA, timeMs: 2_500_000, now: 1013)
        await engine.step(now: 1013)
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0, "session A never completes after the explicit unwatch")
        var history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 0)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let sidAThreshold = await thresholdTimelineCount(transport, sessionID: sidA)
        XCTAssertEqual(sidAThreshold, 0, "no completion-shaped report left for session A")

        // NEW session for the same key: a rewatch intent lifts the suppression.
        await D.begin(engine, sessionID: sidB, startTimeMs: D.belowThreshold, viewCountAtStart: 0, now: 1020)
        await engine.step(now: 1020) // started report below threshold → sidB established
        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: sidB, now: 1030)
        await engine.step(now: 1030)

        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "the new session auto-completes normally (suppression lifted)")
        let sidBThreshold = await thresholdTimelineCount(transport, sessionID: sidB)
        XCTAssertEqual(sidBThreshold, 1, "a completion-shaped report was emitted and reached the transport")
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "only the earlier explicit unscrobble was written")
        history = await engine.history(scope: D.scope)
        let completed = history.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.sessionID, sidB, "completed history is recorded for the rewatch session")
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
    }

    /// T2: a confirmed unwatch is reconstructed at `recover` from history and
    /// keeps protecting the intent-time session; a new session lifts it and
    /// auto-completes normally.
    func testRecoveredConfirmedUnwatchSuppressesIntentSessionAndNewSessionLiftsIt() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1_500)
        try await seedMirror(store, watched: true, count: 1, lastViewedAt: 1_500)
        let engineA = makeEngine(store: store, transport: transport)
        await engineA.activateScope(D.scope, now: 1010)
        let sidA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000011")!
        let sidB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000012")!

        await D.begin(engineA, sessionID: sidA, startTimeMs: D.belowThreshold, viewCountAtStart: 1, now: 1000)
        await engineA.step(now: 1000)
        await engineA.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)],
                                      scope: D.scope, now: 1005)
        await engineA.step(now: 1005)
        await engineA.step(now: 1007) // confirmed: markedUnwatched history at 1007
        // A plain below-threshold report stays pending in the store at crash time,
        // so recovery keeps session A active (does not finalize it).
        await engineA.handle(.seeked(timeMs: 260_000), sessionID: sidA, now: 1009)
        let historyA = await engineA.history(scope: D.scope)
        XCTAssertEqual(historyA.filter { $0.event == .markedUnwatched }.count, 1)

        // Crash → restart: recover reconstructs the stamp from history and restores session A.
        let restarted = await store.copyForRestart()
        let engineB = makeEngine(store: restarted, transport: transport)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        let sessionsAfterRecover = try await restarted.loadSessions(scope: D.scope)
        XCTAssertEqual(sessionsAfterRecover.first?.state, .active)

        // Still the unwatch intent session (no new beginSession): threshold report suppressed.
        await engineB.handle(.tick(timeMs: D.pastThreshold), sessionID: sidA, now: 2012)
        await engineB.step(now: 2012)
        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0,
                       "the restored intent session is protected by the reconstructed stamp")
        var rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        var history = await engineB.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 0)
        let sidAThreshold = await thresholdTimelineCount(transport, sessionID: sidA)
        XCTAssertEqual(sidAThreshold, 0)

        // Finish the intent session below the threshold (plain progress).
        await engineB.endSession(sessionID: sidA, timeMs: D.midItem, now: 2014)
        await engineB.step(now: 2014)
        rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)

        // A NEW session for the key lifts the recovered stamp and auto-completes.
        await D.begin(engineB, sessionID: sidB, startTimeMs: D.belowThreshold, viewCountAtStart: 0, now: 2020)
        await engineB.step(now: 2020)
        await engineB.handle(.tick(timeMs: D.pastThreshold), sessionID: sidB, now: 2030)
        await engineB.step(now: 2030)
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "the new session after recovery completes normally")
        let sidBThreshold = await thresholdTimelineCount(transport, sessionID: sidB)
        XCTAssertEqual(sidBThreshold, 1)
        history = await engineB.history(scope: D.scope)
        let completed = history.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.sessionID, sidB)
        rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
    }

    /// T3: an unwatch that was still PENDING at crash reconciles and confirms
    /// after restart, and the confirmation stamps the suppression (symmetry
    /// with the confirmed-at-enqueue case): the restored intent session still
    /// cannot auto-complete in-process until a new session lifts the stamp.
    func testPendingUnwatchAtCrashStampsAtConfirmationAndIsLiftedByNewSession() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        await transport.setItem(D.key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 1_500)
        // The mirror's server cache does not know lastViewedAt yet (nil base
        // field = unconstrained): the started report's own lastViewedAt stamp
        // must not turn the pending unwatch's reconciliation into a conflict.
        try await seedMirror(store, watched: true, count: 1)
        let engineA = makeEngine(store: store, transport: transport)
        await engineA.activateScope(D.scope, now: 1010)
        let sidA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000021")!
        let sidB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000022")!

        await D.begin(engineA, sessionID: sidA, startTimeMs: D.belowThreshold, viewCountAtStart: 1, now: 1000)
        await engineA.step(now: 1000) // started report sent; sidA established
        await engineA.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)],
                                      scope: D.scope, now: 1005)
        // A plain below-threshold report keeps session A active across recovery.
        await engineA.handle(.seeked(timeMs: 260_000), sessionID: sidA, now: 1006)
        // Crash while the unscrobble is still PENDING (never sent; no markedUnwatched history yet).
        let queued = await engineA.rows(scope: D.scope)
        XCTAssertEqual(queued.map(\.kind), [.unscrobble, .timeline])
        XCTAssertEqual(queued.first?.status, .pending)
        let historyBeforeCrash = await engineA.history(scope: D.scope)
        XCTAssertEqual(historyBeforeCrash.filter { $0.event == .markedUnwatched }.count, 0)

        let restarted = await store.copyForRestart()
        let engineB = makeEngine(store: restarted, transport: transport)
        await engineB.activateScope(D.scope, now: 2000)
        await engineB.recover(scope: D.scope, now: 2000)
        let rowsAfterRecover = await engineB.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterRecover.map(\.kind), [.unscrobble, .timeline])
        XCTAssertEqual(rowsAfterRecover.first?.status, .pending)

        // Recover reconciles and sends the pending unwatch exactly once; it confirms at 2002.
        await engineB.step(now: 2000)
        var rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.contains { $0.kind == .unscrobble && $0.status == .sentUnconfirmed })
        await engineB.step(now: 2002)
        var setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "the recovered pending unwatch is sent exactly once")
        var item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0)
        let historyB = await engineB.history(scope: D.scope)
        XCTAssertEqual(historyB.filter { $0.event == .markedUnwatched }.count, 1)

        // Symmetry (observable in-process): the confirmation stamped the
        // suppression, so the restored intent session still cannot complete
        // until a new session lifts it.
        await engineB.handle(.tick(timeMs: D.pastThreshold), sessionID: sidA, now: 2012)
        await engineB.step(now: 2012)
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 0,
                       "confirmation-at-recover stamping suppresses the intent session")
        let sidAThreshold = await thresholdTimelineCount(transport, sessionID: sidA)
        XCTAssertEqual(sidAThreshold, 0)
        rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)

        // Finish session A below the threshold, then a NEW session lifts the stamp.
        await engineB.endSession(sessionID: sidA, timeMs: D.midItem, now: 2014)
        await engineB.step(now: 2014)
        rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        await D.begin(engineB, sessionID: sidB, startTimeMs: D.belowThreshold, viewCountAtStart: 0, now: 2020)
        await engineB.step(now: 2020)
        await engineB.handle(.tick(timeMs: D.pastThreshold), sessionID: sidB, now: 2030)
        await engineB.step(now: 2030)
        item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "a new session after the recovered unwatch completes normally")
        let sidBThreshold = await thresholdTimelineCount(transport, sessionID: sidB)
        XCTAssertEqual(sidBThreshold, 1)
        setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "only the explicit unwatch was ever written")
        let historyFinal = await engineB.history(scope: D.scope)
        let completed = historyFinal.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.sessionID, sidB)
        rows = await engineB.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
    }
}

/// Reusable one-shot ack gate for deterministic "ack in flight" tests.
private actor AckGate {
    private var armed = false
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arm() {
        armed = true
        arrived = false
        released = false
    }

    func waitForArrival() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func arriveAndWaitIfArmed() async {
        guard armed else { return }
        armed = false
        arrived = true
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

/// Wraps `ScriptedTransport`; when the gate is armed it holds the returned
/// ack after the server applied the timeline report.
private actor GatedTransport: SyncTransport {
    private let inner: ScriptedTransport
    private let gate: AckGate

    init(inner: ScriptedTransport, gate: AckGate) {
        self.inner = inner
        self.gate = gate
    }

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        let ack = try await inner.sendTimeline(report, sessionID: sessionID)
        await gate.arriveAndWaitIfArmed()
        return ack
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        try await inner.fetchWatchState(ratingKey: ratingKey)
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        try await inner.setWatched(ratingKey: ratingKey, watched: watched)
    }
}
