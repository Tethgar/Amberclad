import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Step 4: SyncEngine happy paths, ack routing, settle/confirm,
/// explicit intents, scope handling, status, and history recording.
final class SyncEngineTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func setup(now: TimeInterval = 1000) async -> (SyncInMemoryStore, ScriptedTransport, SyncEngine) {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        // Activate a little "later" than the scenario clock so the first
        // periodic poll (activate + 10 s) never interleaves with the short
        // row-level scenarios below; poll behavior has its own tests.
        await engine.activateScope(D.scope, now: now + 10)
        return (store, transport, engine)
    }

    // MARK: - Happy path

    func testSessionStartEmitsPlayingReportAndDeletesRowOn2xx() async throws {
        let (store, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "session start enqueues the playing report")
        XCTAssertEqual(rows.first?.kind, .timeline)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.sessionID, D.sessionID)
        XCTAssertEqual(rows.first?.commandID, 1)
        let storedSessionRaw1 = try await store.loadSessions(scope: D.scope).first
        let storedSession = try XCTUnwrap(storedSessionRaw1)
        XCTAssertEqual(storedSession.sessionID, D.sessionID)
        XCTAssertEqual(storedSession.state, .active)
        XCTAssertEqual(storedSession.snapshot.version, 1)

        await engine.step(now: 1000)

        let timelineCalls = await transport.timelineCalls()
        XCTAssertEqual(timelineCalls.count, 1)
        XCTAssertEqual(timelineCalls.first?.report?.state, "playing")
        XCTAssertEqual(timelineCalls.first?.report?.timeMs, D.belowThreshold)
        XCTAssertEqual(timelineCalls.first?.report?.offline, false)
        XCTAssertEqual(timelineCalls.first?.report?.ratingKey, D.key)

        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "non-mayComplete timeline row is deleted on 2xx")
        let mirrorRaw2 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw2)
        XCTAssertEqual(mirror.serverViewOffsetMs, D.belowThreshold)
        XCTAssertEqual(mirror.positionMs, D.belowThreshold)
        XCTAssertFalse(mirror.pending)
        XCTAssertEqual(mirror.title, "The Crossing")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.belowThreshold)
        XCTAssertEqual(item.viewCount, 0)
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.pending, 0)
        XCTAssertEqual(status.connectivity, .online)
        XCTAssertEqual(status.lastConfirmedAt, 1000)
        let overrides = await engine.mirrorOverrides(scope: D.scope)
        XCTAssertEqual(overrides[D.key]?.pending, false)
    }

    func testMayCompleteAckCompleteRefetchesAndDeletesWithoutScrobble() async throws {
        let (store, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // establish the session (progress ack)

        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)
        let crossingRows = await engine.rows(scope: D.scope)
        XCTAssertEqual(crossingRows.count, 1)
        XCTAssertEqual(crossingRows.first?.mayComplete, true)

        await engine.step(now: 1010)

        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1, "server's own rule completed the item")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertTrue(setWatched.isEmpty, "a `complete` ack never scrobbles on top")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "refetch resolved and deleted both the timeline and refetch rows")
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 1, "ack complete triggers exactly one confirmation refetch")
        let sessionRaw3 = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw3)
        XCTAssertTrue(session.snapshot.completionHandled)
        XCTAssertFalse(session.snapshot.scrobbleSent)
        let history = await engine.history(scope: D.scope)
        let completed = history.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.sessionID, D.sessionID)

        // No further completion work on later steps (periodic polling may still read).
        await engine.step(now: 1030)
        let timelineAfterSteadyState = await transport.timelineCalls()
        XCTAssertEqual(timelineAfterSteadyState.count, 2, "started + one threshold report")
        let setWatchedAfterSteadyState = await transport.setWatchedCalls()
        XCTAssertTrue(setWatchedAfterSteadyState.isEmpty, "steady state after completion is silent")
        let rowsAfterSteadyState = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterSteadyState.isEmpty)
    }

    func testMayCompleteAckIgnoreRefetchesAndScrobblesOnceWhenCountUnchanged() async throws {
        let (store, transport, engine) = await setup()
        // First report past the threshold: PMS ignores it (no completion).
        await D.begin(engine, startTimeMs: 2_500_000, now: 1000)
        await engine.step(now: 1000)

        let timelineAfterFirstSend = await transport.timelineCalls()
        XCTAssertEqual(timelineAfterFirstSend.count, 1, "only the threshold report was sent")
        let fetchesAfterFirstSend = await transport.fetchCalls()
        XCTAssertEqual(fetchesAfterFirstSend.count, 1, "the ignore ack triggered one refetch")
        let rowsAfterFirstSend = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterFirstSend.map(\.kind), [.scrobble],
                       "scrobble enqueued only after the refetch confirmed no completion")
        XCTAssertEqual(rowsAfterFirstSend.first?.status, .sentUnconfirmed)
        XCTAssertEqual(rowsAfterFirstSend.first?.settleAfter, 1001)
        XCTAssertEqual(rowsAfterFirstSend.first?.explicit, false, "automatic completion scrobble")
        let setWatchedAfterFirst = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedAfterFirst.count, 1)
        let historyAfterRefetch = await engine.history(scope: D.scope)
        XCTAssertEqual(historyAfterRefetch.filter { $0.event == .completed }.count, 1)

        // Settle refetch confirms the scrobble applied → row deleted, no second scrobble.
        await engine.step(now: 1001)
        let rowsAfterSettle = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterSettle.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let setWatchedCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedCalls.count, 1, "exactly one completion effect")

        // Idempotent afterwards: later steps never scrobble again.
        await engine.step(now: 1020)
        await engine.step(now: 1040)
        let setWatchedCallsAfter = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedCallsAfter.count, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
        let sessionRaw4 = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw4)
        XCTAssertTrue(session.snapshot.scrobbleSent)
        XCTAssertTrue(session.snapshot.completionHandled)
    }

    func testMayCompleteAckProgressRefetchesAndNeverScrobblesWhenCountBumped() async throws {
        let (store, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // established session

        await engine.handle(.tick(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1010)
        // Server completes the item (count bumped) but the ack says `progress`.
        await transport.queueAck(.progress(viewCount: 0, viewOffset: D.pastThreshold))
        await engine.step(now: 1010)

        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let setWatchedCalls = await transport.setWatchedCalls()
        XCTAssertTrue(setWatchedCalls.isEmpty, "count bumped → never scrobble on top")
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 1, "a progress ack past threshold triggers a refetch")
        let sessionRaw5 = try await store.loadSessions(scope: D.scope).first
        let session = try XCTUnwrap(sessionRaw5)
        XCTAssertTrue(session.snapshot.completionHandled)
        XCTAssertFalse(session.snapshot.scrobbleSent)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
    }

    func testScrobbleEnqueuedOnlyAfterConfirmedNoCompletion() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: 2_500_000, now: 1000)
        // The timeline send succeeds (ignored first past-threshold report); the
        // ack-triggered confirmation refetch fails with a transport error.
        await transport.queueFaults([nil, .transport])
        await engine.step(now: 1000)

        let setWatchedAfterFailedRefetch = await transport.setWatchedCalls()
        XCTAssertTrue(setWatchedAfterFailedRefetch.isEmpty,
                      "no scrobble before the no-completion refetch confirms")
        let rowsAfterFailedRefetch = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterFailedRefetch.isEmpty,
                      "the tracker re-arms completion through the next heartbeat")
        let itemAfterFailedRefetch = await transport.item(D.key)
        XCTAssertEqual(itemAfterFailedRefetch.viewCount, 0)

        // Heartbeat (10 s later) re-emits the threshold report; the refetch now
        // succeeds with the count unchanged → one scrobble, then confirmed.
        await engine.step(now: 1010)
        let rowsAfterConfirm = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterConfirm.map(\.kind), [.scrobble])
        XCTAssertEqual(rowsAfterConfirm.first?.status, .sentUnconfirmed)
        let setWatchedAfterConfirm = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedAfterConfirm.count, 1,
                       "scrobble enqueued only after confirmed no completion")
        let itemAfterConfirm = await transport.item(D.key)
        XCTAssertEqual(itemAfterConfirm.viewCount, 1)

        await engine.step(now: 1011)
        let rowsFinal = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsFinal.isEmpty)
        let setWatchedFinal = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedFinal.count, 1, "never a second completion")
    }

    func testTransportFailureBacksOffWithoutLosingRow() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.transport)
        await engine.step(now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "transport failure never loses the row")
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 1)
        XCTAssertEqual(rows.first?.nextAttemptAt, 1001, "base 1 s backoff from the injected random")
        XCTAssertNotNil(rows.first?.lastError)
        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .offline)
        let callsAfterFailure = await transport.timelineCalls()
        XCTAssertEqual(callsAfterFailure.count, 1)

        // Not due yet: no new attempt.
        await engine.step(now: 1000.5)
        let callsBeforeBackoff = await transport.timelineCalls()
        XCTAssertEqual(callsBeforeBackoff.count, 1)

        // Backoff elapsed → retried and confirmed.
        await engine.step(now: 1001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .online)
        let callsAfterRetry = await transport.timelineCalls()
        XCTAssertEqual(callsAfterRetry.count, 2)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.belowThreshold)
    }

    func test5xxRetriesWithBackoffAndCaps() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFaults([.http(500), .http(500), .http(500), .http(500), .http(500)])

        await engine.step(now: 1000)
        let rowRaw6 = await engine.rows(scope: D.scope).first
        var row = try XCTUnwrap(rowRaw6)
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.attempts, 1)
        XCTAssertEqual(row.nextAttemptAt, 1001)

        await engine.step(now: 1000.9) // not due
        var calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 1)

        await engine.step(now: 1001)
        let rowRaw7 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw7)
        XCTAssertEqual(row.attempts, 2)
        XCTAssertEqual(row.nextAttemptAt, 1003, "2 s backoff")

        await engine.step(now: 1003)
        let rowRaw8 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw8)
        XCTAssertEqual(row.attempts, 3)
        XCTAssertEqual(row.nextAttemptAt, 1007, "4 s backoff")

        await engine.step(now: 1007)
        let rowRaw9 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw9)
        XCTAssertEqual(row.attempts, 4)
        XCTAssertEqual(row.nextAttemptAt, 1015, "8 s backoff")

        await engine.step(now: 1015)
        let rowRaw10 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw10)
        XCTAssertEqual(row.attempts, 5)
        XCTAssertEqual(row.status, .failed, "gives up after maxCompletionAttempts (5)")
        XCTAssertNil(row.nextAttemptAt)
        XCTAssertNotNil(row.lastError)
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 5, "bounded: five attempts total")

        // Failed rows are visible but never retried automatically.
        let failedRowID = row.rowID
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.failed, 1)
        XCTAssertEqual(status.rows.first?.ratingKey, D.key)
        // End the session so no heartbeat creates fresh rows, then step far ahead.
        await engine.endSession(sessionID: D.sessionID, timeMs: D.midItem, now: 1016)
        await engine.step(now: 1016) // sends the final stopped report
        let callsAfterStop = await transport.timelineCalls()
        XCTAssertEqual(callsAfterStop.count, 6, "5 failed attempts + the stopped report")
        await engine.step(now: 2000)
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 6, "the failed row is never retried automatically")
        let remainingRows = await engine.rows(scope: D.scope)
        let failedRow = try XCTUnwrap(remainingRows.first { $0.rowID == failedRowID })
        XCTAssertEqual(failedRow.status, .failed)
        XCTAssertEqual(failedRow.attempts, 5)
    }

    func test404DropsRowAndSurfacesError() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.http(404))
        await engine.step(now: 1000)

        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "404 drops the row")
        let status = await engine.status(scope: D.scope)
        let error = try XCTUnwrap(status.lastError)
        XCTAssertTrue(error.contains("no longer exists"), "surfaces an actionable error: \(error)")
        let calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(status.failed, 0, "dropped, not left failed")
    }

    func test403AndTokenExpiredParkScopeKeepingRows() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.http(403))
        await engine.step(now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "403 keeps the row")
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 0, "auth failures do not consume attempts")
        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .needsAuth)
        var calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 1)

        // Parked: nothing is sent, rows stay put.
        await engine.step(now: 1001)
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 1, "parked scope sends nothing")

        // Re-auth, then the token expires again (498-style `.tokenExpired`) → parked again.
        await engine.markReauthenticated(D.scope, now: 1002)
        await transport.queueFault(.tokenExpired)
        await engine.step(now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.attempts, 0)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .needsAuth)
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 2)

        // Still parked until re-auth.
        await engine.step(now: 1003)
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 2)
    }

    func testReauthResumesFlush() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.tokenExpired)
        await engine.step(now: 1000)

        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .needsAuth)
        let parkedRows = await engine.rows(scope: D.scope)
        XCTAssertEqual(parkedRows.count, 1)
        var calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 1)

        await engine.markReauthenticated(D.scope, now: 1001)
        await engine.step(now: 1001)

        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "flush resumes automatically after re-auth")
        calls = await transport.timelineCalls()
        XCTAssertEqual(calls.count, 2)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .online)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.belowThreshold)
    }

    func testOfflineEnqueuedRowSentWithOfflineFlagAndOriginalUpdated() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.transport)
        await engine.step(now: 1000) // fails → connectivity offline, row pending with backoff
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .offline)

        // While offline, a seek emits a new report that coalesces into the pending row.
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        let rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "offline ticks coalesce into the one pending row")
        let offlineRow = rows[0]
        XCTAssertTrue(offlineRow.offline, "enqueued while offline → offline flag")
        XCTAssertEqual(offlineRow.eventEpoch, 1002, "original event epoch preserved")
        guard case .timeline(let queued) = offlineRow.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(queued.timeMs, 300_000)
        XCTAssertEqual(queued.updated, 1002)

        // Connectivity returns; the row is sent with offline=1 and the ORIGINAL updated epoch.
        await engine.step(now: 1003)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2)
        let sent = try XCTUnwrap(timeline.last?.report)
        XCTAssertEqual(sent.offline, true, "flushed offline report carries offline=1")
        XCTAssertEqual(sent.updated, 1002, "updated is the original event epoch, not the send time")
        XCTAssertEqual(sent.timeMs, 300_000)
        XCTAssertEqual(sent.state, "playing")
        let remaining = await engine.rows(scope: D.scope)
        XCTAssertTrue(remaining.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 300_000)
    }

    // MARK: - Explicit intents

    func testExplicitScrobbleSettleConfirmsAndDeletes() async throws {
        let (store, transport, engine) = await setup()
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kind, .scrobble)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.explicit, true)
        XCTAssertNil(rows.first?.sessionID)
        XCTAssertEqual(rows.first?.base?.viewCount, 0)
        let optimisticRaw11 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let optimistic = try XCTUnwrap(optimisticRaw11)
        XCTAssertEqual(optimistic.source, .explicit)
        XCTAssertTrue(optimistic.watched)
        XCTAssertTrue(optimistic.pending)
        let beforeConfirm = await engine.history(scope: D.scope)
        XCTAssertTrue(beforeConfirm.isEmpty, "history is recorded only on confirmation")

        await engine.step(now: 1000)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .sentUnconfirmed)
        XCTAssertEqual(rows.first?.settleAfter, 1002, "explicit settle window 1.5 s, rounded up")
        let setWatched = await transport.setWatchedCalls()
        XCTAssertEqual(setWatched.count, 1)
        let itemAfterPut = await transport.item(D.key)
        XCTAssertEqual(itemAfterPut.viewCount, 1)

        // Not confirmed before the settle window elapses.
        await engine.step(now: 1001.9)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .sentUnconfirmed)

        // Settle refetch confirms the intent → row deleted, mark recorded once.
        await engine.step(now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let mirrorRaw12 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw12)
        XCTAssertFalse(mirror.pending)
        XCTAssertTrue(mirror.watched)
        XCTAssertEqual(mirror.playCount, 1)
        XCTAssertEqual(mirror.source, .server)
        let history = await engine.history(scope: D.scope)
        let marks = history.filter { $0.event == .markedWatched }
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(marks.first?.title, "The Crossing")
        XCTAssertEqual(history.count, 1)
        let setWatchedAfter = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedAfter.count, 1)
    }

    func testExplicitScrobbleUnchangedAfterSettleRetriesBoundedThenFails() async throws {
        let (_, transport, engine) = await setup()
        await transport.setDropWrites(true) // server acks 2xx but never applies the change
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)

        await engine.step(now: 1000) // send #1 → sent_unconfirmed, settle 1002
        let rowRaw13 = await engine.rows(scope: D.scope).first
        var row = try XCTUnwrap(rowRaw13)
        XCTAssertEqual(row.status, .sentUnconfirmed)

        await engine.step(now: 1002) // settle #1: unchanged → pending, attempts 1, next 1003
        let rowRaw14 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw14)
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.attempts, 1)
        XCTAssertEqual(row.nextAttemptAt, 1003)
        var setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)

        await engine.step(now: 1003) // send #2 → settle 1005
        let rowRaw15 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw15)
        XCTAssertEqual(row.status, .sentUnconfirmed)
        await engine.step(now: 1005) // settle #2: unchanged → pending, attempts 2, next 1007
        let rowRaw16 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw16)
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.attempts, 2)
        XCTAssertEqual(row.nextAttemptAt, 1007)

        await engine.step(now: 1007) // send #3 → settle 1009
        await engine.step(now: 1009) // settle #3: unchanged, budget exhausted → failed
        let rowRaw17 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw17)
        XCTAssertEqual(row.status, .failed, "bounded by maxExplicitAttempts (3)")
        XCTAssertEqual(row.attempts, 3)
        XCTAssertNotNil(row.lastError)
        setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 3)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 3)
        let itemAfterFailure = await transport.item(D.key)
        XCTAssertEqual(itemAfterFailure.viewCount, 0)
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.failed, 1)
        let historyBeforeRetry = await engine.history(scope: D.scope)
        XCTAssertTrue(historyBeforeRetry.isEmpty, "an unapplied intent is never recorded as confirmed")

        // Manual Retry reconciles first, then re-sends and confirms.
        await transport.setDropWrites(false)
        await engine.retry(rowID: row.rowID, now: 1010)
        await engine.step(now: 1010) // reconcile fetch + send → settle 1012
        let rowRaw18 = await engine.rows(scope: D.scope).first
        row = try XCTUnwrap(rowRaw18)
        XCTAssertEqual(row.status, .sentUnconfirmed)
        await engine.step(now: 1012)
        let rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    func testExplicitUnscrobbleConfirmsAfterSettle() async throws {
        let (store, transport, engine) = await setup()
        await transport.setItem(D.key, viewCount: 1, lastViewedAt: 1_500)
        let seeded = WatchStateRow(scope: D.scope, ratingKey: D.key, watched: true, playCount: 1,
                                   lastViewedAt: 1_500, serverWatched: true, serverPlayCount: 1,
                                   serverLastViewedAt: 1_500, serverSyncedAt: 900,
                                   localUpdatedAt: 900, source: .server)
        try await store.commit(SyncCommit(upsertMirror: [seeded]))
        await engine.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.kind, .unscrobble)
        XCTAssertEqual(rows.first?.base?.viewCount, 1)
        let optimisticRaw19 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let optimistic = try XCTUnwrap(optimisticRaw19)
        XCTAssertEqual(optimistic.source, .explicit)
        XCTAssertFalse(optimistic.watched)
        XCTAssertEqual(optimistic.playCount, 0)
        XCTAssertNil(optimistic.lastViewedAt)

        await engine.step(now: 1000)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.first?.status, .sentUnconfirmed)
        XCTAssertEqual(rows.first?.settleAfter, 1002)
        let itemAfterPut = await transport.item(D.key)
        XCTAssertEqual(itemAfterPut.viewCount, 0)
        XCTAssertNil(itemAfterPut.lastViewedAt)

        await engine.step(now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)
        let mirrorRaw20 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw20)
        XCTAssertFalse(mirror.pending)
        XCTAssertFalse(mirror.watched)
        XCTAssertEqual(mirror.playCount, 0)
        XCTAssertNil(mirror.lastViewedAt)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .markedUnwatched }.count, 1)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)
    }

    func testExplicitConflictWhenRemoteChangedAfterBase() async throws {
        let (store, transport, engine) = await setup()
        await transport.setItem(D.key, viewCount: 1, lastViewedAt: 1_500)
        // Mirror cache from a prior poll: the item is watched with count 1.
        let seeded = WatchStateRow(scope: D.scope, ratingKey: D.key, watched: true, playCount: 1,
                                   lastViewedAt: 1_500, serverWatched: true, serverPlayCount: 1,
                                   serverLastViewedAt: 1_500, serverSyncedAt: 900,
                                   localUpdatedAt: 900, source: .server)
        try await store.commit(SyncCommit(upsertMirror: [seeded]))

        await engine.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        let queuedRaw21 = await engine.rows(scope: D.scope).first
        let queued = try XCTUnwrap(queuedRaw21)
        XCTAssertEqual(queued.base?.viewCount, 1, "base captured from the mirror's server cache")

        await engine.step(now: 1000) // PUT unscrobble succeeds → sent_unconfirmed, settle 1002
        let itemAfterUnscrobble = await transport.item(D.key)
        XCTAssertEqual(itemAfterUnscrobble.viewCount, 0)

        // After the local intent (and its base), another device re-watches the item.
        await transport.setItem(D.key, viewCount: 2, lastViewedAt: 1_600)
        await engine.step(now: 1002)

        let rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .conflict, "remote changed in another way → visible conflict")
        XCTAssertNotNil(rows.first?.lastError)
        let mirrorRaw22 = try await store.mirror(scope: D.scope, ratingKey: D.key)
        let mirror = try XCTUnwrap(mirrorRaw22)
        XCTAssertTrue(mirror.watched, "the server state is kept on conflict")
        XCTAssertEqual(mirror.playCount, 2)
        let history = await engine.history(scope: D.scope)
        XCTAssertFalse(history.contains { $0.event == .markedUnwatched })
        let status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.conflict, 1)

        // The user can discard the conflicting intent.
        await engine.discard(rowID: rows[0].rowID, now: 1003)
        let afterDiscard = await engine.rows(scope: D.scope)
        XCTAssertTrue(afterDiscard.isEmpty)
    }

    func testMarkWatchedOnAlreadyWatchedIsNoOp() async throws {
        let (store, transport, engine) = await setup()
        let watched = WatchStateRow(scope: D.scope, ratingKey: D.key, watched: true, playCount: 2,
                                    lastViewedAt: 1_500, serverWatched: true, serverPlayCount: 2,
                                    serverLastViewedAt: 1_500, serverSyncedAt: 900,
                                    localUpdatedAt: 900, source: .server)
        try await store.commit(SyncCommit(upsertMirror: [watched]))

        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty, "Mark Watched on a server-watched item is a no-op")
        await engine.step(now: 1000)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertTrue(setCalls.isEmpty)

        // Repeating Mark Watched is still a no-op.
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1001)
        rows = await engine.rows(scope: D.scope)
        XCTAssertTrue(rows.isEmpty)

        // A pending unscrobble is a real intent; Mark Watched then reverses it in place.
        await engine.enqueueExplicit([.markUnwatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.unscrobble])
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1003)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.kind), [.scrobble], "reversal replaces the pending intent in place")
        XCTAssertEqual(rows.count, 1)

        // Mark Unwatched on an unwatched item is a no-op.
        let unwatchedStore = SyncInMemoryStore()
        let engine2 = makeEngine(store: unwatchedStore, transport: ScriptedTransport())
        await engine2.activateScope(D.scope, now: 1000)
        await engine2.enqueueExplicit([.markUnwatched("999", snapshot: nil)], scope: D.scope, now: 1000)
        let rows2 = await engine2.rows(scope: D.scope)
        XCTAssertTrue(rows2.isEmpty)
    }

    func testBulkIntentPartialFailureKeepsFailedLeavesVisible() async throws {
        let (store, transport, engine) = await setup()
        let leaves = ["101", "102", "103"]
        for leaf in leaves { await transport.setItem(leaf, viewCount: 0) }
        await engine.enqueueExplicit(leaves.map { .markWatched($0, snapshot: nil) }, scope: D.scope, now: 1000)
        let queued = await engine.rows(scope: D.scope)
        XCTAssertEqual(queued.map(\.ratingKey), leaves, "one intent per leaf, in order")

        // Leaf 102 gets an HTTP 400 (client error → failed); the others succeed.
        await transport.queueFaults([nil, .http(400), nil])
        await engine.step(now: 1000)

        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first { $0.ratingKey == "101" }?.status, .sentUnconfirmed)
        XCTAssertEqual(rows.first { $0.ratingKey == "102" }?.status, .failed)
        XCTAssertEqual(rows.first { $0.ratingKey == "103" }?.status, .sentUnconfirmed)
        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.failed, 1)
        XCTAssertEqual(status.unconfirmed, 2)
        XCTAssertTrue(status.rows.contains { $0.ratingKey == "102" && $0.status == .failed && $0.lastError != nil })

        // Settles confirm the two successful leaves; the failed leaf stays visible.
        await engine.step(now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.map(\.ratingKey), ["102"], "only the failed leaf remains visible")
        XCTAssertEqual(rows.first?.status, .failed)
        let item101 = await transport.item("101")
        let item102 = await transport.item("102")
        let item103 = await transport.item("103")
        XCTAssertEqual(item101.viewCount, 1)
        XCTAssertEqual(item102.viewCount, 0)
        XCTAssertEqual(item103.viewCount, 1)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.failed, 1)
        XCTAssertEqual(status.pending, 0)
        XCTAssertEqual(status.unconfirmed, 0)
        let mirror102Raw23 = try await store.mirror(scope: D.scope, ratingKey: "102")
        let mirror102 = try XCTUnwrap(mirror102Raw23)
        XCTAssertFalse(mirror102.pending)
    }

    // MARK: - Scope / end / status

    func testScopeDeactivationBlocksOldScopeRows() async throws {
        let store = SyncInMemoryStore()
        let transportA = ScriptedTransport()
        let transportB = ScriptedTransport()
        let scopeA = D.scope
        let scopeB = D.otherScope
        let engine = SyncEngine(store: store, transportProvider: { scope in
            scope == scopeA ? transportA : transportB
        }, random: { 0.5 })
        await engine.activateScope(scopeA, now: 1000)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: scopeA, now: 1000)

        // The bounded flush attempt fails (transport) → the row stays durable for scope A.
        await transportA.queueFault(.transport)
        let outcome = await engine.deactivateScope(flushTimeout: 0.5, now: 1001)
        XCTAssertEqual(outcome, .timedOut(remaining: 1))
        let rowsAfterDeactivate = await engine.rows(scope: scopeA)
        XCTAssertEqual(rowsAfterDeactivate.count, 1)
        XCTAssertEqual(rowsAfterDeactivate.first?.scope, scopeA)
        await transportA.queueFault(nil) // transport healthy from now on

        // No active scope: step sends nothing.
        await engine.step(now: 1002)
        var callsA = await transportA.allCalls()
        XCTAssertEqual(callsA.count, 1, "old-scope rows are not sent once deactivated")

        // Switching to another scope never touches the old scope's rows.
        await engine.activateScope(scopeB, now: 1010)
        await engine.step(now: 1010)
        await engine.step(now: 1100)
        callsA = await transportA.allCalls()
        XCTAssertEqual(callsA.count, 1, "active scope B never flushes old scope A rows")
        let callsB = await transportB.allCalls()
        XCTAssertTrue(callsB.isEmpty)
        let stillThere = await engine.rows(scope: scopeA)
        XCTAssertEqual(stillThere.count, 1)

        // Switching back to A unblocks its rows and flushes them.
        await engine.activateScope(scopeA, now: 1200)
        await engine.step(now: 1200) // reconcile + send → sent_unconfirmed
        await engine.step(now: 1202) // settle confirms and deletes
        let remaining = await engine.rows(scope: scopeA)
        XCTAssertTrue(remaining.isEmpty)
        let setCalls = await transportA.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 2, "one failed flush attempt + one successful send on reactivation")
        let item = await transportA.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    func testLateStopForFinishedSessionIsIgnored() async throws {
        let (store, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)

        await engine.endSession(sessionID: D.sessionID, timeMs: 250_000, now: 1001)
        // Late events for the ended session are ignored (no new rows).
        await engine.handle(.progress(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        let rowsAfterLateEvents = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfterLateEvents.count, 1)
        XCTAssertEqual(rowsAfterLateEvents.first?.kind, .timeline)

        await engine.step(now: 1002) // sends the final stopped report
        let rowsAfterStop = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterStop.isEmpty)
        let endedRaw24 = try await store.loadSessions(scope: D.scope).first
        let ended = try XCTUnwrap(endedRaw24)
        XCTAssertEqual(ended.state, .ended)

        // A late second stop for the finished session is ignored.
        await engine.endSession(sessionID: D.sessionID, timeMs: 310_000, now: 1003)
        await engine.handle(.stopped(timeMs: 310_000), sessionID: D.sessionID, now: 1003)
        await engine.step(now: 1003)
        let rowsAfterLateStop = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterLateStop.isEmpty)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "started + one stopped report")
        XCTAssertEqual(timeline.last?.report?.state, "stopped")
        XCTAssertEqual(timeline.last?.report?.timeMs, 250_000)
        let endedAfterRaw25 = try await store.loadSessions(scope: D.scope).first
        let endedAfter = try XCTUnwrap(endedAfterRaw25)
        XCTAssertEqual(endedAfter.state, .ended)
    }

    func testStatusCountsScopedAndErrorsRedacted() async throws {
        let (store, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await transport.queueFault(.transportDiagnostic("request failed: X-Plex-Token=super-secret-SENTINEL-999"))
        await engine.step(now: 1000)

        // Rows for another scope (committed directly) must never leak into scope A's status.
        let rowB1 = OutboxRow(scope: D.otherScope, ratingKey: "20082", kind: .timeline,
                              status: .sentUnconfirmed, payload: .explicit, eventEpoch: 900,
                              commandID: 1, settleAfter: 1005, createdAt: 900, updatedAt: 900)
        let rowB2 = OutboxRow(scope: D.otherScope, ratingKey: "20083", kind: .scrobble,
                              status: .failed, payload: .explicit, explicit: true, eventEpoch: 900,
                              commandID: 2, lastError: "HTTP 400", createdAt: 900, updatedAt: 900)
        try await store.commit(SyncCommit(upsertRows: [rowB1, rowB2]))

        let statusA = await engine.status(scope: D.scope)
        XCTAssertEqual(statusA.scope, D.scope)
        XCTAssertEqual(statusA.pending, 1)
        XCTAssertEqual(statusA.sending, 0)
        XCTAssertEqual(statusA.unconfirmed, 0)
        XCTAssertEqual(statusA.failed, 0)
        XCTAssertEqual(statusA.conflict, 0)
        XCTAssertEqual(statusA.rows.map(\.ratingKey), [D.key], "rows are scoped to A")
        XCTAssertEqual(statusA.connectivity, .offline)
        let errorA = try XCTUnwrap(statusA.lastError)
        XCTAssertTrue(errorA.contains("<redacted>"), "error is redacted: \(errorA)")
        XCTAssertFalse(errorA.contains("SENTINEL"), "token-like values never surface: \(errorA)")

        let statusB = await engine.status(scope: D.otherScope)
        XCTAssertEqual(statusB.scope, D.otherScope)
        XCTAssertEqual(statusB.pending, 0)
        XCTAssertEqual(statusB.unconfirmed, 1)
        XCTAssertEqual(statusB.failed, 1)
        XCTAssertEqual(statusB.rows.map(\.ratingKey).sorted(), ["20082", "20083"])
        XCTAssertNil(statusB.lastError)
        XCTAssertEqual(statusB.connectivity, .unknown)
    }

    func testSuccessfulSendUpdatesLastConfirmedAt() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000)
        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.lastConfirmedAt, 1000)

        // Nothing due 5 s later: the timestamp does not move.
        await engine.step(now: 1005)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.lastConfirmedAt, 1000)

        // A later successful send advances it.
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1006)
        await engine.step(now: 1006)
        status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.lastConfirmedAt, 1006)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2)
        XCTAssertEqual(timeline.last?.report?.timeMs, 300_000)
    }
}

