import Foundation

// MARK: - Cloud (plex.tv) models

public struct PlexResource: Sendable, Identifiable, Hashable {
    public var id: String { name + (publicAddress ?? "") }
    public var name: String
    /// Comma-separated capability list ("server", "music", …) — Plex sends a
    /// single string, not an array.
    public var provides: String
    public var presence: Bool
    public var owned: Bool
    public var accessToken: String?
    public var connections: [PlexConnection]
    public var publicAddress: String?
    public var home: Bool?
    public var ownerId: String?

    public var providesList: [String] {
        provides.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public var isServer: Bool { providesList.contains("server") }

    public init(name: String, provides: String, presence: Bool, owned: Bool,
                accessToken: String?, connections: [PlexConnection],
                publicAddress: String?, home: Bool?, ownerId: String?) {
        self.name = name
        self.provides = provides
        self.presence = presence
        self.owned = owned
        self.accessToken = accessToken
        self.connections = connections
        self.publicAddress = publicAddress
        self.home = home
        self.ownerId = ownerId
    }
}

public struct PlexConnection: Sendable, Hashable, Decodable {
    public var address: String
    public var port: Int?
    public var protocolField: String
    public var uri: String
    public var local: Bool

    enum CodingKeys: String, CodingKey {
        case address, port, uri, local
        case protocolField = "protocol"
    }

    public init(address: String, port: Int?, protocolField: String, uri: String, local: Bool) {
        self.address = address
        self.port = port
        self.protocolField = protocolField
        self.uri = uri
        self.local = local
    }

    public var isPlexDirect: Bool {
        address.contains("plex.direct") || uri.contains("plex.direct")
    }

    public var isHTTPS: Bool { protocolField.lowercased().contains("https") }
}

public struct PlexAccount: Sendable, Hashable {
    public var id: String
    public var title: String?
    public var friendlyName: String?
    public var email: String?
    public var home: Bool?
    public var homeAdmin: Bool?
    public var guest: Bool?
    /// Whether the Plex account reports an active Plex Pass (`roles` contains
    /// `plexpass`, else `subscription.active`). `nil` when the payload carries
    /// neither field — capability-gated features must treat unknown as not
    /// confirmed.
    public var plexPass: Bool?
    /// Absolute plex.tv avatar URL (`https://plex.tv/users/…/avatar?c=…`).
    public var thumb: String?

    public init(id: String, title: String?, friendlyName: String?, email: String?,
                home: Bool?, homeAdmin: Bool?, guest: Bool?, plexPass: Bool? = nil,
                thumb: String? = nil) {
        self.id = id
        self.title = title
        self.friendlyName = friendlyName
        self.email = email
        self.home = home
        self.homeAdmin = homeAdmin
        self.guest = guest
        self.plexPass = plexPass
        self.thumb = thumb
    }
}

/// A Plex Home profile. `GET https://plex.tv/api/home/users` answers with
/// **XML** (even with `Accept: application/json`), so this is built by
/// `PlexHomeUsersXMLParser`, not Codable (verified live, Phase 0a).
public struct PlexHomeUser: Sendable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var guest: Bool
    public var homeAdmin: Bool
    public var email: String?
    public var username: String?
    /// Plex Home profiles may require a PIN; the server answers `hasPassword`
    /// (also exposed as `protected` by some endpoints).
    public var hasPassword: Bool
    /// Restricted profile (library/rating restrictions enforced by Plex).
    public var restricted: Bool
    /// Absolute plex.tv avatar URL (`https://plex.tv/users/…/avatar?c=…`);
    /// the `c` query value changes when the picture is updated.
    public var thumb: String?

    public init(id: String, title: String, guest: Bool, homeAdmin: Bool,
                email: String?, username: String?,
                hasPassword: Bool = false, restricted: Bool = false,
                thumb: String? = nil) {
        self.id = id
        self.title = title
        self.guest = guest
        self.homeAdmin = homeAdmin
        self.email = email
        self.username = username
        self.hasPassword = hasPassword
        self.restricted = restricted
        self.thumb = thumb
    }
}

