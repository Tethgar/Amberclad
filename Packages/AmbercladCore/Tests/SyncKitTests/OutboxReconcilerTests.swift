import XCTest
@testable import SyncKit
@testable import PlexKit

/// Phase 4 Step 4: Appendix C.3 reconciliation rules 1–6 (pure decisions).
final class OutboxReconcilerTests: XCTestCase {
    private typealias D = EngineTestDefaults
    private let scope = EngineTestDefaults.scope

    private func row(_ kind: OutboxRow.Kind, status: OutboxRow.Status = .sentUnconfirmed,
                     mayComplete: Bool = false, explicit: Bool = false,
                     base: ServerWatchBase? = ServerWatchBase(viewCount: 0, viewOffsetMs: 1_000,
                                                              lastViewedAt: 100),
                     commandID: Int = 1, createdAt: Int = 1000) -> OutboxRow {
        OutboxRow(rowID: UUID().uuidString, seq: 1,
                  sessionID: kind == .timeline ? D.sessionID : nil,
                  scope: scope, ratingKey: D.key, kind: kind, status: status,
                  payload: kind == .timeline ? .timeline(TimelineReport(
                      ratingKey: D.key, state: "playing", timeMs: 1_000_000,
                      durationMs: D.duration, updated: createdAt, offline: false)) : .explicit,
                  mayComplete: mayComplete, explicit: explicit, eventEpoch: createdAt,
                  commandID: commandID, base: base, createdAt: createdAt, updatedAt: createdAt)
    }

    private func server(viewCount: Int = 0, viewOffsetMs: Int? = 1_000,
                        lastViewedAt: Int? = 100) -> PlexWatchState {
        PlexWatchState(viewCount: viewCount, viewOffsetMs: viewOffsetMs, lastViewedAt: lastViewedAt)
    }

    func testConfirmWhenServerReflectsIntent() {
        // Explicit scrobble: base unwatched, server count bumped → confirm.
        let scrobble = row(.scrobble, explicit: true)
        let afterScrobble = server(viewCount: 1, viewOffsetMs: nil, lastViewedAt: 200)
        XCTAssertEqual(OutboxReconciler.decide(row: scrobble, server: afterScrobble,
                                               context: ReconcileContext(), now: 2000), .confirm)

        // Explicit unscrobble: base watched, server cleared → confirm.
        let unscrobble = row(.unscrobble, explicit: true,
                             base: ServerWatchBase(viewCount: 1, viewOffsetMs: nil, lastViewedAt: 100))
        let afterUnscrobble = server(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil)
        XCTAssertEqual(OutboxReconciler.decide(row: unscrobble, server: afterUnscrobble,
                                               context: ReconcileContext(), now: 2000), .confirm)

        // may_complete timeline: server's watched rule applied → confirm.
        let mayComplete = row(.timeline, status: .sending, mayComplete: true)
        let afterAutoComplete = server(viewCount: 1, viewOffsetMs: nil, lastViewedAt: 200)
        XCTAssertEqual(OutboxReconciler.decide(row: mayComplete, server: afterAutoComplete,
                                               context: ReconcileContext(), now: 2000), .confirm)
    }

