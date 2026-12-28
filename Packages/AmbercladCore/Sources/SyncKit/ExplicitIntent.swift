import Foundation
import PlexKit

/// A user-initiated watch-state intent (mark watched / mark unwatched) for
/// one item. Explicit intents bypass the playback tracker and are confirmed by
/// a settle refetch of the server state.
public enum WatchIntent: Sendable, Equatable {
    case watched(ratingKey: String, snapshot: HistoryItemSnapshot?)
    case unwatched(ratingKey: String, snapshot: HistoryItemSnapshot?)

    public static func markWatched(_ ratingKey: String, snapshot: HistoryItemSnapshot? = nil) -> WatchIntent {
        .watched(ratingKey: ratingKey, snapshot: snapshot)
    }

    public static func markUnwatched(_ ratingKey: String, snapshot: HistoryItemSnapshot? = nil) -> WatchIntent {
        .unwatched(ratingKey: ratingKey, snapshot: snapshot)
    }

    public var ratingKey: String {
        switch self {
        case .watched(let ratingKey, _), .unwatched(let ratingKey, _):
            return ratingKey
        }
    }

    public var watched: Bool {
        switch self {
        case .watched:
            return true
        case .unwatched:
            return false
        }
    }

    public var snapshot: HistoryItemSnapshot? {
        switch self {
        case .watched(_, let snapshot), .unwatched(_, let snapshot):
            return snapshot
        }
    }
}

/// What is currently known about one key when an explicit intent arrives.
public struct ExplicitIntentContext: Sendable, Equatable {
    /// Last confirmed server play count (mirror cache); nil when unknown.
    public var serverViewCount: Int?
    /// Kind of the live explicit row for the key (pending/sending/sentUnconfirmed).
    public var pendingKind: OutboxRow.Kind?
    /// `base.viewCount` captured on that pending row.
    public var pendingBaseViewCount: Int?

    public init(serverViewCount: Int?, pendingKind: OutboxRow.Kind? = nil,
                pendingBaseViewCount: Int? = nil) {
        self.serverViewCount = serverViewCount
        self.pendingKind = pendingKind
        self.pendingBaseViewCount = pendingBaseViewCount
    }
}

public enum ExplicitIntentDecision: Sendable, Equatable {
    case enqueue
    case noOp
}

/// Pure no-op / dedupe rules for explicit mark-watched / mark-unwatched
/// intents (PLAN.md Appendix C.4).
public enum ExplicitIntentRules {
    /// - Mark Watched on a server-watched item is a no-op unless the pending
    ///   row's base says the server was unwatched (or a pending opposite intent
    ///   is being reversed).
    /// - Mark Unwatched on a server-unwatched item is a no-op.
    /// - Repeating the same pending intent is folded by the coalescer.
    public static func decide(watched: Bool, context: ExplicitIntentContext) -> ExplicitIntentDecision {
        let opposite: OutboxRow.Kind = watched ? .unscrobble : .scrobble
        if context.pendingKind == opposite {
            // A reversal of a still-pending opposite intent always enqueues.
            return .enqueue
        }
        let confirmedCount = context.pendingBaseViewCount ?? context.serverViewCount ?? 0
        if watched {
            return confirmedCount > 0 ? .noOp : .enqueue
        }
        return confirmedCount == 0 ? .noOp : .enqueue
    }

    /// Captures the server watch-state base for an explicit intent from the
    /// mirror (used for ambiguous-send reconciliation).
    public static func captureBase(from mirror: WatchStateRow?) -> ServerWatchBase {
        guard let mirror else {
            return ServerWatchBase(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil)
        }
        return ServerWatchBase(viewCount: mirror.serverPlayCount ?? mirror.playCount,
                               viewOffsetMs: mirror.serverViewOffsetMs,
                               lastViewedAt: mirror.serverLastViewedAt)
    }

    /// Optimistic local mirror values for a pending explicit intent. The merge
    /// read path treats `source == .explicit` while a row is pending as the
    /// authoritative local watched state.
    public static func optimisticMirror(watched: Bool, base: ServerWatchBase, now: Int,
                                        existing: WatchStateRow?, snapshot: HistoryItemSnapshot?,
                                        scope: SyncScope, ratingKey: String) -> WatchStateRow {
        var row = existing ?? WatchStateRow(scope: scope, ratingKey: ratingKey)
        if let snapshot {
            if row.mediaType == nil { row.mediaType = snapshot.mediaType }
            if row.title == nil { row.title = snapshot.title }
            if row.seriesTitle == nil { row.seriesTitle = snapshot.seriesTitle }
            if row.episodeCode == nil { row.episodeCode = snapshot.episodeCode }
            if row.artworkKey == nil { row.artworkKey = snapshot.artworkKey }
            if row.durationMs == 0, let duration = snapshot.durationMs { row.durationMs = duration }
        }
        if watched {
            row.watched = true
            row.playCount = max(1, (base.viewCount ?? existing?.playCount ?? 0) + 1)
            row.lastViewedAt = now
            row.positionMs = 0
        } else {
            row.watched = false
            row.playCount = 0
            row.lastViewedAt = nil
            row.positionMs = 0
        }
        row.source = .explicit
        row.pending = true
        row.localUpdatedAt = now
        return row
    }
}

/// Leaf expansion for bulk intents: children of a show/season resolve to
/// episodes only (seasons and "All episodes" directories are not watchable
/// leaves). Sorting is left to the caller so library order is preserved.
public enum WatchIntentPlanner {
    public static func leaves(from children: [PlexMetadata]) -> [PlexMetadata] {
        children.filter { $0.type == "episode" }
    }
}

extension HistoryItemSnapshot {
    /// Snapshot for history rows from a resolved library item.
    public init(_ metadata: PlexMetadata) {
        self.init(ratingKey: metadata.ratingKey,
                  mediaType: metadata.type,
                  title: metadata.title,
                  seriesTitle: metadata.grandparentTitle,
                  episodeCode: metadata.episodeCode,
                  artworkKey: metadata.thumb,
                  durationMs: metadata.duration)
    }
}
