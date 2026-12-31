import Foundation

/// On-demand subtitle search result row
/// (`GET /library/metadata/{ratingKey}/subtitles`). Captured wire shape:
/// `docs/subtitle-search/subtitle-search-en.json` (live probe 2026-12-30,
/// PMS 1.43.6.11212). The provider is OpenSubtitles.com, mediated by PMS;
/// `key` is the handle the apply PUT consumes.
public struct PlexSubtitleSearchResult: Sendable, Hashable, Identifiable, Decodable {
    /// Candidate stream id. The installed stream later carries a DIFFERENT id
    /// (candidate 228033 → installed 228036 in the capture), so matching runs
    /// on title + language, never on id.
    public var id: Int
    /// `/library/streams/{id}` — the apply handle (PUT `?key=`).
    public var key: String
    public var codec: String?
    public var format: String?
    public var language: String?
    /// 3-letter (e.g. "eng"); `languageCode` carries the same value here.
    public var languageCode: String?
    public var providerTitle: String?
    /// PMS emits `score` as a STRING; integers are tolerated too.
    public var score: Int?
    /// Provider release name (the dedupe/match key against installed streams).
    public var title: String?
    /// "English" / "English SDH" — the display label for the row.
    public var displayTitle: String?
    public var hearingImpaired: Bool?
    public var forced: Bool?
    public var canAutoSync: Bool?

    enum CodingKeys: String, CodingKey {
        case id, key, codec, format, language, languageCode, providerTitle
        case score, title, displayTitle, hearingImpaired, forced, canAutoSync
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        guard let streamID = try keys.decodeFlexibleInt(ifPresent: .id) else {
            throw PlexAPIError.decoding("subtitle search row without id")
        }
        id = streamID
        guard let rowKey = try keys.decodeIfPresent(String.self, forKey: .key), !rowKey.isEmpty else {
            throw PlexAPIError.decoding("subtitle search row without key")
        }
        key = rowKey
        codec = try keys.decodeIfPresent(String.self, forKey: .codec)
        format = try keys.decodeIfPresent(String.self, forKey: .format)
        language = try keys.decodeIfPresent(String.self, forKey: .language)
        languageCode = try keys.decodeIfPresent(String.self, forKey: .languageCode)
        providerTitle = try keys.decodeIfPresent(String.self, forKey: .providerTitle)
        // Tolerant score: the wire shape is a string ("33032"); integers and
        // floats are accepted too, and anything unparseable or absent simply
        // stays nil (sorting degrades gracefully).
        if let value = try? keys.decode(Int.self, forKey: .score) {
            score = value
        } else if let text = try? keys.decode(Double.self, forKey: .score) {
            score = Int(text)
        } else if let text = try? keys.decode(String.self, forKey: .score) {
            score = Int(text.trimmingCharacters(in: .whitespaces))
        } else {
            score = nil
        }
        title = try keys.decodeIfPresent(String.self, forKey: .title)
        displayTitle = try keys.decodeIfPresent(String.self, forKey: .displayTitle)
        hearingImpaired = try keys.decodeIfPresent(Bool.self, forKey: .hearingImpaired)
        forced = try keys.decodeIfPresent(Bool.self, forKey: .forced)
        canAutoSync = try keys.decodeIfPresent(Bool.self, forKey: .canAutoSync)
    }

    public init(id: Int, key: String, codec: String? = nil, format: String? = nil,
                language: String? = nil, languageCode: String? = nil,
                providerTitle: String? = nil, score: Int? = nil, title: String? = nil,
                displayTitle: String? = nil, hearingImpaired: Bool? = nil,
                forced: Bool? = nil, canAutoSync: Bool? = nil) {
        self.id = id
        self.key = key
        self.codec = codec
        self.format = format
        self.language = language
        self.languageCode = languageCode
        self.providerTitle = providerTitle
        self.score = score
        self.title = title
        self.displayTitle = displayTitle
        self.hearingImpaired = hearingImpaired
        self.forced = forced
        self.canAutoSync = canAutoSync
    }
}

