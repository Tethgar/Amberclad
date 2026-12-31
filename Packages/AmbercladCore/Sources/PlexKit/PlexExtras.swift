import Foundation

/// One trailer/extras clip (`GET /library/metadata/{ratingKey}/extras`,
/// live-verified 2026-12-31; fixtures `docs/detail-extras/`). Server rows
/// are `type=clip` with a string `subtype` (trailer/interview/
/// behindTheScenes/sceneOrSample/…) and the numeric `extraType` seen in the
/// capture (1 trailer, 3 interview, 5 featurette/behind-the-scenes,
/// 6 scene-or-sample). Provider-hosted clips carry an `iva://` guid; PMS
/// proxies them as ordinary `Media`/`Part` rows (server-relative
/// `/services/iva/…` keys, `premium: true`), so "ship whatever plays"
/// (user decision 2026-12-30) reduces to: at least one part with a key.
public struct PlexExtraClip: Sendable, Hashable, Identifiable, Decodable {
    public let ratingKey: String
    public let title: String?
    public let summary: String?
    /// e.g. "trailer", "interview", "behindTheScenes", "sceneOrSample".
    public let subtype: String?
    public let extraType: Int?
    /// Milliseconds.
    public let duration: Int?
    public let thumb: String?
    public let year: Int?
    public let index: Int?
    public let media: [PlexMedia]?

    public var id: String { ratingKey }

    enum CodingKeys: String, CodingKey {
        case ratingKey, title, summary, subtype, extraType, duration, thumb, year, index
        case media = "Media"
    }
}

public struct PlexExtrasResponse: Decodable, Sendable {
    public let container: PlexExtrasContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexExtrasContainer: Decodable, Sendable {
    public var size: Int?
    public var clips: [PlexExtraClip]?
    enum CodingKeys: String, CodingKey {
        case size
        case clips = "Metadata"
    }
}

// MARK: - Pure policy

public enum PlexExtrasSupport {
    /// "Ship whatever plays" (user decision 2026-12-30): an extra is only
    /// offered when the server delivered at least one part with a key.
    /// Clips without parts (provider rows the server could not proxy) stay
    /// hidden rather than dead-ending on tap.
    public static func playable(_ clips: [PlexExtraClip]) -> [PlexExtraClip] {
        clips.filter { clip in
            (clip.media ?? []).contains { medium in
                (medium.parts ?? []).contains { part in
                    !(part.key ?? "").isEmpty
                }
            }
        }
    }

    /// Display order: trailers first, then behind-the-scenes/featurettes,
    /// interviews, scenes/samples, anything unknown last. Stable within a
    /// group by the server `index`, then title.
    public static func ordered(_ clips: [PlexExtraClip]) -> [PlexExtraClip] {
        clips.enumerated().sorted { lhs, rhs in
            let left = rank(lhs.element), right = rank(rhs.element)
            if left != right { return left < right }
            let li = lhs.element.index ?? Int.max, ri = rhs.element.index ?? Int.max
            if li != ri { return li < ri }
            return (lhs.element.title ?? "") < (rhs.element.title ?? "")
        }
        .map(\.element)
    }

    private static func rank(_ clip: PlexExtraClip) -> Int {
        switch clip.subtype {
        case "trailer": return 0
        case "behindTheScenes", "featurette": return 1
        case "interview": return 2
        case "sceneOrSample", "scene", "sample": return 3
        default: break
        }
        switch clip.extraType {
        case 1: return 0
        case 5: return 1
        case 3: return 2
        case 6: return 3
        default: return 4
        }
    }

    /// Human label for a clip's kind (row meta line).
    public static func label(for clip: PlexExtraClip) -> String {
        switch clip.subtype {
        case "trailer": return "Trailer"
        case "interview": return "Interview"
        case "behindTheScenes", "featurette": return "Behind the Scenes"
        case "sceneOrSample", "scene", "sample": return "Scene"
        case "short": return "Short"
        case "musicVideo": return "Music Video"
        default: break
        }
        switch clip.extraType {
        case 1: return "Trailer"
        case 5: return "Behind the Scenes"
        case 3: return "Interview"
        case 6: return "Scene"
        default: return "Extra"
        }
    }
}

// MARK: - Server route

extension PlexServerClient {
    /// `GET /library/metadata/{ratingKey}/extras` — the trailers/extras
    /// attached to an item. Entries resolve like any metadata (their
    /// ratingKeys load through the normal item path), so playback needs no
    /// special wiring; clips never write watch state (user decision
    /// 2026-12-31 — gated in PlaybackCoordinator, not here).
    public func metadataExtras(ratingKey: String) async throws -> [PlexExtraClip] {
        let data = try await request(components("/library/metadata/\(ratingKey)/extras"))
        let response = try PlexJSON.decode(PlexExtrasResponse.self, from: data)
        return response.container.clips ?? []
    }
}