// MARK: - Server models

public struct PlexSection: Sendable, Identifiable, Hashable, Decodable {
    public var id: String { uuid ?? key }
    public var key: String
    public var title: String?
    /// "movie", "show", "artist", …
    public var type: String?
    public var uuid: String?
    public var scanning: Bool?
    public var agent: String?

    public init(key: String, title: String?, type: String?, uuid: String?,
                scanning: Bool?, agent: String?) {
        self.key = key
        self.title = title
        self.type = type
        self.uuid = uuid
        self.scanning = scanning
        self.agent = agent
    }

    /// Numeric section ID parsed from keys like "1" or "/library/sections/1/all".
    public var sectionID: Int? {
        if let direct = Int(key) { return direct }
        let parts = key.split(separator: "/")
        // "/library/sections/<id>/all"
        if let idx = parts.firstIndex(of: "sections"), idx + 1 < parts.count, let id = Int(parts[idx + 1]) {
            return id
        }
        return nil
    }

    public static func videoLibraries(from directories: [PlexSection]) -> [PlexSection] {
        directories.filter { section in
            guard let type = section.type else { return false }
            // Video libraries only; music/photo are out of scope (PLAN §2.6 P2).
            return ["movie", "show"].contains(type) || section.scanning == true
        }
    }
}

extension KeyedDecodingContainer {
    /// Lenient `Int?` id decode: integers (the PMS shape) or strings (the
    /// Plex Discover provider shape — numeric or hex). Absent, null, and
    /// non-numeric strings all decode as nil; ids are never displayed, and
    /// the watchlist join uses `guid`. This lets provider envelopes decode in
    /// a single pass with no per-item JSON repair (2026-12-30 perf audit
    /// option 6).
    func decodeFlexibleInt(ifPresent key: Key) throws -> Int? {
        if let value = try? decode(Int.self, forKey: key) { return value }
        if let text = try? decode(String.self, forKey: key) { return Int(text) }
        return nil
    }
}

public struct PlexTag: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    public var filter: String?
    public var tag: String?

    enum CodingKeys: String, CodingKey { case id, filter, tag }

    /// Discover tag arrays carry hex-STRING ids where PMS carries integers;
    /// the flexible decode keeps one model for both shapes (the id is never
    /// displayed — `tag`/`filter` carry everything the UI renders).
    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decodeFlexibleInt(ifPresent: .id)
        filter = try keys.decodeIfPresent(String.self, forKey: .filter)
        tag = try keys.decodeIfPresent(String.self, forKey: .tag)
    }
}

public struct PlexStream: Sendable, Hashable, Decodable, Encodable {
    /// 1 = video, 2 = audio, 3 = subtitle (text), 4 = embedded image subs.
    public var streamType: Int?
    public var codec: String?
    public var language: String?
    public var languageCode: String?
    public var title: String?
    public var forced: Bool?
    public var defaultStream: Bool?
    public var channels: Int?
    public var audioChannelLayout: String?
    public var bitrate: Int?
    public var width: Int?
    public var height: Int?
    public var duration: Int?
    public var selected: Bool?
    /// Stream index inside the part (0-based in Plex responses).
    public var index: Int?
    public var profile: String?
    public var level: Int?
    public var frameRate: Double?
    public var bitDepth: Int?
    public var colorTrc: String?
    public var colorPrimaries: String?
    public var colorSpace: String?
    public var displayTitle: String?
    // Subtitle-search fields (Step 2 increment 2026-12-30; captured wire
    // shapes in docs/subtitle-search/): stream id + the `/library/streams/{id}`
    // handle, the installed-search-subtitle `transient` marker, provider
    // metadata for the search UI, and the sidecar format. All optional —
    // embedded streams never carry them.
    public var id: Int?
    public var key: String?
    /// "1" on streams attached by an on-demand subtitle search; embedded
    /// streams never carry it (installed-subtitle detection marker).
    public var transient: String?
    public var providerTitle: String?
    public var hearingImpaired: Bool?
    public var format: String?
    // Dolby Vision signalling (Plex 1.40+ stream attributes; absent on SDR).
    public var DOVIPresent: Bool?
    public var DOVIProfile: Int?
    public var DOVILevel: Int?
    public var DOVIVersion: String?
    public var DOVIBLPresent: Bool?
    public var DOVIELPresent: Bool?
    public var DOVIRPUPresent: Bool?
    public var DOVIBLCompatID: Int?

