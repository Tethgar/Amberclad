import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Wave B Steps 8–10: scope-switch bounded flush semantics and the
/// confirmed sign-out scoped wipe (never crosses scopes).
final class SyncEngineScopeWipeTests: XCTestCase {
    private typealias D = EngineTestDefaults

    private func makeEngine(scopeA: SyncScope, scopeB: SyncScope,
                            transportA: ScriptedTransport,
                            transportB: ScriptedTransport) -> SyncEngine {
        SyncEngine(store: store, transportProvider: { scope in
            scope == scopeA ? transportA : transportB
        }, random: { 0.5 })
    }

    private let store = SyncInMemoryStore()

    // MARK: - Scope switch

    func testScopeSwitchBlocksOldScopeRowsFromSending() async throws {
        let scopeA = D.scope
        let scopeB = D.otherScope
        let transportA = ScriptedTransport()
        let transportB = ScriptedTransport()
        let engine = makeEngine(scopeA: scopeA, scopeB: scopeB,
                                transportA: transportA, transportB: transportB)
        await engine.activateScope(scopeA, now: 1000)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)],
                                     scope: scopeA, now: 1000)

        // The old scope's bounded flush fails; its row stays durable for A.
        await transportA.queueFault(.transport)
        let outcome = await engine.deactivateScope(flushTimeout: 0.5, now: 1001)
        XCTAssertEqual(outcome, .timedOut(remaining: 1))
        await transportA.queueFault(nil)
        let callsAfterDeactivate = await transportA.allCalls()
        XCTAssertEqual(callsAfterDeactivate.count, 1, "one failed bounded-flush attempt")

        // The new scope activates and pumps repeatedly; the sender must never
        // pick up the old scope's rows (and never uses A's transport).
        await engine.activateScope(scopeB, now: 1010)
        await engine.step(now: 1010)
        await engine.step(now: 1025)
        await engine.step(now: 1060)
        let callsA = await transportA.allCalls()
        XCTAssertEqual(callsA.count, 1, "old-scope rows are never sent after the switch")
        let callsB = await transportB.allCalls()
        XCTAssertTrue(callsB.isEmpty, "scope B has no work and never drains scope A")
        let rowsA = await engine.rows(scope: scopeA)
        XCTAssertEqual(rowsA.count, 1, "the unflushed row stays tagged to scope A")
        XCTAssertEqual(rowsA.first?.scope, scopeA)
        XCTAssertEqual(rowsA.first?.status, .pending)
        let rowsB = await engine.rows(scope: scopeB)
        XCTAssertTrue(rowsB.isEmpty)
        let statusA = await engine.status(scope: scopeA)
        XCTAssertEqual(statusA.pending, 1)
        XCTAssertEqual(statusA.scope, scopeA)
    }

    func testScopeSwitchBoundedFlushSendsStoppedForOldScope() async throws {
        let scopeA = D.scope
        let scopeB = D.otherScope
        let transportA = ScriptedTransport()
        let transportB = ScriptedTransport()
        let engine = makeEngine(scopeA: scopeA, scopeB: scopeB,
                                transportA: transportA, transportB: transportB)
        await engine.activateScope(scopeA, now: 1000)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // started report sent + acked
        await engine.handle(.progress(timeMs: D.midItem), sessionID: D.sessionID, now: 1001)

        // Switching away freezes the session, persists the final stopped row
        // and sends it through A's transport within the bounded flush.
        let outcome = await engine.deactivateScope(flushTimeout: 1.0, now: 1002)
        XCTAssertEqual(outcome, .flushed)
        let timeline = await transportA.timelineCalls()
        XCTAssertEqual(timeline.count, 2, "started + final stopped from the bounded flush")
        XCTAssertEqual(timeline.last?.report?.state, "stopped")
        XCTAssertEqual(timeline.last?.report?.timeMs, D.midItem)
        let item = await transportA.item(D.key)
        XCTAssertEqual(item.viewOffsetMs, D.midItem)
        let rows = await engine.rows(scope: scopeA)
        XCTAssertTrue(rows.isEmpty, "the stopped row was flushed and confirmed")
        let sessionRaw = try await store.loadSessions(scope: scopeA).first
        let session = try XCTUnwrap(sessionRaw)
        XCTAssertEqual(session.state, .frozen)
        XCTAssertEqual(session.snapshot.mode, .stopped)
        XCTAssertEqual(session.snapshot.currentTimeMs, D.midItem)
        let stoppedHistory = await engine.history(scope: scopeA).filter { $0.event == .stopped }
        XCTAssertEqual(stoppedHistory.count, 1)
        XCTAssertEqual(stoppedHistory.first?.positionMs, D.midItem)

        // The new scope activates and steps; old transport is untouched.
        await engine.activateScope(scopeB, now: 1010)
        await engine.step(now: 1010)
        await engine.step(now: 1025)
        let callsA = await transportA.allCalls()
        XCTAssertEqual(callsA.count, 2, "no further sends on the old transport")
        let callsB = await transportB.allCalls()
        XCTAssertTrue(callsB.isEmpty)
    }

    func testSwitchingBackFlushesOldScopeRows() async throws {
        let scopeA = D.scope
        let scopeB = D.otherScope
        let transportA = ScriptedTransport()
        let transportB = ScriptedTransport()
        let engine = makeEngine(scopeA: scopeA, scopeB: scopeB,
                                transportA: transportA, transportB: transportB)
        await engine.activateScope(scopeA, now: 1000)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)],
                                     scope: scopeA, now: 1000)

        // Bounded flush fails: the row is left durable under scope A.
        await transportA.queueFault(.transport)
        let outcome = await engine.deactivateScope(flushTimeout: 0.5, now: 1001)
        XCTAssertEqual(outcome, .timedOut(remaining: 1))
        await transportA.queueFault(nil)

        // Another scope activates in the meantime; A's rows stay blocked.
        await engine.activateScope(scopeB, now: 1010)
        await engine.step(now: 1010)
        await engine.step(now: 1025)
        let callsAWhileAway = await transportA.allCalls()
        XCTAssertEqual(callsAWhileAway.count, 1, "scope B never flushes A's rows")
        let rowsWhileAway = await engine.rows(scope: scopeA)
        XCTAssertEqual(rowsWhileAway.count, 1)

        // Switching back to A unblocks its rows and flushes them via A's transport.
        await engine.activateScope(scopeA, now: 1200)
        await engine.step(now: 1200) // reconcile + send → sent_unconfirmed
        let inflightRows = await engine.rows(scope: scopeA)
        XCTAssertEqual(inflightRows.count, 1)
        XCTAssertEqual(inflightRows.first?.status, .sentUnconfirmed)
        await engine.step(now: 1202) // settle confirms and deletes
        let remaining = await engine.rows(scope: scopeA)
        XCTAssertTrue(remaining.isEmpty, "switching back flushed the durable old-scope row")
        let setCalls = await transportA.setWatchedCalls()
        XCTAssertEqual(setCalls.count, 2, "one failed flush attempt + one successful send")
        let item = await transportA.item(D.key)
        XCTAssertEqual(item.viewCount, 1)
        let markedHistory = await engine.history(scope: scopeA).filter { $0.event == .markedWatched }
        XCTAssertEqual(markedHistory.count, 1, "confirmation recorded the explicit change once")
        let callsB = await transportB.allCalls()
        XCTAssertTrue(callsB.isEmpty)
    }

    // MARK: - Sign-out wipe

    func testSignOutWipeLeavesOtherScopesUntouched() async throws {
        let scopeA = D.scope
        let scopeB = D.otherScope
        let transportA = ScriptedTransport()
        let transportB = ScriptedTransport()
        let engine = makeEngine(scopeA: scopeA, scopeB: scopeB,
                                transportA: transportA, transportB: transportB)
        await engine.activateScope(scopeA, now: 1000)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.enqueueExplicit([.markWatched(D.key, snapshot: D.historyItem)],
                                     scope: scopeA, now: 1001)
        let rowsBeforeWipe = await engine.rows(scope: scopeA)
        XCTAssertEqual(rowsBeforeWipe.count, 2, "started timeline + explicit scrobble")

        // Durable data belonging to another scope (e.g. another server/user).
        let otherSessionID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let otherTracker = PlaybackSyncTracker(scope: scopeB, sessionID: otherSessionID,
                                               ratingKey: D.key, durationMs: D.duration,
                                               startTimeMs: 1_000, viewCountAtStart: 0,
                                               policy: D.policy, now: 900)
        let otherSession = SyncSessionRecord(sessionID: otherSessionID, scope: scopeB,
                                             ratingKey: D.key, state: .active,
                                             snapshot: otherTracker.snapshot(), updatedAt: 900)
        let otherRow = OutboxRow(rowID: "b-row-1", scope: scopeB, ratingKey: D.key,
                                 kind: .scrobble, status: .failed, payload: .explicit,
                                 explicit: true, eventEpoch: 900, commandID: 1,
                                 lastError: "HTTP 400", createdAt: 900, updatedAt: 900)
        let otherMirror = WatchStateRow(scope: scopeB, ratingKey: D.key, positionMs: 0,
                                        durationMs: D.duration, watched: true, playCount: 1,
                                        lastViewedAt: 900, serverWatched: true,
                                        serverPlayCount: 1, serverLastViewedAt: 900,
                                        localUpdatedAt: 900, source: .explicit, pending: false,
                                        title: "The Crossing")
        let otherHistory = HistoryEntry(scope: scopeB, item: D.historyItem,
                                        event: .markedWatched, occurredAt: 900)
        try await store.commit(SyncCommit(upsertSessions: [otherSession],
                                          upsertRows: [otherRow],
                                          upsertMirror: [otherMirror],
                                          history: [otherHistory]))

        // The wipe is scoped: A's sessions, rows, mirror and history go.
        let wiped = await engine.wipeScope(scopeA)
        XCTAssertEqual(wiped, ScopeWipeResult(scope: scopeA, sessions: 1, rows: 2,
                                              mirrorRows: 1, history: 1))
        let sessionsA = try await store.loadSessions(scope: scopeA)
        let rowsA = try await store.rows(scope: scopeA)
        let mirrorA = try await store.mirrorRows(scope: scopeA)
        let historyA = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        XCTAssertTrue(sessionsA.isEmpty)
        XCTAssertTrue(rowsA.isEmpty)
        XCTAssertTrue(mirrorA.isEmpty)
        XCTAssertTrue(historyA.isEmpty)
        let statusA = await engine.status(scope: scopeA)
        XCTAssertEqual(statusA.pending, 0)
        XCTAssertTrue(statusA.rows.isEmpty)
        XCTAssertEqual(statusA.connectivity, .unknown)

        // Scope B is byte-for-byte untouched.
        let sessionsB = try await store.loadSessions(scope: scopeB)
        XCTAssertEqual(sessionsB.map(\.sessionID), [otherSessionID])
        let rowsB = try await store.rows(scope: scopeB)
        XCTAssertEqual(rowsB.map(\.rowID), ["b-row-1"])
        let mirrorB = try await store.mirrorRows(scope: scopeB)
        XCTAssertEqual(mirrorB.map(\.ratingKey), [D.key])
        let historyB = try await store.history(scope: scopeB, includeDeleted: true, limit: nil)
        XCTAssertEqual(historyB.map(\.event), [.markedWatched])
        let statusB = await engine.status(scope: scopeB)
        XCTAssertEqual(statusB.failed, 1)
        XCTAssertEqual(statusB.rows.map(\.rowID), ["b-row-1"])

        // Nothing was sent by the wipe, and the wiped scope cannot send later.
        let callsA = await transportA.allCalls()
        XCTAssertTrue(callsA.isEmpty, "wipe deletes rows; it never sends them")
        await engine.step(now: 1100)
        let callsAAfter = await transportA.allCalls()
        XCTAssertTrue(callsAAfter.isEmpty)

        // A second wipe of an empty scope returns zeroed counts and leaves B alone.
        let second = await engine.wipeScope(scopeA)
        XCTAssertEqual(second, ScopeWipeResult(scope: scopeA))
        let rowsBAfter = try await store.rows(scope: scopeB)
        XCTAssertEqual(rowsBAfter.map(\.rowID), ["b-row-1"])

        // Scope B still activates and remains usable after A's wipe.
        await engine.activateScope(scopeB, now: 1200)
        await engine.step(now: 1200)
        let statusBAfter = await engine.status(scope: scopeB)
        XCTAssertEqual(statusBAfter.scope, scopeB)
        XCTAssertEqual(statusBAfter.failed, 1)
        let sessionsBAfter = try await store.loadSessions(scope: scopeB)
        XCTAssertEqual(sessionsBAfter.map(\.sessionID), [otherSessionID])
    }
}