/// `MediaContainer` envelope of the subtitle search route.
public struct PlexSubtitleSearchResponse: Decodable, Sendable {
    public let container: PlexSubtitleSearchContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexSubtitleSearchContainer: Decodable, Sendable {
    public var size: Int?
    /// The library plugin identifier (`com.plexapp.plugins.library`), not a
    /// machine identifier.
    public var identifier: String?
    public var results: [PlexSubtitleSearchResult]?
    enum CodingKeys: String, CodingKey {
        case size, identifier
        case results = "Stream"
    }
}

/// Pure helpers for the subtitle search/apply/discard flow. All live-probe
/// verified 2026-12-30 (docs/subtitle-search/README.md §Verified behavior).
public enum PlexSubtitleSearchSupport {

    /// PMS does NOT score-sort results (observed order 6732, 7067, 33032):
    /// sort descending, nil scores last, stable within equal scores.
    public static func sorted(byScoreDescending results: [PlexSubtitleSearchResult]) -> [PlexSubtitleSearchResult] {
        results.enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element.score
                let right = rhs.element.score
                if let left, let right {
                    return left != right ? left > right : lhs.offset < rhs.offset
                }
                if left != nil { return true }
                if right != nil { return false }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// Subtitle streams attached by an on-demand search. They land at the
    /// PART level (`Media[].Part[].Stream[]`) with `transient` set and a
    /// `title`; embedded streams carry neither. Media-level `Stream[]` is
    /// scanned too (some server builds surface them there).
    public static func installedSubtitleStreams(from item: PlexMetadata) -> [PlexStream] {
        func installed(_ streams: [PlexStream]?) -> [PlexStream] {
            (streams ?? []).filter { stream in
                stream.streamType == 3
                    && (stream.transient != nil
                        || (stream.title != nil && stream.key != nil))
            }
        }
        var found: [PlexStream] = []
        for media in item.media ?? [] {
            found.append(contentsOf: installed(media.streams))
            for part in media.parts ?? [] {
                found.append(contentsOf: installed(part.streams))
            }
        }
        return found
    }

    /// Strict installed-stream match: normalized title + language code, then
    /// title alone. Used for the open-scan and the pre-PUT check — an
    /// unrelated unique transient must never stand in for the candidate
    /// (verifier Major 1, 2026-12-30: it would skip the PUT and register the
    /// wrong subtitle under the candidate's name).
    public static func match(candidate: PlexSubtitleSearchResult,
                             in installed: [PlexStream]) -> PlexStream? {
        let wantedTitle = normalized(candidate.title)
        guard !wantedTitle.isEmpty else { return nil }
        let wantedLanguage = normalized(candidate.languageCode)
        if let exact = installed.first(where: { stream in
            normalized(stream.title) == wantedTitle
                && normalized(stream.languageCode) == wantedLanguage
        }) {
            return exact
        }
        return installed.first(where: { normalized($0.title) == wantedTitle })
    }

    /// Post-apply polling match: strict match, or exactly one `transient`
    /// stream that was NOT installed before the apply PUT (provider release
    /// names can drift between search and install). Streams already present
    /// before the PUT can never be the answer.
    public static func matchAfterApply(candidate: PlexSubtitleSearchResult,
                                       in installed: [PlexStream],
                                       streamIDsInstalledBefore: Set<Int>) -> PlexStream? {
        if let match = match(candidate: candidate, in: installed) {
            return match
        }
        let fresh = installed.filter { stream in
            stream.transient != nil
                && (stream.id.map { !streamIDsInstalledBefore.contains($0) } ?? true)
        }
        return fresh.count == 1 ? fresh[0] : nil
    }

    /// Sidecar extension for a stream: `format`, then `codec`, filtered to
    /// alphanumerics (a server-provided string must never add path segments),
    /// capped at 8 characters (covers `webvtt`/`subrip` codec names),
    /// defaulting to "srt".
    public static func sidecarExtension(for stream: PlexStream) -> String {
        let raw = (stream.format ?? stream.codec ?? "srt").lowercased()
        let filtered = String(raw.filter { $0.isLetter || $0.isNumber }.prefix(8))
        return filtered.isEmpty ? "srt" : filtered
    }

    /// Sidecar bytes route for an installed stream:
    /// `/library/streams/{id}.{ext}` with the sanitized `sidecarExtension`.
    /// Uses the stream `key` when present.
    public static func sidecarPath(for stream: PlexStream) -> String? {
        let streamID: String
        if let key = stream.key, key.hasPrefix("/library/streams/") {
            streamID = key
        } else if let id = stream.id {
            streamID = "/library/streams/\(id)"
        } else {
            return nil
        }
        return "\(streamID).\(sidecarExtension(for: stream))"
    }

    /// Search language for a session: the player preference when it is a
    /// 2-letter code, else "en". The route requires a 2-letter code — 400
    /// without `language`, 500 for 3-letter codes (probe-verified), so the
    /// helper is the single enforcement point (verifier Minor 5).
    public static func searchLanguage(preferred: String?) -> String {
        guard let preferred else { return "en" }
        let code = preferred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard code.count == 2, code.allSatisfy({ $0.isLetter }) else { return "en" }
        return code
    }

    /// Percent-encoded query for the apply PUT: `key=<RFC 3986 encoded>`.
    /// `URLQueryItem` leaves `/` literal; the probe-verified request encoded
    /// it as `%2F`. Both parse identically, but byte-identical removes the
    /// doubt on a mutation route (verifier Minor 10).
    public static func applyKeyValue(key: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return "key=" + (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }

    private static func normalized(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }
}

// MARK: - Server client routes

extension PlexServerClient {

    /// `GET /library/metadata/{ratingKey}/subtitles?language=…` — on-demand
    /// subtitle search. The 2-letter `language` param is REQUIRED (400
    /// without; 3-letter codes 500 — verified live 2026-12-30). A cold
    /// provider query exceeded a 25 s timeout once, so this request carries
    /// an extended timeout. Results come back sorted by score descending.
    public func searchSubtitles(ratingKey: String, language: String,
                                hearingImpaired: Bool = false,
                                forced: Bool = false) async throws -> [PlexSubtitleSearchResult] {
        let data = try await request(components("/library/metadata/\(ratingKey)/subtitles", [
            ("language", language),
            ("hearingImpaired", hearingImpaired ? "1" : "0"),
            ("forced", forced ? "1" : "0"),
        ]), timeoutInterval: 75)
        let response = try PlexJSON.decode(PlexSubtitleSearchResponse.self, from: data)
        return PlexSubtitleSearchSupport.sorted(byScoreDescending: response.container.results ?? [])
    }

    /// `PUT /library/metadata/{ratingKey}/subtitles?key=…` — attach a searched
    /// subtitle to the item. The key is percent-encoded by hand
    /// (`applyKeyValue`) so the query is byte-identical to the probe-verified
    /// request. Async on the server: 200 with an empty body, and the installed
    /// stream appears at the part level within seconds (poll
    /// `itemWithExternalMedia`).
    public func applySubtitle(ratingKey: String, key: String) async throws {
        var components = components("/library/metadata/\(ratingKey)/subtitles")
        components.percentEncodedQuery = PlexSubtitleSearchSupport.applyKeyValue(key: key)
        _ = try await request(components, method: "PUT")
    }

    /// `GET /library/metadata/{ratingKey}?includeExternalMedia=1` — full item
    /// including externally attached subtitle streams (the apply-polling and
    /// removal reads).
    public func itemWithExternalMedia(ratingKey: String) async throws -> PlexMetadata {
        let data = try await request(components("/library/metadata/\(ratingKey)", [
            ("includeExternalMedia", "1"),
        ]))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        guard let metadata = response.container.metadata?.first else {
            throw PlexAPIError.decoding("item \(ratingKey) returned no metadata")
        }
        return metadata
    }

    /// `GET /library/streams/{id}.{ext}` — raw bytes of an installed search
    /// subtitle (served as text; decoders sniff the real format). Header-only
    /// credentials through `components`; never a query token.
    public func fetchSubtitleSidecar(path: String) async throws -> Data {
        try await request(components(path.hasPrefix("/") ? path : "/" + path),
                          timeoutInterval: 45)
    }

    /// `PUT /library/parts/{partId}?allParts=1&subtitleStreamID=0` — detach
    /// the item's attached search subtitle. This part-selection route is the
    /// documented discard path; `DELETE /library/streams/{id}.{ext}` stays a
    /// 400 even after discarding (the blob-store record persists).
    public func detachSubtitle(partId: Int) async throws {
        _ = try await request(components("/library/parts/\(partId)", [
            ("allParts", "1"),
            ("subtitleStreamID", "0"),
        ]), method: "PUT")
    }
}
