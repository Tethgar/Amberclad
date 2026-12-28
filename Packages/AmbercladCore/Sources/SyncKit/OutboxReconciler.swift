import Foundation
import PlexKit

/// Extra facts the reconciler needs beyond the row and the server state.
public struct ReconcileContext: Sendable, Equatable {
    /// The key has an active local playback session (the engine owns its playhead).
    public var hasActiveSession: Bool
    /// A remote change (hint or observed server change) was seen after the row
    /// was created.
    public var remoteChangeObserved: Bool
    /// The explicit local intent was created after the observed remote change;
    /// per the conflict policy it wins and is re-applied.
    public var localIntentCreatedAfterRemoteChange: Bool
    /// A live scrobble row is enqueued for the same key (explicit or automatic).
    public var hasScrobbleEnqueued: Bool

    public init(hasActiveSession: Bool = false, remoteChangeObserved: Bool = false,
                localIntentCreatedAfterRemoteChange: Bool = false,
                hasScrobbleEnqueued: Bool = false) {
        self.hasActiveSession = hasActiveSession
        self.remoteChangeObserved = remoteChangeObserved
        self.localIntentCreatedAfterRemoteChange = localIntentCreatedAfterRemoteChange
        self.hasScrobbleEnqueued = hasScrobbleEnqueued
    }
}

/// What the engine should do with one outbox row given a fresh server read.
public enum RowDecision: Sendable, Equatable {
    /// Server already reflects the intended effect: delete the row.
    case confirm
    /// Server still matches base (or the passive row is still valid): send/retry it.
    case resend
    /// Passive timeline is stale (remote change, no active session): drop it.
    case dropStalePassive
    /// A `mayComplete` timeline superseded by an enqueued scrobble: drop it.
    case dropSuperseded
    /// Passive timeline with an active local session: keep it; the local playhead owns.
    case keepActivePassive
    /// Server changed in a way that contradicts the local intent: mark conflict.
    case conflict
    /// No pending work: accept the server state for the mirror.
    case acceptServer
    /// Leave the row untouched for now (failed/conflict rows are user-actionable).
    case keep
}

/// Pure implementation of PLAN.md Appendix C.3 reconciliation rules 1–6.
public enum OutboxReconciler {
    /// Decides what to do with `row` (nil when the key has no pending work)
    /// given the current server state.
    public static func decide(row: OutboxRow?, server: PlexWatchState?,
                              context: ReconcileContext, now: TimeInterval) -> RowDecision {
        guard let row else { return .acceptServer }
        if row.status == .failed || row.status == .conflict { return .keep }
        // Reads are never mutated by reconciliation; they are simply re-issued.
        if row.kind == .refetch { return .resend }

        let serverCount = server?.viewCount ?? 0
        let serverWatched = serverCount > 0
        let baseCount = row.base?.viewCount ?? 0
        let isPassiveTimeline = row.kind == .timeline && !row.mayComplete
        let isCompletionAffecting = row.kind == .scrobble || row.kind == .unscrobble
            || (row.kind == .timeline && row.mayComplete)

        if isCompletionAffecting {
            // Rule 2: server already reflects the intended effect → confirm & delete.
            if satisfiesIntent(row: row, serverWatched: serverWatched, serverCount: serverCount,
                               baseCount: baseCount) {
                return .confirm
            }
            // A may_complete timeline must never be retried for completion once
            // a scrobble for the key is enqueued: the scrobble owns completion.
            if row.kind == .timeline && row.mayComplete && context.hasScrobbleEnqueued {
                return .dropSuperseded
            }
        }

        // "Server still matches base": every field the captured base actually
        // knows about is unchanged. A nil base field is unconstrained — a
        // missing base viewCount is NOT the same as "base count 0" (e.g. a
        // freshly started item knows no lastViewedAt yet, and the server
        // stamps one on our own timeline reports).
        let matchesBase: Bool
        if let base = row.base, let server {
            let countMatches = base.viewCount.map { (server.viewCount ?? 0) == $0 } ?? true
            let offsetMatches = base.viewOffsetMs.map { (server.viewOffsetMs ?? 0) == $0 } ?? true
            let viewedMatches = base.lastViewedAt.map { (server.lastViewedAt ?? 0) == $0 } ?? true
            matchesBase = countMatches && offsetMatches && viewedMatches
        } else {
            matchesBase = true
        }

        if isPassiveTimeline {
            // Rule 4: an active local session owns the playhead — keep sending its latest timeline.
            if context.hasActiveSession { return .keepActivePassive }
            // Rule 3: stale passive row (server changed or a remote change was
            // observed after the row was created) → drop and accept server state.
            if !matchesBase || context.remoteChangeObserved { return .dropStalePassive }
            return .resend
        }

        // Rule 2 (pending): server has not changed since base → send (or resend after settle).
        if matchesBase { return .resend }

        // Rule 2 (conflict policy): server changed to a different state.
        // An explicit local intent created after the observed remote change
        // wins; otherwise keep server state and flag the row as conflict.
        if row.explicit && context.localIntentCreatedAfterRemoteChange { return .resend }
        return .conflict
    }

    private static func satisfiesIntent(row: OutboxRow, serverWatched: Bool, serverCount: Int,
                                        baseCount: Int) -> Bool {
        switch row.kind {
        case .scrobble:
            return serverWatched && serverCount > baseCount
        case .unscrobble:
            return !serverWatched
        case .timeline:
            // may_complete: the server's own watched rule applied (count bumped past base).
            return row.mayComplete && serverCount > baseCount
        case .refetch:
            return false
        }
    }
}
