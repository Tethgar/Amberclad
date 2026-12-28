import XCTest
@testable import SyncKit
@testable import PlaybackKit

/// Phase 4 Step 4: pure recovery planning onto existing tracker entry points.
final class SyncRecoveryTests: XCTestCase {
    private typealias D = EngineTestDefaults
    private let scope = EngineTestDefaults.scope
    private let key = EngineTestDefaults.key
    private let sessionID = EngineTestDefaults.sessionID

    private func makeSession(state: SyncSessionState, playheadMs: Int = 250_000) -> SyncSessionRecord {
        let tracker = PlaybackSyncTracker(scope: scope, sessionID: sessionID, ratingKey: key,
                                          durationMs: D.duration, startTimeMs: playheadMs,
                                          viewCountAtStart: 0, policy: D.policy, now: 1000)
        return SyncSessionRecord(sessionID: sessionID, scope: scope, ratingKey: key, state: state,
                                 snapshot: tracker.snapshot(), updatedAt: 1000)
    }

    private func row(_ id: String, kind: OutboxRow.Kind, status: OutboxRow.Status,
                     mayComplete: Bool = false, commandID: Int = 1,
                     sessionID: UUID? = EngineTestDefaults.sessionID) -> OutboxRow {
        OutboxRow(rowID: id, seq: 1, sessionID: sessionID, scope: scope, ratingKey: key,
                  kind: kind, status: status, payload: .explicit, mayComplete: mayComplete,
                  explicit: kind == .scrobble || kind == .unscrobble, eventEpoch: 1000,
                  commandID: commandID, base: ServerWatchBase(viewCount: 0), createdAt: 1000,
                  updatedAt: 1000)
    }

    func testRecoveryMapsSendingScrobbleToConfirmFirst() {
        let session = makeSession(state: .active)
        let sending = row("s1", kind: .scrobble, status: .sending, commandID: 7)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: [sending]),
                       [.confirmScrobbleFirst(rowID: "s1", commandID: 7)],
                       "a sending scrobble resolves to the tracker's confirm-first entry point")

        // A sent_unconfirmed scrobble (2xx, awaiting settle) is also confirm-first.
        let unconfirmed = row("s2", kind: .scrobble, status: .sentUnconfirmed, commandID: 8)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: [unconfirmed]),
                       [.confirmScrobbleFirst(rowID: "s2", commandID: 8)])

        // Rows belonging to another session are ignored.
        let other = row("s3", kind: .scrobble, status: .sending, commandID: 9, sessionID: UUID())
        let actions = RecoveryPlan.for(session: session, rows: [sending, other])
        XCTAssertEqual(actions, [.confirmScrobbleFirst(rowID: "s1", commandID: 7)])
    }

    func testRecoveryMapsSendingMayCompleteToRefetchOnly() {
        let session = makeSession(state: .active)
        let sending = row("m1", kind: .timeline, status: .sending, mayComplete: true, commandID: 5)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: [sending]),
                       [.refetchForMayComplete(rowID: "m1", commandID: 5)],
                       "an ambiguous may_complete timeline resolves to the refetch-only path")

        let unconfirmed = row("m2", kind: .timeline, status: .sentUnconfirmed, mayComplete: true,
                              commandID: 6)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: [unconfirmed]),
                       [.refetchForMayComplete(rowID: "m2", commandID: 6)])
        let actions = RecoveryPlan.for(session: session, rows: [sending, unconfirmed])
        XCTAssertFalse(actions.contains { if case .confirmScrobbleFirst = $0 { return true }; return false },
                       "a may_complete recovery never routes through the scrobble entry point")
    }

    func testRecoveryFinalizesActiveSessionWithStopped() {
        let session = makeSession(state: .active, playheadMs: 250_000)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: []),
                       [.finalizeSession(ratingKey: key, playheadMs: 250_000)],
                       "active session with no rows is finalized as stopped at the persisted playhead")

        // With a live row the session is not finalized; the row is reconciled instead.
        let pending = row("r1", kind: .timeline, status: .pending)
        XCTAssertEqual(RecoveryPlan.for(session: session, rows: [pending]),
                       [.reconcile(rowID: "r1")])

        // Ended sessions are never finalized again.
        let ended = makeSession(state: .ended, playheadMs: 250_000)
        XCTAssertTrue(RecoveryPlan.for(session: ended, rows: []).isEmpty)
    }

    func testRecoveryIgnoresFrozenScopeRows() {
        let frozen = makeSession(state: .frozen)
        let rows = [
            row("s1", kind: .scrobble, status: .sending, commandID: 3),
            row("m1", kind: .timeline, status: .sending, mayComplete: true, commandID: 4),
            row("p1", kind: .timeline, status: .pending, commandID: 5),
        ]
        let actions = RecoveryPlan.for(session: frozen, rows: rows)
        XCTAssertTrue(actions.isEmpty, "frozen scope rows are never acted on by recovery: \(actions)")
    }

    func testRecoveryOfOrphanRowsOnlyReconciles() {
        let rows = [
            row("o1", kind: .scrobble, status: .sending, commandID: 1),
            row("o2", kind: .timeline, status: .sentUnconfirmed, mayComplete: true, commandID: 2),
            row("o3", kind: .timeline, status: .pending, commandID: 3),
        ]
        let actions = RecoveryPlan.for(session: nil, rows: rows)
        XCTAssertEqual(actions, [
            .reconcileOrphan(rowID: "o1"),
            .reconcileOrphan(rowID: "o2"),
            .reconcileOrphan(rowID: "o3"),
        ])
        XCTAssertFalse(actions.contains { action in
            switch action {
            case .confirmScrobbleFirst, .refetchForMayComplete, .finalizeSession, .reconcile:
                return true
            case .reconcileOrphan:
                return false
            }
        }, "orphan rows are reconcile-only: never sent, never finalized")
    }
}
