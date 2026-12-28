import Foundation

/// Events recorded in the local-only history log (`local_history`).
public enum HistoryEvent: String, Sendable, Equatable, Hashable, Codable {
    case started
    case stopped
    case completed
    case markedWatched
    case markedUnwatched
}

/// Item metadata captured when a history row is written, so the history list
/// never depends on live library data.
public struct HistoryItemSnapshot: Sendable, Equatable, Codable {
    public var ratingKey: String
    public var mediaType: String?
    public var title: String?
    public var seriesTitle: String?
    public var episodeCode: String?
    public var artworkKey: String?
    public var durationMs: Int?

    public init(ratingKey: String, mediaType: String? = nil, title: String? = nil,
                seriesTitle: String? = nil, episodeCode: String? = nil, artworkKey: String? = nil,
                durationMs: Int? = nil) {
        self.ratingKey = ratingKey
        self.mediaType = mediaType
        self.title = title
        self.seriesTitle = seriesTitle
        self.episodeCode = episodeCode
        self.artworkKey = artworkKey
        self.durationMs = durationMs
    }
}

/// One `local_history` row. History is local-only: rows are written in the
/// same commit as the sync change that caused them and "clear" writes a
/// `deletedAt` tombstone — it never touches Plex watch state and never
/// creates an outbox row.
public struct HistoryEntry: Sendable, Equatable, Codable, Identifiable {
    /// Store-assigned (0 before the store inserts it).
    public var id: Int64
    public var sessionID: UUID?
    public var scope: SyncScope
    public var ratingKey: String
    public var mediaType: String?
    public var title: String?
    public var seriesTitle: String?
    public var episodeCode: String?
    public var artworkKey: String?
    public var positionMs: Int?
    public var durationMs: Int?
    public var event: HistoryEvent
    public var occurredAt: Int
    /// Set when the entry is cleared/removed; tombstoned rows are hidden.
    public var deletedAt: Int?

    public init(id: Int64 = 0, sessionID: UUID? = nil, scope: SyncScope, ratingKey: String,
                mediaType: String? = nil, title: String? = nil, seriesTitle: String? = nil,
                episodeCode: String? = nil, artworkKey: String? = nil, positionMs: Int? = nil,
                durationMs: Int? = nil, event: HistoryEvent, occurredAt: Int,
                deletedAt: Int? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.scope = scope
        self.ratingKey = ratingKey
        self.mediaType = mediaType
        self.title = title
        self.seriesTitle = seriesTitle
        self.episodeCode = episodeCode
        self.artworkKey = artworkKey
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.event = event
        self.occurredAt = occurredAt
        self.deletedAt = deletedAt
    }

    public init(id: Int64 = 0, sessionID: UUID? = nil, scope: SyncScope,
                item: HistoryItemSnapshot, positionMs: Int? = nil, event: HistoryEvent,
                occurredAt: Int, deletedAt: Int? = nil) {
        self.init(id: id, sessionID: sessionID, scope: scope, ratingKey: item.ratingKey,
                  mediaType: item.mediaType, title: item.title, seriesTitle: item.seriesTitle,
                  episodeCode: item.episodeCode, artworkKey: item.artworkKey, positionMs: positionMs,
                  durationMs: item.durationMs, event: event, occurredAt: occurredAt,
                  deletedAt: deletedAt)
    }

    /// The item fields as a snapshot (for UI rows).
    public var item: HistoryItemSnapshot {
        HistoryItemSnapshot(ratingKey: ratingKey, mediaType: mediaType, title: title,
                            seriesTitle: seriesTitle, episodeCode: episodeCode, artworkKey: artworkKey,
                            durationMs: durationMs)
    }
}

/// Merges local history with server-confirmed watch state. The server side is
/// synthesized from the mirror's `last_viewed_at` (Plex exposes no
/// entitlement-free history endpoint this phase); server-confirmed values are
/// not an outbox or history write.
public enum HistoryMerger {
    private struct MergeKey: Hashable {
        var ratingKey: String
        var event: HistoryEvent
        var occurredAt: Int
    }

    /// Newest first (`occurredAt` descending). Local entries win ties and
    /// duplicates; a local tombstone hides the matching entry from both sides
    /// (the server cannot resurrect cleared local history).
    public static func merge(local: [HistoryEntry], server: [HistoryEntry]) -> [HistoryEntry] {
        let tombstones = Set(local.filter { $0.deletedAt != nil }.map {
            MergeKey(ratingKey: $0.ratingKey, event: $0.event, occurredAt: $0.occurredAt)
        })
        var seen = Set<MergeKey>()
        var result: [HistoryEntry] = []
        for entry in local where entry.deletedAt == nil {
            let key = MergeKey(ratingKey: entry.ratingKey, event: entry.event,
                               occurredAt: entry.occurredAt)
            if tombstones.contains(key) || !seen.insert(key).inserted { continue }
            result.append(entry)
        }
        for entry in server where entry.deletedAt == nil {
            let key = MergeKey(ratingKey: entry.ratingKey, event: entry.event,
                               occurredAt: entry.occurredAt)
            if tombstones.contains(key) || !seen.insert(key).inserted { continue }
            result.append(entry)
        }
        return result.sorted { lhs, rhs in
            if lhs.occurredAt != rhs.occurredAt { return lhs.occurredAt > rhs.occurredAt }
            if lhs.id != rhs.id { return lhs.id > rhs.id }
            return lhs.ratingKey < rhs.ratingKey
        }
    }
}
