import Foundation

/// Plex account watchlist client. The watchlist is an account-scoped Plex
/// Discover list (one per Plex Home profile), not a PMS library endpoint.
/// Live-verified 2026-12-28 against `discover.provider.plex.tv`:
/// - `GET  /library/sections/watchlist/all` with `X-Plex-Container-Start` /
///   `X-Plex-Container-Size` pages `MediaContainer.Metadata[]` + `totalSize`
/// - `PUT  /actions/addToWatchlist?ratingKey=<discoverKey>`
/// - `PUT  /actions/removeFromWatchlist?ratingKey=<discoverKey>`
/// The `ratingKey` is the Discover key (the last path segment of the item's
/// `plex://movie/...` / `plex://show/...` GUID), never a server ratingKey.
///
/// Tokens ride only in the `X-Plex-Token` header (never in URLs/logs). Use the
/// active profile's plex.tv account token — the admin JWT or a switched Home
/// profile token from `/api/home/users/{id}/switch`.
public struct PlexWatchlistClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://discover.provider.plex.tv")!

    private let baseURL: URL
    private let identity: PlexIdentity
    private let session: URLSession

    public init(identity: PlexIdentity,
                baseURL: URL = PlexWatchlistClient.defaultBaseURL,
                session: URLSession = PlexURLSession.ephemeral) {
        self.baseURL = baseURL
        self.identity = identity
        self.session = session
    }

    /// `GET /library/sections/watchlist/all` — one explicit page plus the
    /// container total. Start/Size must both be supplied.
    public func page(token: String, start: Int = 0, size: Int = 100)
        async throws -> (items: [PlexMetadata], totalSize: Int) {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("library/sections/watchlist/all"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "includeCollections", value: "1"),
            URLQueryItem(name: "includeExternalMedia", value: "1"),
            URLQueryItem(name: "includeGuids", value: "1"),
            URLQueryItem(name: "X-Plex-Container-Start", value: "\(max(0, start))"),
            URLQueryItem(name: "X-Plex-Container-Size", value: "\(max(1, size))"),
        ]
        guard let url = components.url else {
            throw PlexAPIError.invalidResponse("watchlist URL")
        }
        let data = try await request(url, method: "GET", token: token, label: "watchlist")
        // Provider metadata carries a Media[] tree whose Part.id is a String
        // (the PMS decoder expects Int), so strip nested Media before decoding
        // the lightweight item fields we use for the grid.
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw PlexAPIError.decoding("watchlist response is not JSON")
        }
        guard let object = root as? [String: Any],
              let container = object["MediaContainer"] as? [String: Any] else {
            throw PlexAPIError.decoding("watchlist response missing MediaContainer")
        }
        let rawItems = container["Metadata"] as? [[String: Any]] ?? []
        let items: [PlexMetadata] = try rawItems.map { raw in
            var cleaned = raw
            cleaned.removeValue(forKey: "Media")
            let itemData: Data
            do {
                itemData = try JSONSerialization.data(withJSONObject: cleaned)
            } catch {
                throw PlexAPIError.decoding("watchlist item encode failed")
            }
            return try PlexJSON.decode(PlexMetadata.self, from: itemData)
        }
        let total = (container["totalSize"] as? NSNumber)?.intValue ?? (start + items.count)
        return (items, total)
    }

    /// Fetches every watchlist page. Handles empty pages, totalSize = 0, and
    /// servers that clamp the requested page size.
    public func all(token: String, pageSize: Int = 100) async throws -> [PlexMetadata] {
        let size = max(1, pageSize)
        var result: [PlexMetadata] = []
        var seen = Set<String>()
        var start = 0
        while true {
            let (items, total) = try await page(token: token, start: start, size: size)
            if items.isEmpty { break }
            let fresh = items.filter { seen.insert($0.ratingKey).inserted }
            // A server that ignores X-Plex-Container-Start repeats the first
            // page; stop as soon as a page adds no new items.
            if fresh.isEmpty { break }
            result.append(contentsOf: fresh)
            start += items.count
            if start >= total { break }
        }
        return result
    }

    /// `PUT /actions/addToWatchlist?ratingKey=<discoverKey>`.
    public func add(token: String, ratingKey: String) async throws {
        try await mutate(token: token, ratingKey: ratingKey, action: "addToWatchlist")
    }

    /// `PUT /actions/removeFromWatchlist?ratingKey=<discoverKey>`.
    public func remove(token: String, ratingKey: String) async throws {
        try await mutate(token: token, ratingKey: ratingKey, action: "removeFromWatchlist")
    }

    private func mutate(token: String, ratingKey: String, action: String) async throws {
        var components = URLComponents(
            url: baseURL.appendingPathComponent("actions/\(action)"),
            resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "ratingKey", value: ratingKey)]
        guard let url = components.url else {
            throw PlexAPIError.invalidResponse("watchlist mutation URL")
        }
        _ = try await request(url, method: "PUT", token: token, label: "watchlist \(action)")
    }

    private func request(_ url: URL, method: String, token: String, label: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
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

    /// Discover ratingKey for a server item: the last path component of its
    /// `plex://movie/<key>` or `plex://show/<key>` GUID. Never derive this
    /// from a PMS numeric ratingKey.
    public static func discoverKey(for item: PlexMetadata) -> String? {
        discoverKey(fromGUID: item.guid)
    }

    public static func discoverKey(fromGUID guid: String?) -> String? {
        guard let guid else { return nil }
        let trimmed = guid.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only movie/show GUIDs map to watchlist items; episode/season GUIDs
        // on child cards must never be sent to the watchlist actions.
        guard trimmed.hasPrefix("plex://movie/") || trimmed.hasPrefix("plex://show/"),
              let last = trimmed.split(separator: "/").last,
              !last.isEmpty else { return nil }
        return String(last)
    }
}