    enum CodingKeys: String, CodingKey {
        case streamType, codec, language, languageCode, title, forced, channels
        case audioChannelLayout, bitrate, width, height, duration, selected, index
        case profile, level, frameRate, bitDepth, colorTrc, colorPrimaries, colorSpace
        case displayTitle
        case id, key, transient, providerTitle, hearingImpaired, format
        case DOVIPresent, DOVIProfile, DOVILevel, DOVIVersion, DOVIBLPresent
        case DOVIELPresent, DOVIRPUPresent, DOVIBLCompatID
        case defaultStream = "default"
    }

    /// Custom decode: the subtitle-search `id` uses the flexible Int/string
    /// decode (Discover-provider shapes carry string ids elsewhere in the
    /// item trees); every other field keeps its lenient optional decode.
    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        streamType = try keys.decodeIfPresent(Int.self, forKey: .streamType)
        codec = try keys.decodeIfPresent(String.self, forKey: .codec)
        language = try keys.decodeIfPresent(String.self, forKey: .language)
        languageCode = try keys.decodeIfPresent(String.self, forKey: .languageCode)
        title = try keys.decodeIfPresent(String.self, forKey: .title)
        forced = try keys.decodeIfPresent(Bool.self, forKey: .forced)
        defaultStream = try keys.decodeIfPresent(Bool.self, forKey: .defaultStream)
        channels = try keys.decodeIfPresent(Int.self, forKey: .channels)
        audioChannelLayout = try keys.decodeIfPresent(String.self, forKey: .audioChannelLayout)
        bitrate = try keys.decodeIfPresent(Int.self, forKey: .bitrate)
        width = try keys.decodeIfPresent(Int.self, forKey: .width)
        height = try keys.decodeIfPresent(Int.self, forKey: .height)
        duration = try keys.decodeIfPresent(Int.self, forKey: .duration)
        selected = try keys.decodeIfPresent(Bool.self, forKey: .selected)
        index = try keys.decodeIfPresent(Int.self, forKey: .index)
        profile = try keys.decodeIfPresent(String.self, forKey: .profile)
        level = try keys.decodeIfPresent(Int.self, forKey: .level)
        frameRate = try keys.decodeIfPresent(Double.self, forKey: .frameRate)
        bitDepth = try keys.decodeIfPresent(Int.self, forKey: .bitDepth)
        colorTrc = try keys.decodeIfPresent(String.self, forKey: .colorTrc)
        colorPrimaries = try keys.decodeIfPresent(String.self, forKey: .colorPrimaries)
        colorSpace = try keys.decodeIfPresent(String.self, forKey: .colorSpace)
        displayTitle = try keys.decodeIfPresent(String.self, forKey: .displayTitle)
        id = try keys.decodeFlexibleInt(ifPresent: .id)
        key = try keys.decodeIfPresent(String.self, forKey: .key)
        transient = try keys.decodeIfPresent(String.self, forKey: .transient)
        providerTitle = try keys.decodeIfPresent(String.self, forKey: .providerTitle)
        hearingImpaired = try keys.decodeIfPresent(Bool.self, forKey: .hearingImpaired)
        format = try keys.decodeIfPresent(String.self, forKey: .format)
        DOVIPresent = try keys.decodeIfPresent(Bool.self, forKey: .DOVIPresent)
        DOVIProfile = try keys.decodeIfPresent(Int.self, forKey: .DOVIProfile)
        DOVILevel = try keys.decodeIfPresent(Int.self, forKey: .DOVILevel)
        DOVIVersion = try keys.decodeIfPresent(String.self, forKey: .DOVIVersion)
        DOVIBLPresent = try keys.decodeIfPresent(Bool.self, forKey: .DOVIBLPresent)
        DOVIELPresent = try keys.decodeIfPresent(Bool.self, forKey: .DOVIELPresent)
        DOVIRPUPresent = try keys.decodeIfPresent(Bool.self, forKey: .DOVIRPUPresent)
        DOVIBLCompatID = try keys.decodeIfPresent(Int.self, forKey: .DOVIBLCompatID)
    }

    public init() {}

    /// True when the stream carries Dolby Vision (flag set, or profile
    /// present, or a DV-naming display title as fallback).
    public var isDolbyVision: Bool {
        if DOVIPresent == true { return true }
        if let profile = DOVIProfile, profile > 0 { return true }
        let title = (displayTitle ?? "").lowercased()
        return title.contains("dolby vision") || title.contains("dovi")
    }

    /// Dolby Vision profile number as Plex signals it: 5, 7, 81, 84, 10
    /// (8.1/8.4 split by BL compatibility id: 1 → 8.1, 4 → 8.4), or nil.
    public var dolbyVisionProfile: Int? {
        guard isDolbyVision, let raw = DOVIProfile else { return nil }
        switch raw {
        case 5: return 5
        case 7: return 7
        case 8:
            // BLCompatID: 1 = HDR10 base (8.1), 4 = HLG base (8.4), 2 = SDR (8.2).
            switch DOVIBLCompatID {
            case 4: return 84
            case 2: return 82
            default: return 81
            }
        case 9: return 10
        case 10: return 10
        default: return raw
        }
    }

    /// Plex does not expose MEL vs FEL; unknown is conservative (the planner
    /// treats unknown P7 as possibly FEL when stating the residual caveat).
    public var dolbyVisionEnhancementLayer: PlexDolbyVisionEnhancementLayer {
        .unknown
    }
}

