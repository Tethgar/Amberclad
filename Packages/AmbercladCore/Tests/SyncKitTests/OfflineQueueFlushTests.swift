import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 6 Step 8: prove the *existing* offline→flush contract end-to-end for
/// the downloads/offline-playback path — no SyncEngine changes here, only
/// tests that pin the behaviour the feature relies on:
///
/// - a report enqueued while connectivity is `.offline` carries the `offline`
///   flag and keeps its **original** event epoch (`updated`), not the send time;
/// - the reconnect flush sends `offline=1` with that original epoch;
/// - completion happens **exactly once**, with no duplicate scrobble.
///
/// Uses the shared `ScriptedTransport` + `SyncInMemoryStore` doubles. Reports
/// coalesce via `.seeked` (an immediately-emitting event) — `.tick` is
/// heartbeat-gated and would not emit inside these short windows.
final class OfflineQueueFlushTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func setup(now: TimeInterval = 1000) async -> (SyncInMemoryStore, ScriptedTransport, SyncEngine) {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        // Activate a little "later" than the scenario clock so the first
        // periodic poll (activate + 10 s) never interleaves with the short
        // row-level scenarios below.
        await engine.activateScope(D.scope, now: now + 10)
        return (store, transport, engine)
    }

    // MARK: - Offline flag + original epoch survive the flush

    /// Playback starts while the network is down: the start report fails and
    /// parks the scope `.offline`. A seek enqueued while offline coalesces
    /// into the pending row stamped `offline` with the ORIGINAL event epoch.
    /// The reconnect flush carries `offline=1` + that original epoch (a
    /// below-threshold report — this test is about the flag/epoch, not
    /// completion).
    func testOfflineEnqueuedRowCarriesOfflineFlagAndFlushesWithOriginalUpdated() async throws {
        let (_, transport, engine) = await setup()
        // The network is already down when playback begins.
        await transport.queueFault(.transport)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // send fails → connectivity offline, row parked

        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .offline, "transport failure marks the scope offline")
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "the start report survives the transport failure")
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertEqual(rows.first?.attempts, 1)
        XCTAssertNotNil(rows.first?.lastError)

        // Playback continues offline; the seek coalesces into the pending row
        // and stamps it offline with the ORIGINAL event epoch.
        await engine.handle(.seeked(timeMs: 300_000), sessionID: D.sessionID, now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "offline reports coalesce into the one pending row")
        let offlineRow = rows[0]
        XCTAssertTrue(offlineRow.offline, "enqueued while offline → offline flag")
        XCTAssertEqual(offlineRow.eventEpoch, 1002, "original event epoch preserved")
        guard case .timeline(let queued) = offlineRow.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(queued.timeMs, 300_000)
        XCTAssertEqual(queued.updated, 1002, "updated is the event epoch, not the send time")

        // Connectivity returns: the flush carries offline=1 and the original
        // epoch. (A reconcile refetch may precede the send — the earlier
        // transport failure flagged the row — so fetch counts are not asserted.)
        await engine.step(now: 1003)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "start attempt + reconnect flush")
        let sent = try XCTUnwrap(timeline.last?.report)
        XCTAssertEqual(sent.offline, true, "flushed offline report carries offline=1")
        XCTAssertEqual(sent.updated, 1002, "updated is the original event epoch, not the send time")
        XCTAssertEqual(sent.timeMs, 300_000)
        XCTAssertEqual(sent.state, "playing")

        // Below-threshold progress: the row is acked and deleted; the position
        // is stored but the item is never completed here.
        let remaining = await engine.rows(scope: D.scope)
        XCTAssertTrue(remaining.isEmpty, "the flushed row is acked and removed")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, 300_000)
        XCTAssertEqual(item.viewCount, 0, "a below-threshold report never completes the item")
    }

    // MARK: - Offline completion scrobbles exactly once

    /// Playback starts offline; the start report fails and parks the scope
    /// `.offline`. A seek to past the threshold coalesces in stamped `offline`
    /// and promoted `mayComplete`. On reconnect the flush carries `offline=1`
    /// + the original epoch; the server (session never established) ignores the
    /// first past-threshold report, the refetch confirms no count bump, and the
    /// tracker scrobbles **exactly once** — then never again.
    func testOfflineCompletedSessionScrobblesExactlyOnceAfterFlush() async throws {
        let (_, transport, engine) = await setup()
        // The network is already down when playback begins.
        await transport.queueFault(.transport)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // send fails → connectivity offline, row parked

        var status = await engine.status(scope: D.scope)
        XCTAssertEqual(status.connectivity, .offline)
        var rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .pending)

        // While offline, a seek past the threshold coalesces in: stamped
        // offline, promotion to mayComplete, ORIGINAL event epoch.
        await engine.handle(.seeked(timeMs: D.pastThreshold), sessionID: D.sessionID, now: 1002)
        rows = await engine.rows(scope: D.scope)
        XCTAssertEqual(rows.count, 1, "offline reports coalesce into the one pending row")
        let offlineRow = rows[0]
        XCTAssertTrue(offlineRow.offline, "enqueued while offline → offline flag")
        XCTAssertEqual(offlineRow.eventEpoch, 1002, "original event epoch preserved")
        XCTAssertTrue(offlineRow.mayComplete, "crossing the threshold promotes the row")
        guard case .timeline(let queued) = offlineRow.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(queued.timeMs, D.pastThreshold)
        XCTAssertEqual(queued.updated, 1002, "updated is the event epoch, not the send time")

        // Connectivity returns: the flush carries offline=1 + the original
        // epoch. The server never established this session, so it ignores the
        // first past-threshold report; the refetch confirms no count bump and
        // the tracker enqueues exactly one automatic scrobble.
        await engine.step(now: 1003)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "start attempt + reconnect flush")
        let sent = try XCTUnwrap(timeline.last?.report)
        XCTAssertEqual(sent.offline, true, "flushed offline report carries offline=1")
        XCTAssertEqual(sent.updated, 1002, "updated is the original event epoch, not the send time")
        XCTAssertEqual(sent.timeMs, D.pastThreshold)
        XCTAssertEqual(sent.state, "playing")

        // Drain the scrobble + its settle window.
        await engine.step(now: 1005)

        // Exactly one completion effect: watched once, recorded once, outbox
        // drained.
        let setWatched = await transport.setWatchedCalls()
        XCTAssertEqual(setWatched.count, 1, "exactly one completion effect")
        let item = await transport.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let history = await engine.history(scope: D.scope)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)
        let remaining = await engine.rows(scope: D.scope)
        XCTAssertTrue(remaining.isEmpty, "the outbox drains after the scrobble confirms")

        // Steady state: never a second completion, scrobble, or report.
        await engine.step(now: 1012)
        await engine.step(now: 1016)
        let setWatchedFinal = await transport.setWatchedCalls()
        XCTAssertEqual(setWatchedFinal.count, 1, "no duplicate scrobble")
        let timelineFinal = await transport.timelineCalls()
        XCTAssertEqual(timelineFinal.count, 2, "completion handled → no further reports")
        let historyFinal = await engine.history(scope: D.scope)
        XCTAssertEqual(historyFinal.filter { $0.event == .completed }.count, 1)
    }
}
