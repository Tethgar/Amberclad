import Foundation

/// Plex global catalog (Discover) search — the query behind app.plex.tv
/// search for titles that may not be on the user's server. Live-verified
/// 2026-12-29 (`docs/discover-search/fixtures/`, contract in the private
/// brain `specs/discover-search.md`):
/// - `GET /library/search` on `discover.provider.plex.tv`
/// - `searchTypes` is required; `searchProviders` must begin with `discover`
///   (`PLEXAVOD` alone → 400)
/// - `limit` has a provider-side floor of 10; there is NO pagination —
///   `X-Plex-Container-*` params are ignored and `includeMetadata=1` is a
///   no-op, so neither is sent
/// - Results: `MediaContainer.SearchResults[].SearchResult[].Metadata` with a
///   24-char-hex `ratingKey` and a matching `plex://movie/<hex>` /
///   `plex://show/<hex>` `guid` — directly consumable by the watchlist
///   actions (live add → userState → remove round trip PASSED).
///
/// Tokens ride only in the `X-Plex-Token` header (never in URLs/logs). The
/// read tolerates anonymous access, but the client always sends the active
/// profile's account token for consistency with `PlexWatchlistClient`.
public struct PlexDiscoverSearchClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://discover.provider.plex.tv")!

    /// One flattened catalog hit: provider metadata plus the search group it
    /// arrived in (`external` = "More Ways To Watch", `plex` = "Free On
    /// Demand") and the relevance score.
    public struct Result: Sendable, Identifiable, Hashable {
        public let item: PlexMetadata
        public let groupID: String
        public let score: Double?

        public var id: String { item.ratingKey }

        /// Watchlist-consumable Discover key: the `plex://` GUID tail when
        /// present, else the 24-char-hex `ratingKey` (search results carry
        /// both; the hex shape never collides with PMS numeric keys).
        public var discoverKey: String? {
            PlexWatchlistClient.discoverKey(for: item) ?? Self.hexRatingKey(item.ratingKey)
        }

        static func hexRatingKey(_ ratingKey: String) -> String? {
            let trimmed = ratingKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 24, trimmed.allSatisfy({ $0.isHexDigit }) else { return nil }
            return trimmed
        }
    }

    private let baseURL: URL
    private let identity: PlexIdentity
    private let session: URLSession

    public init(identity: PlexIdentity,
                baseURL: URL = PlexDiscoverSearchClient.defaultBaseURL,
                session: URLSession = PlexURLSession.ephemeral) {
        self.baseURL = baseURL
        self.identity = identity
        self.session = session
    }

    /// `GET /library/search` — one flattened, deduplicated list of movie/show
    /// catalog hits in provider order. No pagination exists: `limit` is the
    /// whole answer (the provider floors it at 10).
    public func search(token: String,
                       query: String,
                       limit: Int = 30,
                       types: String = "movies,tv",
                       providers: String = "discover,PLEXAVOD") async throws -> [Result] {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("library/search"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "searchTypes", value: types),
            URLQueryItem(name: "searchProviders", value: providers),
            URLQueryItem(name: "limit", value: "\(max(1, limit))"),
        ]
        guard let url = components.url else {
            throw PlexAPIError.invalidResponse("discover search URL")
        }
        let data = try await request(url, token: token, label: "discover search")
        return try Self.parseSearch(data)
    }

    /// Flattens `SearchResults[].SearchResult[]` into movie/show `Result`s,
    /// deduplicated by ratingKey in provider order (first occurrence wins).
    /// Non-movie/show entries (people, etc.) are dropped.
    public static func parseSearch(_ data: Data) throws -> [Result] {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PlexAPIError.decoding("discover search response is not JSON")
        }
        guard let object = root as? [String: Any],
              let container = object["MediaContainer"] as? [String: Any] else {
            throw PlexAPIError.decoding("discover search response missing MediaContainer")
        }
        let groups = container["SearchResults"] as? [[String: Any]] ?? []
        var results: [Result] = []
        var seen = Set<String>()
        for group in groups {
            let groupID = (group["id"] as? String) ?? ""
            let entries = group["SearchResult"] as? [[String: Any]] ?? []
            for entry in entries {
                guard let raw = entry["Metadata"] as? [String: Any] else { continue }
                let itemData = try cleanedItemData(raw)
                let item = try PlexJSON.decode(PlexMetadata.self, from: itemData)
                guard item.type == "movie" || item.type == "show" else { continue }
                guard seen.insert(item.ratingKey).inserted else { continue }
                let score = (entry["score"] as? NSNumber)?.doubleValue
                results.append(Result(item: item, groupID: groupID, score: score))
            }
        }
        return results
    }

    /// Provider-shape repairs before decoding `PlexMetadata` (same precedent
    /// as the watchlist client's `Media` strip):
    /// - `Media[]` never appears in live search results; strip defensively —
    ///   its `Part.id` is a String and would break the PMS Int model.
    /// - Discover tag arrays (`Genre` live; the rest defensively) carry
    ///   hex-STRING ids while `PlexTag.id` is the PMS Int shape, so drop the
    ///   id — `tag`/`filter` decode normally and the id is never displayed.
    private static func cleanedItemData(_ raw: [String: Any]) throws -> Data {
        var cleaned = raw
        cleaned.removeValue(forKey: "Media")
        for tagKey in ["Genre", "Country", "Director", "Writer", "Role"] {
            guard let tags = cleaned[tagKey] as? [[String: Any]] else { continue }
            cleaned[tagKey] = tags.map { tag in
                var copy = tag
                copy.removeValue(forKey: "id")
                return copy
            }
        }
        do {
            return try JSONSerialization.data(withJSONObject: cleaned)
        } catch {
            throw PlexAPIError.decoding("discover search item encode failed")
        }
    }

    private func request(_ url: URL, token: String, label: String) async throws -> Data {
        var request = URLRequest(url: url)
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