/// Plex does not publish the Profile 7 enhancement-layer type (MEL vs FEL).
public enum PlexDolbyVisionEnhancementLayer: String, Sendable, Hashable {
    case unknown, mel, fel
}

/// Intro/credits marker (Plex uses `startTimeOffset`, not `startTime`; both
/// are tolerated on decode).
public struct PlexMarker: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    public var type: String?
    public var startTimeOffset: Int?
    public var endTimeOffset: Int?
    /// Older agents emit `startTime`/`endTime`; tolerated, never required.
    public var startTime: Int?
    public var endTime: Int?
    public var text: String?
    public var finalFlag: Bool?

    enum CodingKeys: String, CodingKey {
        case id, type, startTimeOffset, endTimeOffset, startTime, endTime, text
        case finalFlag = "final"
    }

    public init(id: Int? = nil, type: String? = nil, startTimeOffset: Int? = nil,
                endTimeOffset: Int? = nil, startTime: Int? = nil, endTime: Int? = nil,
                text: String? = nil, finalFlag: Bool? = nil) {
        self.id = id
        self.type = type
        self.startTimeOffset = startTimeOffset
        self.endTimeOffset = endTimeOffset
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.finalFlag = finalFlag
    }

    public var startMs: Int? { startTimeOffset ?? startTime }
    public var endMs: Int? { endTimeOffset ?? endTime }
}

public struct PlexChapter: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    public var index: Int?
    public var startTimeOffset: Int?
    public var endTimeOffset: Int?
    public var tag: String?
    public var thumb: String?
    public var filter: String?

    public init(id: Int? = nil, index: Int? = nil, startTimeOffset: Int? = nil,
                endTimeOffset: Int? = nil, tag: String? = nil, thumb: String? = nil, filter: String? = nil) {
        self.id = id
        self.index = index
        self.startTimeOffset = startTimeOffset
        self.endTimeOffset = endTimeOffset
        self.tag = tag
        self.thumb = thumb
        self.filter = filter
    }
}

