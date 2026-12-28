import Foundation

/// Server-confirmed watch state for one item, projected from a metadata read
/// (`PlexMetadata`). The sync engine reconciles against this value and stores
/// it in the mirror's `server_*` columns (PLAN.md Appendix B/C).
public struct PlexWatchState: Sendable, Equatable, Codable {
    /// Resulting play count (`viewCount`); nil when the server omitted it.
    public var viewCount: Int?
    /// Resume offset in milliseconds. Plex uses negative values (typically
    /// `-1`) to mean "cleared"; those project to nil, as does a zero offset.
    public var viewOffsetMs: Int?
    public var lastViewedAt: Int?
    public var durationMs: Int?
    public var viewedLeafCount: Int?
    public var leafCount: Int?
    public var mediaType: String?

    public init(viewCount: Int? = nil, viewOffsetMs: Int? = nil, lastViewedAt: Int? = nil,
                durationMs: Int? = nil, viewedLeafCount: Int? = nil, leafCount: Int? = nil,
                mediaType: String? = nil) {
        self.viewCount = viewCount
        self.viewOffsetMs = (viewOffsetMs ?? 0) > 0 ? viewOffsetMs : nil
        self.lastViewedAt = lastViewedAt
        self.durationMs = durationMs
        self.viewedLeafCount = viewedLeafCount
        self.leafCount = leafCount
        self.mediaType = mediaType
    }

    /// Projects watch-state fields from a metadata read.
    public init(_ metadata: PlexMetadata) {
        self.init(
            viewCount: metadata.viewCount,
            viewOffsetMs: metadata.viewOffset,
            lastViewedAt: metadata.lastViewedAt,
            durationMs: metadata.duration,
            viewedLeafCount: metadata.viewedLeafCount,
            leafCount: metadata.leafCount,
            mediaType: metadata.type
        )
    }

    /// Whether the server reports the item as watched (any play count).
    public var isWatched: Bool { (viewCount ?? 0) > 0 }
}
