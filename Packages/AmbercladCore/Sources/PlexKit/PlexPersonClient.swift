import Foundation

/// Plex person-page data (person-page increment 2026-12-31; wire truth
/// `docs/person-page/` fixtures + README, research cache
/// `plex-cast-crew-person-api.md`). Three routes compose the page:
///
/// - `GET https://discover.provider.plex.tv/library/people/{tagKey}` —
///   biography, `CreditType` role summary, `External` social links. BOTH
///   Discover people routes are token-walled (live probe 2026-12-31: no
///   token → 401 "You must provide a token!", invalid → 401 "Invalid
///   token"); the app always holds the active profile's account JWT when
///   signed in, and a missing/expired JWT degrades the page to PMS-only.
///   Unknown persons answer 200 with `totalSize: 0` (community-documented;
///   not re-verifiable behind the wall).
/// - `GET …/library/people/{tagKey}/credits` — the global filmography as
///   `CreditGroup[] {title, type, Credit[] {order, Metadata}}` (container
///   key verified live as `CreditGroup`; community DTOs also accept
///   `Metadata`, so the decode stays tolerant of both). Credit rows carry
///   the hex Discover `ratingKey` — the join key for "on this server"
///   badges against the server GUID index. Plex Web fetches cloud pages at
///   `X-Plex-Container-Size: 100`; the loop below is defensive (a person's
///   role groups realistically fit one page).
/// - `GET {pms}/library/people/{tagKey}/media` — the LOCAL filmography,
///   routed through `PlexServerClient.personMedia(tagKey:)` (server token):
///   full `PlexMetadata` rows across every section in one request; people
///   arrays trimmed to bare `{tag}` SAMPLES (the person's own credit lives
///   server-side); rows carry their own `plex://movie/<hex>` /
///   `plex://show/<hex>` guids, so "on this server" badge joins use the row
///   guid tail directly (`PlexPersonSupport.plexTailIndex`) — the watchlist
///   GUID-index scan is not needed on this page.
///
/// Navigation identity is the hex `tagKey` ONLY: numeric person ids are
/// role-specific (`actor=`/`director=`/`writer=` differ for the same human —
/// the cast-crew fixture carries Matt Reeves as both `director=7208` and
/// `writer=7209` with one shared tagKey). Tokens ride only in the
/// `X-Plex-Token` header (never in URLs/logs).
public struct PlexPersonClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://discover.provider.plex.tv")!

    private let baseURL: URL
    private let identity: PlexIdentity
    private let session: URLSession

    public init(identity: PlexIdentity,
                baseURL: URL = PlexPersonClient.defaultBaseURL,
                session: URLSession = PlexURLSession.ephemeral) {
        self.baseURL = baseURL
        self.identity = identity
        self.session = session
    }

    /// `GET /library/people/{tagKey}` — the biography row, or `nil` when the
    /// person has no Discover entry (200 `totalSize: 0`). Throws
    /// `PlexAPIError.httpError(401)` when the token is missing/expired so
    /// the caller can degrade to the PMS-only page.
    public func personBio(tagKey: String, token: String) async throws -> PlexPersonBio? {
        let url = baseURL.appendingPathComponent("library/people/\(tagKey)")
        let data = try await request(url, token: token, query: nil, label: "person bio")
        return try Self.parseBio(data)
    }

    /// `GET …/library/people/{tagKey}/credits` — the global filmography
    /// groups in provider order. `pageSize` matches Plex Web's cloud fetch
    /// (100); the start-loop only continues while a page comes back full and
    /// is capped at `maxPages` (container pagination for this route is not
    /// officially documented — the loop is defensive, not load-bearing).
    public func personCredits(tagKey: String,
                              token: String,
                              pageSize: Int = 100,
                              maxPages: Int = 5) async throws -> [PlexPersonCreditGroup] {
        var groups: [PlexPersonCreditGroup] = []
        var start = 0
        var pages = 0
        while pages < maxPages {
            let size = max(1, pageSize)
            let url = baseURL.appendingPathComponent("library/people/\(tagKey)/credits")
            let data = try await request(url, token: token, query: [
                ("X-Plex-Container-Start", "\(start)"),
                ("X-Plex-Container-Size", "\(size)"),
            ], label: "person credits")
            let page = try Self.parseCredits(data)
            groups.append(contentsOf: page)
            pages += 1
            guard page.count >= size else { break }
            start += size
        }
        return groups
    }

    // MARK: - Decoding

    /// Bio envelope: `MediaContainer.{size,totalSize,Metadata[]}` — the row
    /// set carries exactly one person (verified live). Empty/absent rows are
    /// "no Discover entry", not an error.
    public static func parseBio(_ data: Data) throws -> PlexPersonBio? {
        let decoded = try PlexJSON.decode(BioEnvelope.self, from: data)
        return decoded.container.metadata?.first
    }

    /// Credits envelope with the tolerant container key (`CreditGroup`
    /// verified live; `Metadata` accepted for the community-documented
    /// variant). Credit rows decode as `PlexMetadata` — the same lenient
    /// model the Discover search consumes.
    public static func parseCredits(_ data: Data) throws -> [PlexPersonCreditGroup] {
        let decoded = try PlexJSON.decode(CreditsEnvelope.self, from: data)
        let groups = decoded.container.creditGroups ?? decoded.container.metadataGroups ?? []
        return groups
    }

    private struct BioEnvelope: Decodable {
        var container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }

        struct Container: Decodable {
            var size: Int?
            var totalSize: Int?
            var metadata: [PlexPersonBio]?
            enum CodingKeys: String, CodingKey {
                case size, totalSize
                case metadata = "Metadata"
            }
        }
    }

    private struct CreditsEnvelope: Decodable {
        var container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }

        struct Container: Decodable {
            var size: Int?
            var creditGroups: [PlexPersonCreditGroup]?
            var metadataGroups: [PlexPersonCreditGroup]?
            enum CodingKeys: String, CodingKey {
                case size
                case creditGroups = "CreditGroup"
                case metadataGroups = "Metadata"
            }
        }
    }

    private func request(_ url: URL,
                         token: String,
                         query: [(String, String)]?,
                         label: String) async throws -> Data {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        if let query, !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        guard let finalURL = components.url else {
            throw PlexAPIError.invalidResponse(label)
        }
        var request = URLRequest(url: finalURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 25
        for (key, value) in identity.headers(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse(label)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return data
    }
}

// MARK: - Models

/// One biography row from the Discover people route. Every field is
/// optional — the wall prevents field-level verification of sparse persons,
/// and legacy agents may omit sections entirely.
public struct PlexPersonBio: Sendable, Hashable, Decodable {
    /// Person name (wire `title`).
    public var name: String?
    /// Absolute public headshot URL (metadata-static.plex.tv family).
    public var thumb: String?
    /// Full biography text.
    public var summary: String?
    /// `"YYYY-MM-DD"` strings (verified live: `"1966-04-27"`).
    public var bornAt: String?
    public var diedAt: String?
    public var birthPlace: String?
    /// Short credit-style string (verified live: `"Directing"`).
    public var knownFor: String?
    /// Role summary, count-descending on the wire (verified live).
    public var creditTypes: [PlexPersonCreditType]?
    /// Social links (Instagram/Twitter/…; verified live).
    public var external: [PlexPersonExternalLink]?

    enum CodingKeys: String, CodingKey {
        case name = "title"
        case thumb, summary, bornAt, diedAt, birthPlace, knownFor
        case creditTypes = "CreditType"
        case external = "External"
    }
}

public struct PlexPersonCreditType: Sendable, Hashable, Decodable {
    public var type: String?
    public var count: Int?
    public var title: String?
}

public struct PlexPersonExternalLink: Sendable, Hashable, Decodable {
    public var id: String?
    public var source: String?
    public var sourceTitle: String?
    public var url: String?
}

/// One filmography group ("Director", "Appearances", …). `type` values seen
/// live: director/producer/writer/actor/appeared/editor/other — treated as
/// open strings; display groups by `title`. Credit rows keep provider order
/// (the per-credit `order` field is not re-sorted client-side).
public struct PlexPersonCreditGroup: Sendable, Hashable, Decodable {
    public var title: String?
    public var type: String?
    public var credits: [PlexMetadata]

    enum CodingKeys: String, CodingKey {
        case title, type
        case credits = "Credit"
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        title = try keys.decodeIfPresent(String.self, forKey: .title)
        type = try keys.decodeIfPresent(String.self, forKey: .type)
        // `Credit[].Metadata` is a single object on the wire (verified
        // live); tolerate the array shape too.
        struct CreditEntry: Decodable {
            var metadata: PlexMetadata?
            enum CodingKeys: String, CodingKey { case metadata = "Metadata" }
            init(from decoder: any Decoder) throws {
                let keys = try decoder.container(keyedBy: CodingKeys.self)
                if let single = try? keys.decode(PlexMetadata.self, forKey: .metadata) {
                    metadata = single
                } else {
                    metadata = try keys.decodeIfPresent([PlexMetadata].self, forKey: .metadata)?.first
                }
            }
        }
        let entries = try keys.decodeIfPresent([CreditEntry].self, forKey: .credits) ?? []
        credits = entries.compactMap(\.metadata)
    }

}

// MARK: - Pure policy

public enum PlexPersonSupport {
    /// Roles line under the person name: the first two `CreditType` titles
    /// joined `", "` (Plex Web's rule, bundle-verified 2026-12-31). Nil
    /// when the bio (or its role summary) is absent.
    public static func rolesLine(_ bio: PlexPersonBio?) -> String? {
        guard let titles = bio?.creditTypes?.compactMap(\.title), !titles.isEmpty else { return nil }
        let joined = titles.prefix(2).joined(separator: ", ")
        return joined.isEmpty ? nil : joined
    }

    /// "Born April 27, 1966 in Rockville Center, New York, USA · Died …" —
    /// wire dates are pure calendar days (`yyyy-MM-dd`, UTC, verified live),
    /// so BOTH formatters are UTC-pinned: a local-timezone display formatter
    /// shifts the day one earlier west of UTC (verifier M1, 2026-12-31).
    /// Formatters are created per call (Swift 6: no shared mutable statics).
    public static func lifeLine(_ bio: PlexPersonBio?) -> String? {
        guard let bio else { return nil }
        let wire = DateFormatter()
        wire.locale = Locale(identifier: "en_US_POSIX")
        wire.timeZone = TimeZone(identifier: "UTC")
        wire.dateFormat = "yyyy-MM-dd"
        let display = DateFormatter()
        display.locale = Locale.current
        display.timeZone = TimeZone(identifier: "UTC")
        display.dateFormat = "MMMM d, yyyy"

        func pretty(_ raw: String?) -> String? {
            guard let raw, let date = wire.date(from: raw) else { return nil }
            return display.string(from: date)
        }

        var parts: [String] = []
        if let born = pretty(bio.bornAt) {
            var line = "Born \(born)"
            if let place = bio.birthPlace, !place.isEmpty { line += " in \(place)" }
            parts.append(line)
        }
        if let died = pretty(bio.diedAt) {
            parts.append("Died \(died)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Filmography order: most recent first — `originallyAvailableAt` when
    /// parseable, else the `year` as a January-1 proxy; unknowns last; ties
    /// keep wire order.
    public static func mostRecentFirst(_ items: [PlexMetadata]) -> [PlexMetadata] {
        items.enumerated()
            .sorted { lhs, rhs in
                let left = sortDate(lhs.element)
                let right = sortDate(rhs.element)
                switch (left, right) {
                case (let l?, let r?):
                    if l != r { return l > r }
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    break
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    private static func sortDate(_ item: PlexMetadata) -> String? {
        // Comparable "YYYY-MM-DD" sort key — no Date formatters needed. All
        // Plex dates are UTC (ISO-8601 with `Z` or date-only), so
        // lexicographic order equals chronological order; the date prefix
        // dominates any time tail. Unknown values sort last (caller).
        if let text = item.originallyAvailableAt {
            let day = String(text.prefix(10))
            if isCalendarDay(day) { return day }
        }
        if let year = item.year, year > 0 {
            return String(format: "%04d-01-01", year)
        }
        return nil
    }

    private static func isCalendarDay(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else {
            return false
        }
        return parts.allSatisfy { chunk in !chunk.isEmpty && chunk.allSatisfy(\.isNumber) }
    }

    /// GUID-index tail map for badge joins: `plex://movie/<hex>` →
    /// `<hex>` → local ratingKey. Non-plex guids (imdb/tvdb/tmdb) carry no
    /// Discover hex and are skipped. Built ONCE per page load from the
    /// local `/media` rows' OWN guids, then each credit row's hex
    /// `ratingKey` is an O(1) lookup.
    public static func plexTailIndex(_ guidIndex: [String: String]) -> [String: String] {
        var tails: [String: String] = [:]
        for (guid, ratingKey) in guidIndex {
            guard guid.hasPrefix("plex://"),
                  let slash = guid.lastIndex(of: "/") else { continue }
            let tail = String(guid[guid.index(after: slash)...])
            guard !tail.isEmpty else { continue }
            tails[tail] = ratingKey
        }
        return tails
    }

    /// "On this server" badge + navigation key for one global credit row:
    /// the local ratingKey when the server GUID index knows the row's hex
    /// Discover id, else nil.
    public static func localRatingKey(creditRatingKey: String,
                                      tailIndex: [String: String]) -> String? {
        let trimmed = creditRatingKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return tailIndex[trimmed]
    }
}