public struct PlexPart: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    /// Original file path on the server (e.g. "/library/parts/3491/…/file.mkv").
    public var key: String?
    public var size: Int64?
    public var container: String?
    public var duration: Int?
    public var file: String?
    public var streams: [PlexStream]?

    enum CodingKeys: String, CodingKey {
        case id, key, size, container, duration, file
        case streams = "Stream"
    }

    /// Flexible `id` decode: Discover provider parts carry a String id where
    /// PMS carries an integer (2026-12-30 perf audit option 6).
    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decodeFlexibleInt(ifPresent: .id)
        key = try keys.decodeIfPresent(String.self, forKey: .key)
        size = try keys.decodeIfPresent(Int64.self, forKey: .size)
        container = try keys.decodeIfPresent(String.self, forKey: .container)
        duration = try keys.decodeIfPresent(Int.self, forKey: .duration)
        file = try keys.decodeIfPresent(String.self, forKey: .file)
        streams = try keys.decodeIfPresent([PlexStream].self, forKey: .streams)
    }
}

public struct PlexMedia: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    public var container: String?
    public var videoCodec: String?
    public var videoResolution: String?
    public var videoProfile: String?
    public var videoFrameRate: String?
    public var videoDynamicRange: String?
    public var videoDynamicRangeType: String?
    public var videoBitDepth: Int?
    public var audioCodec: String?
    public var audioChannels: Int?
    public var audioProfile: String?
    public var bitrate: Int?
    public var width: Int?
    public var height: Int?
    public var duration: Int?
    public var parts: [PlexPart]?
    public var streams: [PlexStream]?

    enum CodingKeys: String, CodingKey {
        case id, container, videoCodec, videoResolution, videoProfile, videoFrameRate
        case videoDynamicRange, videoDynamicRangeType, videoBitDepth
        case audioCodec, audioChannels, audioProfile, bitrate, width, height, duration
        case parts = "Part"
        case streams = "Stream"
    }

    /// Flexible `id` decode: Discover provider media can carry a String id
    /// where PMS carries an integer (2026-12-30 perf audit option 6).
    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decodeFlexibleInt(ifPresent: .id)
        container = try keys.decodeIfPresent(String.self, forKey: .container)
        videoCodec = try keys.decodeIfPresent(String.self, forKey: .videoCodec)
        videoResolution = try keys.decodeIfPresent(String.self, forKey: .videoResolution)
        videoProfile = try keys.decodeIfPresent(String.self, forKey: .videoProfile)
        videoFrameRate = try keys.decodeIfPresent(String.self, forKey: .videoFrameRate)
        videoDynamicRange = try keys.decodeIfPresent(String.self, forKey: .videoDynamicRange)
        videoDynamicRangeType = try keys.decodeIfPresent(String.self, forKey: .videoDynamicRangeType)
        videoBitDepth = try keys.decodeIfPresent(Int.self, forKey: .videoBitDepth)
        audioCodec = try keys.decodeIfPresent(String.self, forKey: .audioCodec)
        audioChannels = try keys.decodeIfPresent(Int.self, forKey: .audioChannels)
        audioProfile = try keys.decodeIfPresent(String.self, forKey: .audioProfile)
        bitrate = try keys.decodeIfPresent(Int.self, forKey: .bitrate)
        width = try keys.decodeIfPresent(Int.self, forKey: .width)
        height = try keys.decodeIfPresent(Int.self, forKey: .height)
        duration = try keys.decodeIfPresent(Int.self, forKey: .duration)
        parts = try keys.decodeIfPresent([PlexPart].self, forKey: .parts)
        streams = try keys.decodeIfPresent([PlexStream].self, forKey: .streams)
    }

    public var firstPart: PlexPart? { parts?.first }
}

