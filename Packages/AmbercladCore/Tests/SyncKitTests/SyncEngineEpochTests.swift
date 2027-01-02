import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Regression coverage for scope-generation fencing while a transport is
/// suspended. These tests use no network; the gate deterministically holds one
/// transport call while wipe/deactivate runs on the re-entrant actor.
final class SyncEngineEpochTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func mirror(scope: SyncScope, pending: Bool) -> WatchStateRow {
        WatchStateRow(scope: scope, ratingKey: D.key, positionMs: 1_000,
                      durationMs: D.duration, watched: false, playCount: 0,
                      lastViewedAt: 900, serverWatched: false, serverPlayCount: 0,
                      serverViewOffsetMs: 1_000, serverLastViewedAt: 900,
                      localUpdatedAt: 900, source: .server, pending: pending,
                      title: "The Crossing")
    }

    func testWipeDuringSuspendedExplicitSendDoesNotResurrectRowsOrMirror() async throws {
        let store = SyncInMemoryStore()
        let transport = GatedEpochTransport()
        let engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        await engine.activateScope(D.scope, now: 1000)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)],
                                     scope: D.scope, now: 1000)
        await transport.gateNextCall("setWatched")
        let step = Task { await engine.step(now: 1001) }
        await transport.waitForArrival()
        let callsAtArrival = await transport.callCount()

        _ = await engine.wipeScope(D.scope)
        await transport.release()
        await step.value

        let rowsAfter = try await store.rows(scope: D.scope)
        let mirrorsAfter = try await store.mirrorRows(scope: D.scope)
        let historyAfter = try await store.history(scope: D.scope, includeDeleted: true, limit: nil)
        XCTAssertTrue(rowsAfter.isEmpty)
        XCTAssertTrue(mirrorsAfter.isEmpty)
        XCTAssertTrue(historyAfter.isEmpty)
        await engine.step(now: 1100)
        let callsAfter = await transport.callCount()
        XCTAssertEqual(callsAfter, callsAtArrival + 1,
                       "only the already-suspended send completes; no later old-scope work runs")
    }

    func testWipeDuringSuspendedReconcileDoesNotResurrectMirrorOnlyState() async throws {
        let store = SyncInMemoryStore()
        let transport = GatedEpochTransport()
        let engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        _ = try await store.commit(SyncCommit(upsertMirror: [mirror(scope: D.scope, pending: true)]))
        await engine.activateScope(D.scope, now: 1000)
        await transport.gateNextCall("fetch")
        let reconcile = Task { await engine.reconcile(reason: .manualRefresh, now: 1001) }
        await transport.waitForArrival()

        _ = await engine.wipeScope(D.scope)
        await transport.release()
        await reconcile.value

        let rowsAfter = try await store.rows(scope: D.scope)
        let mirrorsAfter = try await store.mirrorRows(scope: D.scope)
        let historyAfter = try await store.history(scope: D.scope, includeDeleted: true, limit: nil)
        XCTAssertTrue(rowsAfter.isEmpty)
        XCTAssertTrue(mirrorsAfter.isEmpty)
        XCTAssertTrue(historyAfter.isEmpty)
    }

    func testDeactivateDuringSuspendedReconcileDoesNotApplyLateServerState() async throws {
        let store = SyncInMemoryStore()
        let transport = GatedEpochTransport()
        let engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        let original = mirror(scope: D.scope, pending: true)
        _ = try await store.commit(SyncCommit(upsertMirror: [original]))
        await engine.activateScope(D.scope, now: 1000)
        await transport.gateNextCall("fetch")
        let reconcile = Task { await engine.reconcile(reason: .manualRefresh, now: 1001) }
        await transport.waitForArrival()

        _ = await engine.deactivateScope(flushTimeout: 0.1, now: 1002)
        await transport.release()
        await reconcile.value

        let mirrorsAfter = try await store.mirrorRows(scope: D.scope)
        XCTAssertEqual(mirrorsAfter, [original],
                       "the late fetch cannot overwrite the deactivated scope's mirror")
        await engine.step(now: 1100)
        let mirrorsAfterStep = try await store.mirrorRows(scope: D.scope)
        XCTAssertEqual(mirrorsAfterStep, [original])
    }
}

/// A one-shot gate for a selected transport method. `arriveAndWait` remains
/// suspended until the test releases it, including when release arrives first.
private actor EpochGate {
    private var arrived = false
    private var released = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForArrival() async {
        if arrived { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func arriveAndWait() async {
        arrived = true
        for waiter in arrivalWaiters { waiter.resume() }
        arrivalWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        released = true
        for waiter in releaseWaiters { waiter.resume() }
        releaseWaiters.removeAll()
    }
}

private actor GatedEpochTransport: SyncTransport {
    private let inner = ScriptedTransport()
    private let gate = EpochGate()
    private var gateNext = false
    private var method = ""

    func gateNextCall(_ method: String) {
        self.method = method
        gateNext = true
    }

    func waitForArrival() async { await gate.waitForArrival() }
    func release() async { await gate.release() }
    func callCount() async -> Int { await inner.callCount() }

    private func maybeGate(_ method: String) async {
        guard gateNext, self.method == method else { return }
        gateNext = false
        await gate.arriveAndWait()
    }

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        await maybeGate("timeline")
        return try await inner.sendTimeline(report, sessionID: sessionID)
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        await maybeGate("fetch")
        return try await inner.fetchWatchState(ratingKey: ratingKey)
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        await maybeGate("setWatched")
        try await inner.setWatched(ratingKey: ratingKey, watched: watched)
    }
}