    func testResendWhenServerMatchesBase() {
        // Explicit scrobble whose effect has not applied yet → resend.
        let scrobble = row(.scrobble, explicit: true)
        XCTAssertEqual(OutboxReconciler.decide(row: scrobble, server: server(),
                                               context: ReconcileContext(), now: 2000), .resend)

        // Passive timeline, no active session, server unchanged → send it.
        let passive = row(.timeline, status: .pending)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: server(),
                                               context: ReconcileContext(), now: 2000), .resend)

        // Refetch rows are always re-issued.
        let refetch = row(.refetch, status: .pending, base: nil)
        XCTAssertEqual(OutboxReconciler.decide(row: refetch, server: server(),
                                               context: ReconcileContext(), now: 2000), .resend)

        // may_complete whose server state still matches base → resend (bounded retry).
        let mayComplete = row(.timeline, status: .sentUnconfirmed, mayComplete: true)
        XCTAssertEqual(OutboxReconciler.decide(row: mayComplete, server: server(),
                                               context: ReconcileContext(), now: 2000), .resend)
    }

    func testKeepActiveSessionPassiveRowDespiteRemoteChange() {
        let passive = row(.timeline, status: .pending)
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        let context = ReconcileContext(hasActiveSession: true)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: changedServer,
                                               context: context, now: 2000), .keepActivePassive)

        // Even with a remote change observed, the local session owns the playhead.
        let hinted = ReconcileContext(hasActiveSession: true, remoteChangeObserved: true)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: changedServer,
                                               context: hinted, now: 2000), .keepActivePassive)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: server(),
                                               context: hinted, now: 2000), .keepActivePassive)
    }

    func testDropStalePassiveWhenRemoteChanged() {
        let passive = row(.timeline, status: .pending)
        // Server changed since base, no active session → drop stale passive row.
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: changedServer,
                                               context: ReconcileContext(), now: 2000), .dropStalePassive)

        // Server looks unchanged, but a remote notification arrived after the row was created.
        let hinted = ReconcileContext(hasActiveSession: false, remoteChangeObserved: true)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: server(),
                                               context: hinted, now: 2000), .dropStalePassive)

        // Server changed only in view count → also stale.
        let countChanged = server(viewCount: 1, viewOffsetMs: 1_000, lastViewedAt: 100)
        XCTAssertEqual(OutboxReconciler.decide(row: passive, server: countChanged,
                                               context: ReconcileContext(), now: 2000), .dropStalePassive)
    }

    func testExplicitCreatedAfterRemoteChangeWins() {
        // The server changed in a way that does not reflect the local intent…
        let scrobble = row(.scrobble, explicit: true, createdAt: 2_000)
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        // …but the local intent was created after the observed remote change → it wins.
        let context = ReconcileContext(hasActiveSession: false, remoteChangeObserved: true,
                                       localIntentCreatedAfterRemoteChange: true)
        XCTAssertEqual(OutboxReconciler.decide(row: scrobble, server: changedServer,
                                               context: context, now: 3000), .resend)
    }

    func testExplicitBeforeRemoteChangeMarksConflict() {
        // Local intent created before the remote change → keep the server state and flag conflict.
        let scrobble = row(.scrobble, explicit: true, createdAt: 1_000)
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        let context = ReconcileContext(hasActiveSession: false, remoteChangeObserved: true,
                                       localIntentCreatedAfterRemoteChange: false)
        XCTAssertEqual(OutboxReconciler.decide(row: scrobble, server: changedServer,
                                               context: context, now: 3000), .conflict)

        // Unscrobble whose server state moved to a different watched state → conflict.
        let unscrobble = row(.unscrobble, explicit: true,
                             base: ServerWatchBase(viewCount: 1, viewOffsetMs: nil, lastViewedAt: 100))
        let rewatching = server(viewCount: 2, viewOffsetMs: nil, lastViewedAt: 600)
        XCTAssertEqual(OutboxReconciler.decide(row: unscrobble, server: rewatching,
                                               context: ReconcileContext(), now: 3000), .conflict)

        // A non-explicit row changed in another way is a conflict too (never blindly resent).
        let autoScrobble = row(.scrobble, explicit: false, base: ServerWatchBase(viewCount: 0, viewOffsetMs: 1_000, lastViewedAt: 100))
        let changedOffset = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        XCTAssertEqual(OutboxReconciler.decide(row: autoScrobble, server: changedOffset,
                                               context: ReconcileContext(), now: 3000), .conflict)
    }

    func testNoPendingWorkAcceptsServerState() {
        XCTAssertEqual(OutboxReconciler.decide(row: nil, server: server(),
                                               context: ReconcileContext(), now: 2000), .acceptServer)
        XCTAssertEqual(OutboxReconciler.decide(row: nil, server: server(),
                                               context: ReconcileContext(hasActiveSession: true), now: 2000),
                       .acceptServer)
        XCTAssertEqual(OutboxReconciler.decide(row: nil, server: nil,
                                               context: ReconcileContext(), now: 2000), .acceptServer)
        // Failed/conflict rows stay untouched for Retry/Discard.
        XCTAssertEqual(OutboxReconciler.decide(row: row(.scrobble, status: .failed, explicit: true),
                                               server: server(), context: ReconcileContext(), now: 2000), .keep)
        XCTAssertEqual(OutboxReconciler.decide(row: row(.scrobble, status: .conflict, explicit: true),
                                               server: server(), context: ReconcileContext(), now: 2000), .keep)
    }

    func testMayCompleteNeverRetriedAfterScrobbleEnqueued() {
        // Server still matches base, so without the scrobble this would be `.resend`.
        let mayComplete = row(.timeline, status: .sentUnconfirmed, mayComplete: true)
        let context = ReconcileContext(hasScrobbleEnqueued: true)
        let decision = OutboxReconciler.decide(row: mayComplete, server: server(),
                                               context: context, now: 2000)
        XCTAssertEqual(decision, .dropSuperseded)
        XCTAssertNotEqual(decision, .resend, "may_complete is never retried once a scrobble is enqueued")

        // Also superseded when the server changed (no active session).
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        XCTAssertEqual(OutboxReconciler.decide(row: mayComplete, server: changedServer,
                                               context: context, now: 2000), .dropSuperseded)

        // Without an enqueued scrobble the same row still resends (bounded retry).
        XCTAssertEqual(OutboxReconciler.decide(row: mayComplete, server: server(),
                                               context: ReconcileContext(), now: 2000), .resend)
    }

    // MARK: - Nil base / nil base fields (fix round m1)

    func testNilBaseAndNilBaseFieldsAreUnconstrained() {
        // No base captured at all: nothing can contradict it, so a passive row
        // is still sent rather than dropped as stale whatever the server says.
        let noBase = row(.timeline, status: .pending, base: nil)
        let changedServer = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 500)
        XCTAssertEqual(OutboxReconciler.decide(row: noBase, server: changedServer,
                                               context: ReconcileContext(), now: 2000), .resend)
        let otherServer = server(viewCount: 4, viewOffsetMs: 9_000, lastViewedAt: 999)
        XCTAssertEqual(OutboxReconciler.decide(row: noBase, server: otherServer,
                                               context: ReconcileContext(), now: 2000), .resend)

        // A base with nil viewCount does NOT mean "base count 0": the count is
        // unconstrained, so a server count of 7 still matches the base.
        let nilCount = row(.timeline, status: .pending,
                           base: ServerWatchBase(viewCount: nil, viewOffsetMs: 1_000,
                                                 lastViewedAt: nil))
        let highCount = server(viewCount: 7, viewOffsetMs: 1_000, lastViewedAt: 888)
        XCTAssertEqual(OutboxReconciler.decide(row: nilCount, server: highCount,
                                               context: ReconcileContext(), now: 2000), .resend,
                       "nil base viewCount is unconstrained, not coerced to 0")

        // A known base count still constrains: a changed count makes a passive row stale.
        let knownCount = row(.timeline, status: .pending,
                             base: ServerWatchBase(viewCount: 1, viewOffsetMs: 1_000,
                                                   lastViewedAt: nil))
        let bumped = server(viewCount: 2, viewOffsetMs: 1_000, lastViewedAt: 888)
        XCTAssertEqual(OutboxReconciler.decide(row: knownCount, server: bumped,
                                               context: ReconcileContext(), now: 2000), .dropStalePassive)
        let sameCount = server(viewCount: 1, viewOffsetMs: 1_000, lastViewedAt: 888)
        XCTAssertEqual(OutboxReconciler.decide(row: knownCount, server: sameCount,
                                               context: ReconcileContext(), now: 2000), .resend)

        // Known offset / lastViewedAt fields remain constrained.
        let knownFields = row(.timeline, status: .pending,
                              base: ServerWatchBase(viewCount: 0, viewOffsetMs: 1_000,
                                                    lastViewedAt: 100))
        let movedOffset = server(viewCount: 0, viewOffsetMs: 2_000, lastViewedAt: 100)
        XCTAssertEqual(OutboxReconciler.decide(row: knownFields, server: movedOffset,
                                               context: ReconcileContext(), now: 2000), .dropStalePassive)
        let movedLastViewed = server(viewCount: 0, viewOffsetMs: 1_000, lastViewedAt: 101)
        XCTAssertEqual(OutboxReconciler.decide(row: knownFields, server: movedLastViewed,
                                               context: ReconcileContext(), now: 2000), .dropStalePassive)
        let unchanged = server(viewCount: 0, viewOffsetMs: 1_000, lastViewedAt: 100)
        XCTAssertEqual(OutboxReconciler.decide(row: knownFields, server: unchanged,
                                               context: ReconcileContext(), now: 2000), .resend)

        // An explicit scrobble with a partial base: the nil count is unconstrained
        // so an unwatched server still matches base → resend (never coerced to 0
        // would have produced the same here, but a watched server must confirm).
        let explicitNilCount = row(.scrobble, status: .pending, explicit: true,
                                   base: ServerWatchBase(viewCount: nil, viewOffsetMs: nil,
                                                         lastViewedAt: nil))
        XCTAssertEqual(OutboxReconciler.decide(row: explicitNilCount,
                                               server: server(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil),
                                               context: ReconcileContext(), now: 2000), .resend)
        XCTAssertEqual(OutboxReconciler.decide(row: explicitNilCount,
                                               server: server(viewCount: 1, viewOffsetMs: nil, lastViewedAt: 500),
                                               context: ReconcileContext(), now: 2000), .confirm)
    }
}