public struct PlexMetadata: Sendable, Identifiable, Hashable, Decodable, Encodable {
    public var ratingKey: String
    public var id: String { ratingKey }
    /// Plex metadata GUID (`plex://movie/<discoverKey>`, `plex://show/…`).
    /// Watchlist items carry this without a server ratingKey, so it is the
    /// join key between the account watchlist and library items.
    public var guid: String?
    public var type: String?          // "movie", "show", "season", "episode", "collection", …
    public var title: String?
    public var summary: String?
    public var tagline: String?
    public var year: Int?
    public var originallyAvailableAt: String?
    public var contentRating: String?
    public var userRating: Double?
    public var audienceRating: Double?
    public var rating: Double?
    public var duration: Int?         // milliseconds
    public var viewOffset: Int?       // milliseconds into the item
    public var viewCount: Int?
    public var lastViewedAt: Int?
    public var addedAt: Int?
    public var parentRatingKey: String?
    public var grandparentRatingKey: String?
    public var grandparentTitle: String?
    public var parentTitle: String?
    public var parentIndex: Int?
    public var index: Int?
    public var leafCount: Int?
    public var viewedLeafCount: Int?
    public var childCount: Int?
    public var studio: String?
    public var thumb: String?
    public var parentThumb: String?
    public var grandparentThumb: String?
    public var art: String?
    public var key: String?
    public var genre: [PlexTag]?
    public var country: [PlexTag]?
    /// Structured people arrays (cast & crew increment 2026-12-31) — wire
    /// truth `docs/cast-crew/`; merged strip policy lives in
    /// `PlexCreditsSupport`. `producer` is emitted by live PMS 1.43.x and
    /// the official People table; tolerated when absent.
    public var director: [PlexPersonCredit]?
    public var writer: [PlexPersonCredit]?
    public var role: [PlexPersonCredit]?
    public var producer: [PlexPersonCredit]?
    public var media: [PlexMedia]?
    public var marker: [PlexMarker]?
    public var chapter: [PlexChapter]?
    /// Library section membership (tolerant decode; some payload shapes omit
    /// it). Downloads use it to group an offline Library view.
    public var librarySectionID: Int?
    public var librarySectionTitle: String?

    enum CodingKeys: String, CodingKey {
        case ratingKey, guid, type, title, summary, tagline, year, originallyAvailableAt
        case contentRating, userRating, audienceRating, rating, duration
        case viewOffset, viewCount, lastViewedAt, addedAt
        case parentRatingKey, grandparentRatingKey, grandparentTitle, parentTitle
        case parentThumb, grandparentThumb
        case parentIndex, index, leafCount, viewedLeafCount, childCount
        case studio, thumb, art, key
        case genre = "Genre"
        case country = "Country"
        case director = "Director"
        case writer = "Writer"
        case role = "Role"
        case producer = "Producer"
        case media = "Media"
        case marker = "Marker"
        case chapter = "Chapter"
        case librarySectionID, librarySectionTitle
    }

    public var firstMedia: PlexMedia? { media?.first }

    /// "S2 · E4" for episodes; nil otherwise.
    public var episodeCode: String? {
        guard type == "episode", let index else { return nil }
        if let season = parentIndex { return "S\(season) · E\(index)" }
        return "E\(index)"
    }