/// Phase 4 Step 4: local history recording (started / stopped / completed /
/// explicit marks), clear-as-tombstone, and scope isolation.
final class SyncEngineHistoryTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func setup(now: TimeInterval = 1000) async -> (SyncInMemoryStore, ScriptedTransport, SyncEngine) {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        // Activate a little "later" than the scenario clock so the first
        // periodic poll (activate + 10 s) never interleaves with the short
        // row-level scenarios below; poll behavior has its own tests.
        await engine.activateScope(D.scope, now: now + 10)
        return (store, transport, engine)
    }

    func testStartedAndStoppedRecordedInOrder() async throws {
        let (_, _, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.handle(.paused(timeMs: 300_000), sessionID: D.sessionID, now: 1001)
        await engine.handle(.resumed(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        await engine.endSession(sessionID: D.sessionID, timeMs: 320_000, now: 1003)
        await engine.step(now: 1003)

        let entries = await engine.history(scope: D.scope)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.map(\.event), [.stopped, .started], "newest first")
        let inOrder = entries.sorted { $0.id < $1.id }
        XCTAssertEqual(inOrder.map(\.event), [.started, .stopped], "started precedes stopped in insertion order")
        XCTAssertEqual(inOrder.map(\.occurredAt), [1000, 1003])
        let started = try XCTUnwrap(entries.first { $0.event == .started })
        let stopped = try XCTUnwrap(entries.first { $0.event == .stopped })
        XCTAssertEqual(started.sessionID, D.sessionID)
        XCTAssertEqual(stopped.sessionID, D.sessionID)
        XCTAssertEqual(started.title, "The Crossing")
        XCTAssertEqual(started.seriesTitle, "Star Trek: Enterprise")
        XCTAssertEqual(started.episodeCode, "S2 · E18")
        XCTAssertEqual(stopped.positionMs, 320_000)
        XCTAssertEqual(stopped.ratingKey, D.key)
        XCTAssertNil(started.deletedAt)
    }

    func testCompletedRecordedAtMostOncePerSession() async throws {
        let (_, transport, engine) = await setup()
        await D.begin(engine, startTimeMs: 2_500_000, now: 1000)
        await engine.step(now: 1000) // ignore → refetch → scrobble → completed recorded
        var history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
        XCTAssertEqual(history.filter { $0.event == .completed }.first?.sessionID, D.sessionID)

        // Settle confirms; further ticks, polls and steps never record another completion.
        await engine.step(now: 1001)
        await engine.handle(.tick(timeMs: 2_560_000), sessionID: D.sessionID, now: 1010)
        await engine.step(now: 1010)
        await engine.reconcile(reason: .manualRefresh, now: 1020)
        await engine.step(now: 1020)
        await engine.step(now: 1100)
        history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
        XCTAssertEqual(history.filter { $0.event == .started }.count, 1)
        XCTAssertEqual(history.count, 2, "started + exactly one completed entry")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
    }

    func testExplicitMarkRecordsMarkedWatchedOnce() async throws {
        let (_, transport, engine) = await setup()
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        let before = await engine.history(scope: D.scope)
        XCTAssertTrue(before.isEmpty)

        await engine.step(now: 1000)
        let unconfirmed = await engine.history(scope: D.scope)
        XCTAssertTrue(unconfirmed.isEmpty, "not recorded until the settle refetch confirms")

        await engine.step(now: 1002)
        var marked = (await engine.history(scope: D.scope)).filter { $0.event == .markedWatched }
        XCTAssertEqual(marked.count, 1)
        XCTAssertEqual(marked.first?.title, "The Crossing")
        XCTAssertEqual(marked.first?.ratingKey, D.key)
        XCTAssertEqual(marked.first?.occurredAt, 1002)
        XCTAssertNil(marked.first?.sessionID)

        // Repeating the intent / polling again never records a second mark.
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1003)
        await engine.step(now: 1003)
        await engine.reconcile(reason: .manualRefresh, now: 1010)
        await engine.step(now: 1010)
        marked = (await engine.history(scope: D.scope)).filter { $0.event == .markedWatched }
        XCTAssertEqual(marked.count, 1)
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1)
    }

    func testClearHistoryAddsNoOutboxRow() async throws {
        let (store, transport, engine) = await setup()
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)], scope: D.scope, now: 1000)
        await engine.step(now: 1000)
        await engine.step(now: 1002)
        let rowsBefore = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsBefore.isEmpty)
        let historyBefore = await engine.history(scope: D.scope)
        XCTAssertEqual(historyBefore.count, 1)

        await engine.clearHistory(scope: D.scope, now: 2000)

        let rowsAfter = await engine.rows(scope: D.scope)
        XCTAssertEqual(rowsAfter, rowsBefore, "clearing history adds no outbox row")
        let visible = await engine.history(scope: D.scope)
        XCTAssertTrue(visible.isEmpty)
        let all = try await store.history(scope: D.scope, includeDeleted: true, limit: nil)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.deletedAt, 2000, "clear writes a tombstone")
        let setCalls = await transport.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 1, "clearing history never changes Plex watch state")

        // Step after clearing still does no work and creates no rows.
        await engine.step(now: 2010)
        let rowsAfterStep = await engine.rows(scope: D.scope)
        XCTAssertTrue(rowsAfterStep.isEmpty)
    }

    func testHistoryScopeIsolated() async throws {
        let (store, _, engine) = await setup()
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.endSession(sessionID: D.sessionID, timeMs: 250_000, now: 1001)
        await engine.step(now: 1001)
        let scoped = await engine.history(scope: D.scope)
        XCTAssertEqual(scoped.count, 2)

        let emptyOther = await engine.history(scope: D.otherScope)
        XCTAssertTrue(emptyOther.isEmpty, "history for another scope is empty")

        // History committed for the other scope stays there.
        let otherEntry = HistoryEntry(scope: D.otherScope, ratingKey: "20082", mediaType: "movie",
                                      title: "Ray Gunn", event: .markedWatched, occurredAt: 500)
        try await store.commit(SyncCommit(history: [otherEntry]))

        await engine.clearHistory(scope: D.scope, now: 2000)
        let clearedA = await engine.history(scope: D.scope)
        XCTAssertTrue(clearedA.isEmpty)
        let visibleB = await engine.history(scope: D.otherScope)
        XCTAssertEqual(visibleB.count, 1)
        XCTAssertEqual(visibleB.first?.ratingKey, "20082")
        let allB = try await store.history(scope: D.otherScope, includeDeleted: true, limit: nil)
        XCTAssertNil(allB.first?.deletedAt, "clearing scope A never tombstones scope B")
        let allA = try await store.history(scope: D.scope, includeDeleted: true, limit: nil)
        XCTAssertTrue(allA.allSatisfy { $0.deletedAt == 2000 })
    }
}
