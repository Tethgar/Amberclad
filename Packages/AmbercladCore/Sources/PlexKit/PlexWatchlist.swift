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
        // Single-pass decode (2026-12-30 perf option 6): the provider's
        // String-shaped `Media[].Part.id`/`Media.id` and hex-string tag ids
        // are tolerated by the flexible model decoders, so the old
        // JSONSerialization → strip-Media → re-encode repair pass is gone.
        let decoded = try PlexJSON.decode(PageEnvelope.self, from: data)
        let items = decoded.container.metadata ?? []
        let total = decoded.container.totalSize ?? (start + items.count)
        return (items, total)
    }

    /// Wire envelope for `GET /library/sections/watchlist/all`.
    private struct PageEnvelope: Decodable {
        var container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }

        struct Container: Decodable {
            var totalSize: Int?
            var metadata: [PlexMetadata]?
            enum CodingKeys: String, CodingKey {
                case totalSize
                case metadata = "Metadata"
            }
        }
    }

    /// Fetches every watchlist page. Handles empty pages, totalSize = 0, and
    /// servers that clamp the requested page size. The walk total is the
    /// first page's `totalSize` snapshot — a mid-walk total change or
    /// omission does not redirect paging.
    ///
    /// 2026-12-30 perf option 2: once the first page confirms the server
    /// honors the requested page size, the remaining pages are fetched in
    /// bounded parallel windows (default 4 — user-approved range 3–4) and
    /// reassembled in provider order; a short/clamped page falls back to the
    /// exact sequential walk. Duplicate ratingKeys are dropped everywhere
    /// (first occurrence wins), and a window that adds no new items stops
    /// the walk (a server that ignores X-Plex-Container-Start repeats the
    /// first page).
    public func all(token: String, pageSize: Int = 100,
                    maxConcurrentPages: Int = 4) async throws -> [PlexMetadata] {
        let size = max(1, pageSize)
        var result: [PlexMetadata] = []
        var seen = Set<String>()
        let firstPage = try await page(token: token, start: 0, size: size)
        guard !firstPage.items.isEmpty else { return [] }
        let firstFresh = firstPage.items.filter { seen.insert($0.ratingKey).inserted }
        guard !firstFresh.isEmpty else { return [] }
        result = firstFresh
        let total = firstPage.totalSize
        var nextStart = firstPage.items.count
        guard nextStart < total else { return result }

        if firstPage.items.count < size {
            // Clamped or short page: the server's real page size is unknown,
            // so keep the exact sequential advance (start += items.count).
            while nextStart < total {
                let (items, _) = try await page(token: token, start: nextStart, size: size)
                if items.isEmpty { break }
                let fresh = items.filter { seen.insert($0.ratingKey).inserted }
                if fresh.isEmpty { break }
                result.append(contentsOf: fresh)
                nextStart += items.count
            }
            return result
        }

        let concurrency = max(1, maxConcurrentPages)
        while nextStart < total {
            var window: [Int] = []
            while window.count < concurrency, nextStart < total {
                window.append(nextStart)
                nextStart += size
            }
            let pages: [(Int, [PlexMetadata])] = try await withThrowingTaskGroup(
                of: (Int, [PlexMetadata]).self) { group in
                for start in window {
                    group.addTask {
                        let (items, _) = try await self.page(token: token, start: start, size: size)
                        return (start, items)
                    }
                }
                var collected: [(Int, [PlexMetadata])] = []
                for try await pair in group { collected.append(pair) }
                return collected.sorted { $0.0 < $1.0 }
            }
            var windowFresh = 0
            for (_, items) in pages {
                let fresh = items.filter { seen.insert($0.ratingKey).inserted }
                windowFresh += fresh.count
                result.append(contentsOf: fresh)
            }
            if windowFresh == 0 { break }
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