    /// "Show · S1 E2" metadata line for episodes.
    public var episodeLine: String? {
        guard type == "episode" else { return nil }
        var parts: [String] = []
        if let grandparentTitle { parts.append(grandparentTitle) }
        if let code = episodeCode { parts.append(code) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Series-level item for shelves that present episodes or seasons as
    /// their show's poster card (Home's Recently Added in TV Shows): the
    /// card, its click and its context menu then all target the series, not
    /// one child item. Only the series identity (ratingKey, type, title,
    /// poster) survives; child metadata is cleared so the copy cannot be
    /// mistaken for an episode/season.
    public var seriesCardItem: PlexMetadata {
        switch type {
        case "episode":
            guard let showKey = grandparentRatingKey else { return self }
            return seriesCard(key: showKey,
                              title: grandparentTitle ?? title,
                              poster: grandparentThumb ?? parentThumb ?? thumb)
        case "season":
            guard let showKey = parentRatingKey else { return self }
            return seriesCard(key: showKey,
                              title: parentTitle ?? title,
                              poster: parentThumb ?? thumb)
        default:
            return self
        }
    }

    private func seriesCard(key: String, title: String?, poster: String?) -> PlexMetadata {
        var show = self
        show.ratingKey = key
        show.type = "show"
        // The child episode/season guid must not survive on the series card:
        // watchlist actions derive the Discover key from movie/show GUIDs only.
        show.guid = nil
        show.title = title
        show.thumb = poster
        show.summary = nil
        show.tagline = nil
        show.year = nil
        show.originallyAvailableAt = nil
        show.contentRating = nil
        show.userRating = nil
        show.audienceRating = nil
        show.rating = nil
        show.duration = nil
        show.viewOffset = nil
        show.viewCount = nil
        show.lastViewedAt = nil
        show.addedAt = nil
        show.parentRatingKey = nil
        show.grandparentRatingKey = nil
        show.grandparentTitle = nil
        show.parentTitle = nil
        show.parentThumb = nil
        show.grandparentThumb = nil
        show.parentIndex = nil
        show.index = nil
        show.leafCount = nil
        show.viewedLeafCount = nil
        show.childCount = nil
        show.studio = nil
        show.art = nil
        show.key = nil
        show.genre = nil
        show.country = nil
        show.director = nil
        show.writer = nil
        show.role = nil
        show.producer = nil
        show.media = nil
        show.marker = nil
        show.chapter = nil
        show.librarySectionID = nil
        show.librarySectionTitle = nil
        return show
    }
}

/// Generic `Directory[]` entry: seasons ("All episodes"), collections, people.
public struct PlexDirectoryEntry: Sendable, Identifiable, Hashable, Decodable {
    public var id: String { key ?? (tagKey ?? title ?? UUID().uuidString) }
    public var key: String?
    public var title: String?
    public var thumb: String?
    public var summary: String?
    public var type: String?
    public var leafCount: Int?
    public var viewedLeafCount: Int?
    public var tag: String?
    public var tagKey: String?
    public var year: Int?

    enum CodingKeys: String, CodingKey {
        case key, title, thumb, summary, type, leafCount, viewedLeafCount, tag, tagKey, year
    }
}

public struct PlexHubItem: Sendable, Identifiable, Hashable, Decodable {
    public var id: String { hubIdentifier ?? hubKey ?? title ?? UUID().uuidString }
    public var hubIdentifier: String?
    public var hubKey: String?
    public var title: String?
    public var type: String?
    public var style: String?
    public var size: Int?
    public var more: Bool?
    public var context: String?
    public var promoted: Bool?
    public var items: [PlexMetadata]?

    enum CodingKeys: String, CodingKey {
        case hubIdentifier, hubKey, title, type, style, size, more, context, promoted
        case items = "Metadata"
    }
}

// MARK: - Response envelopes

public struct PlexMetadataContainer: Sendable, Hashable, Decodable {
    public var size: Int?
    public var totalSize: Int?
    public var metadata: [PlexMetadata]?
    public var directory: [PlexDirectoryEntry]?

    enum CodingKeys: String, CodingKey {
        case size, totalSize
        case metadata = "Metadata"
        case directory = "Directory"
    }
}

public struct PlexHubContainer: Sendable, Hashable, Decodable {
    public var size: Int?
    public var totalSize: Int?
    public var hubs: [PlexHubItem]?

    enum CodingKeys: String, CodingKey {
        case size, totalSize
        case hubs = "Hub"
    }
}

public struct PlexSectionsContainer: Sendable, Hashable, Decodable {
    public var size: Int?
    public var directories: [PlexSection]?

    enum CodingKeys: String, CodingKey {
        case size
        case directories = "Directory"
    }
}

public struct PlexMetadataResponse: Decodable, Sendable {
    public let container: PlexMetadataContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexHubResponse: Decodable, Sendable {
    public let container: PlexHubContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexSectionsResponse: Decodable, Sendable {
    public let container: PlexSectionsContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public enum PlexJSON {
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw PlexAPIError.decoding(PlexRedactor.redact(String(describing: error)))
        }
    }
}
