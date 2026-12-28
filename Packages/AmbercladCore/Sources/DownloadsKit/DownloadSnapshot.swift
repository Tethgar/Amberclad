import Foundation
import PlexKit

/// Watch-completion policy captured at download time so offline playback
/// rebuilds the same policy without network (PLAN §4.2). Mirrors SyncKit's
/// `WatchPolicy`; DownloadsKit stays Foundation+PlexKit-only, so this is a
/// plain value the app converts to/from.
public struct DownloadWatchPolicy: Sendable, Equatable, Hashable, Codable {
    /// `LibraryVideoPlayedThreshold` as a percentage (clamped 1...100).
    public var thresholdPercent: Int
    /// `LibraryVideoPlayedAtBehaviour`.
    public var playedAtBehaviour: Int

    public init(thresholdPercent: Int = 90, playedAtBehaviour: Int = 3) {
        self.thresholdPercent = min(100, max(1, thresholdPercent))
        self.playedAtBehaviour = playedAtBehaviour
    }
}

/// The immutable per-download item capture stored as the schema-v2 `snapshot`
/// BLOB (JSON). Written once at enqueue and never mutated afterwards;
/// volatile completion facts (hash, size, dates) live in `DownloadRecord`
/// columns and are mirrored here only for display.
///
/// Carries everything offline playback and the offline Library/Detail views
/// need without network: the full item (title, summary, year, artwork keys,
/// duration, `Media[]` versions/parts/streams, markers, chapters, indices,
/// parent/grandparent keys and titles), the selected media/part coordinates,
/// the resolved part key (diagnostics), streams (subtitle info), the watch
/// policy, server identity, and artwork keys + on-disk relative paths.
public struct DownloadSnapshot: Sendable, Equatable, Hashable, Codable {
    public var item: PlexMetadata
    public var mediaIndex: Int
    public var partIndex: Int
    public var partCount: Int
    /// Last resolved part key — diagnostics only; the engine re-resolves by
    /// ratingKey before every start/resume.
    public var resolvedPartKey: String?
    public var partSize: Int64?
    public var container: String?
    /// Streams of the selected part (video/audio/subtitle: language, title,
    /// forced/default) — the "subtitle info" of PLAN §4.2.
    public var streams: [PlexStream]
    public var markers: [PlexMarker]
    public var chapters: [PlexChapter]
    /// Capture time (epoch seconds); `DownloadRecord.completedAt` is the
    /// authoritative downloaded date.
    public var downloadedAt: Int
    public var profileLabel: String
    public var serverID: String
    public var serverName: String?
    public var librarySectionID: Int?
    public var watchThresholdPercent: Int
    public var watchPlayedAtBehaviour: Int
    public var posterKey: String?
    public var backdropKey: String?
    /// On-disk relative paths (root-relative), set once artwork is captured.
    public var posterRelativePath: String?
    public var backdropRelativePath: String?

    /// Rebuilds the watch policy captured at download time.
    public var watchPolicy: DownloadWatchPolicy {
        DownloadWatchPolicy(thresholdPercent: watchThresholdPercent,
                            playedAtBehaviour: watchPlayedAtBehaviour)
    }

    /// PLAN §4.2 convenience init: derives streams/markers/chapters/container/
    /// part count and artwork keys from the captured item. Tolerant of
    /// missing media/parts (falls back to the first of each).
    public init(item: PlexMetadata, mediaIndex: Int = 0, partIndex: Int = 0,
                partKey: String? = nil, size: Int64? = nil,
                profile: String = "Original",
                serverName: String? = nil,
                policy: DownloadWatchPolicy = DownloadWatchPolicy(),
                capturedAt: Int = 0,
                serverID: String = "",
                librarySectionID: Int? = nil,
                posterRelativePath: String? = nil,
                backdropRelativePath: String? = nil) {
        let media = item.media?[safeIndex: mediaIndex] ?? item.firstMedia
        let part = media?.parts?[safeIndex: partIndex] ?? media?.firstPart
        self.item = item
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.partCount = max(1, media?.parts?.count ?? 1)
        self.resolvedPartKey = partKey ?? part?.key
        self.partSize = size ?? part?.size
        self.container = part?.container ?? media?.container
        self.streams = part?.streams ?? media?.streams ?? []
        self.markers = item.marker ?? []
        self.chapters = item.chapter ?? []
        self.downloadedAt = capturedAt
        self.profileLabel = profile
        self.serverID = serverID
        self.serverName = serverName
        self.librarySectionID = librarySectionID ?? item.librarySectionID
        self.watchThresholdPercent = policy.thresholdPercent
        self.watchPlayedAtBehaviour = policy.playedAtBehaviour
        self.posterKey = item.thumb
        self.backdropKey = item.art
        self.posterRelativePath = posterRelativePath
        self.backdropRelativePath = backdropRelativePath
    }
}

// Tolerant array indexing (out-of-range reads as nil, never a crash).
private extension Array {
    subscript(safeIndex index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
