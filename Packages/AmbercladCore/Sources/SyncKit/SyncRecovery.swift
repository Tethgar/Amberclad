import Foundation

/// Recovery step for one persisted session / its outbox rows at launch.
/// Every case maps onto an *existing* tracker entry point or a reconcile-only
/// path — recovery never reimplements completion.
public enum RecoveryAction: Sendable, Equatable {
    /// Ambiguous scrobble (`sending` / `sent_unconfirmed`): route through
    /// `PlaybackSyncTracker.scrobbleDeliveryFailed(now:)` — confirm-first
    /// refetch, never a blind resend (M4).
    case confirmScrobbleFirst(rowID: String, commandID: Int)
    /// Ambiguous `may_complete` timeline: acknowledge with a count-less
    /// `.progress` so the tracker enters its refetch-only path.
    case refetchForMayComplete(rowID: String, commandID: Int)
    /// Passive / non-completion row: reconcile against the server before any resend.
    case reconcile(rowID: String)
    /// Row without a session record: reconcile only, never send.
    case reconcileOrphan(rowID: String)
    /// Active session with no rows left: finalize with `.stopped(playheadMs)`.
    case finalizeSession(ratingKey: String, playheadMs: Int)
}

/// Pure mapping from persisted sync state to recovery actions (PLAN.md
/// Decision 2 / Appendix C.3).
public enum RecoveryPlan {
    /// - Parameters:
    ///   - session: the persisted session record, or nil for orphan rows.
    ///   - rows: persisted outbox rows (the plan filters to `session`'s rows).
    public static func `for`(session: SyncSessionRecord?, rows: [OutboxRow]) -> [RecoveryAction] {
        guard let session else {
            // Orphan rows: no tracker to route into — reconcile only, never send.
            return rows.map { .reconcileOrphan(rowID: $0.rowID) }
        }
        // Frozen scope rows are never acted on by recovery.
        if session.state == .frozen { return [] }

        let sessionRows = rows.filter { $0.sessionID == session.sessionID }
        var actions: [RecoveryAction] = []
        var liveRows = 0
        for row in sessionRows {
            switch row.status {
            case .failed, .conflict:
                // Visible for Retry/Discard; recovery leaves them alone.
                continue
            case .sending, .sentUnconfirmed:
                liveRows += 1
                switch row.kind {
                case .scrobble:
                    actions.append(.confirmScrobbleFirst(rowID: row.rowID, commandID: row.commandID))
                case .timeline where row.mayComplete:
                    actions.append(.refetchForMayComplete(rowID: row.rowID, commandID: row.commandID))
                case .timeline, .unscrobble, .refetch:
                    actions.append(.reconcile(rowID: row.rowID))
                }
            case .pending:
                liveRows += 1
                actions.append(.reconcile(rowID: row.rowID))
            }
        }
        // An active session with no remaining live rows was interrupted
        // mid-playback (its tracker snapshot still has the playhead): finalize
        // it as stopped at the persisted playhead.
        if session.state == .active && liveRows == 0 {
            actions.append(.finalizeSession(ratingKey: session.ratingKey,
                                            playheadMs: session.snapshot.currentTimeMs))
        }
        return actions
    }
}
