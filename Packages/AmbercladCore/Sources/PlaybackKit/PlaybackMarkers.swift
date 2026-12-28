import Foundation
import PlexKit

/// One playback marker (intro / credits / other) in milliseconds. Sorted by
/// start offset — never by Plex's shared `id` (markers reuse id 9).
public struct PlaybackMarker: Sendable, Equatable, Hashable, Identifiable, Codable {
    public enum Kind: Sendable, Equatable, Hashable, Codable {
        case intro
        case credits
        case other(String)

        public var label: String {
            switch self {
            case .intro: return "Skip Intro"
            case .credits: return "Skip Credits"
            case .other(let text): return text
            }
        }
    }

    public var id: Int
    public var kind: Kind
    public var startMs: Int
    public var endMs: Int
    public var final: Bool
    public var text: String?

    public var startSeconds: Double { Double(startMs) / 1000 }
    public var endSeconds: Double { Double(max(endMs, startMs)) / 1000 }

    public init(id: Int = 0, kind: Kind, startMs: Int, endMs: Int, final: Bool = false, text: String? = nil) {
        self.id = id
        self.kind = kind
        self.startMs = startMs
        self.endMs = endMs
        self.final = final
        self.text = text
    }
}

/// One chapter row from `Chapter[]` (startTimeOffset-based, like markers).
public struct PlaybackChapter: Sendable, Equatable, Hashable, Identifiable {
    public var id: Int
    public var index: Int
    public var startMs: Int
    public var endMs: Int
    public var title: String
    public var thumb: String?

    public var startSeconds: Double { Double(startMs) / 1000 }

    public init(id: Int, index: Int, startMs: Int, endMs: Int, title: String, thumb: String? = nil) {
        self.id = id
        self.index = index
        self.startMs = startMs
        self.endMs = endMs
        self.title = title
        self.thumb = thumb
    }
}

public enum PlaybackMarkers {
    /// Tolerant marker projection: accepts `startTimeOffset` (live PMS) and
    /// `startTime` (older agents), drops entries without a usable start, and
    /// sorts by start offset ascending.
    public static func markers(from item: PlexMetadata) -> [PlaybackMarker] {
        (item.marker ?? []).compactMap { marker -> PlaybackMarker? in
            guard let start = marker.startMs, start >= 0 else { return nil }
            let end = max(marker.endMs ?? start, start)
            let rawType = (marker.type ?? "").lowercased()
            let kind: PlaybackMarker.Kind
            switch rawType {
            case "intro": kind = .intro
            case "credits": kind = .credits
            default: kind = .other(marker.type ?? "marker")
            }
            return PlaybackMarker(
                id: marker.id ?? start,
                kind: kind,
                startMs: start,
                endMs: end,
                final: marker.finalFlag ?? false,
                text: marker.text
            )
        }
        .sorted { lhs, rhs in
            if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
            if lhs.endMs != rhs.endMs { return lhs.endMs < rhs.endMs }
            return lhs.kind.label < rhs.kind.label
        }
    }

    public static func chapters(from item: PlexMetadata) -> [PlaybackChapter] {
        (item.chapter ?? []).compactMap { chapter -> PlaybackChapter? in
            guard let start = chapter.startTimeOffset, start >= 0 else { return nil }
            let end = max(chapter.endTimeOffset ?? start, start)
            return PlaybackChapter(
                id: chapter.id ?? chapter.index ?? start,
                index: chapter.index ?? 0,
                startMs: start,
                endMs: end,
                title: chapter.tag ?? "Chapter \(chapter.index ?? 0)",
                thumb: chapter.thumb
            )
        }
        .sorted { $0.startMs < $1.startMs }
    }

    /// The marker whose window contains `positionMs` (half-open
    /// `[start, end)`; `end == start` markers count at their exact start).
    public static func activeMarker(atMs positionMs: Int, in markers: [PlaybackMarker]) -> PlaybackMarker? {
        markers.first { marker in
            if marker.endMs > marker.startMs {
                return positionMs >= marker.startMs && positionMs < marker.endMs
            }
            return positionMs == marker.startMs
        }
    }

    /// Where "Skip" should seek: the marker's end, clamped to the item's
    /// duration. Returns nil when the target is not ahead of the marker's
    /// start (nothing to skip).
    public static func skipTargetMs(for marker: PlaybackMarker, durationMs: Int) -> Int? {
        let limit = durationMs > 0 ? durationMs : marker.endMs
        let target = min(max(marker.endMs, marker.startMs), limit)
        guard target > marker.startMs else { return nil }
        return target
    }
}
