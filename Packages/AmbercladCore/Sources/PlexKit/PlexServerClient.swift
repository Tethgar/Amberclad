import Foundation

/// Typed client for one Plex Media Server connection (PLAN.md §3.1 PlexKit).
/// Immutable per (baseURL, token); `AppState` rebuilds it when failing over
/// between the server's candidate connections.
public struct PlexServerClient: Sendable {
    public let baseURL: URL
    public let token: String
    let identity: PlexIdentity
    let session: URLSession
    let timeoutInterval: TimeInterval

    public init(baseURL: URL, token: String, identity: PlexIdentity, session: URLSession = PlexURLSession.ephemeral,
                timeoutInterval: TimeInterval = 30) {
        self.baseURL = baseURL
        self.token = token
        self.identity = identity
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    // MARK: - Request plumbing

    /// Internal HTTP plumbing shared with the playback/decision/timeline
    /// request builders in this module (PlexPlaybackRequests, PlexTimeline).
    /// Always header-only for credentials: the token is set once via
    /// `identity.headers(token:)` and never appended to the URL query.
    func request(_ components: URLComponents, method: String = "GET",
                 body: Data? = nil, extraHeaders: [String: String] = [:],
                 timeoutInterval: TimeInterval? = nil) async throws -> Data {
        guard let url = components.url else {
            throw PlexAPIError.invalidResponse("could not build URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutInterval ?? self.timeoutInterval
        request.httpBody = body
        for (key, value) in identity.headers(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        for (key, value) in extraHeaders {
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
            throw PlexAPIError.invalidResponse("server")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return data
    }

    /// Lightweight liveness probe (GET /identity) used to pick a working
    /// connection at server selection (PLAN.md §3.1 failover).
    public func probe() async throws {
        _ = try await request(components("/identity"))
    }

    /// Builds URLComponents from a path with query items. The bearer token is
    /// **never** placed in the query: every request carries it in the
    /// `X-Plex-Token` header through `identity.headers(token:)`, so it cannot
    /// leak into URLs, caches, logs, or diagnostics.
    func components(_ path: String, _ query: [(String, String?)] = []) -> URLComponents {
        var result = URLComponents()
        result.scheme = baseURL.scheme
        result.host = baseURL.host
        result.port = baseURL.port
        // Normalize at the join boundary. A base ending in `/` plus a path
        // beginning in `/` must not produce `//identity` or similar routes.
        var basePath = baseURL.path
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        var requestPath = path
        while requestPath.hasPrefix("/") { requestPath.removeFirst() }
        result.path = basePath + (requestPath.isEmpty ? "/" : "/" + requestPath)
        var items: [URLQueryItem] = []
        for (name, value) in query {
            if let value, !value.isEmpty {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        if !items.isEmpty {
            result.queryItems = items
        }
        return result
    }

    /// Absolute URL for a server-relative path with query items, guaranteed
    /// free of any credential in the query. Returns nil when components
    /// cannot form a valid URL.
    public func rawURL(path: String, query: [(String, String?)] = []) -> URL? {
        components(path, query).url
    }

    // MARK: - Library structure

    /// `GET /library/sections` — video libraries only (PLAN.md §2.3 sidebar).
    public func sections() async throws -> [PlexSection] {
        let data = try await request(components("/library/sections"))
        let response = try PlexJSON.decode(PlexSectionsResponse.self, from: data)
        return PlexSection.videoLibraries(from: response.container.directories ?? [])
    }

    /// Probe-verified list projection (2026-12-30, AmberProbe `projection`
    /// subcommand against the test PMS): dropping the Media/Part/Stream trees
    /// and the unused detail fields cuts list payloads to ~52% of baseline
    /// while every grid field (thumb/ratingKey/title/type/year/duration/
    /// contentRating/ratings/viewCount) and the lowercase `guid` attribute
    /// survive. Only list/browse endpoints project — Detail, search, children
    /// and playback re-resolve full items unprojected (`item`/`fullItem`).
    static let listProjection: [(String, String?)] = [
        ("excludeElements", "Media,Genre,Country,Director,Writer,Producer,Role"),
        ("excludeFields", "summary,tagline"),
    ]

    /// `GET /hubs/promoted?count=12` — Home shelves (verified live).
    public func promotedHubs(count: Int = 12) async throws -> [PlexHubItem] {
        var query: [(String, String?)] = [("count", "\(count)")]
        query.append(contentsOf: Self.listProjection)
        let data = try await request(components("/hubs/promoted", query))
        let response = try PlexJSON.decode(PlexHubResponse.self, from: data)
        return (response.container.hubs ?? []).filter { !($0.items ?? []).isEmpty }
    }

    /// `GET /hubs/continueWatching/items` — partially watched items with full
    /// `Media[].Part[]` embedded (verified live, Phase 0a).
    public func continueWatchingItems(start: Int = 0, size: Int = 20) async throws -> [PlexMetadata] {
        let data = try await request(components("/hubs/continueWatching/items", [
            ("X-Plex-Container-Start", "\(start)"),
            ("X-Plex-Container-Size", "\(size)"),
        ]))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return response.container.metadata ?? []
    }

    /// `GET /hubs/sections/{id}?count=12` — per-library recommended hubs.
    public func sectionHubs(sectionID: Int, count: Int = 12) async throws -> [PlexHubItem] {
        let data = try await request(components("/hubs/sections/\(sectionID)", [("count", "\(count)")]))
        let response = try PlexJSON.decode(PlexHubResponse.self, from: data)
        return (response.container.hubs ?? []).filter { !($0.items ?? []).isEmpty }
    }

    // MARK: - Browsing

    public enum LibrarySort: String, Sendable, CaseIterable, Identifiable {
        case title = "titleSort:asc"
        case yearAdded = "originallyAvailableAt:desc"
        case dateAdded = "addedAt:desc"
        case lastViewed = "lastViewedAt:desc"
        case rating = "rating:desc"

        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .title: return "Title"
            case .yearAdded: return "Year"
            case .dateAdded: return "Date Added"
            case .lastViewed: return "Recently Viewed"
            case .rating: return "Rating"
            }
        }
    }

    public enum LibraryFilter: String, Sendable, CaseIterable, Identifiable {
        case all
        case unwatched

        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .all: return "All"
            case .unwatched: return "Unwatched"
            }
        }

        /// Query parameter for a section type ("movie"/"show"/…); the shows
        /// section filters on unwatched *leaves* (PLAN.md §2.3 Library).
        func queryValue(forSectionType sectionType: String?) -> (String, String)? {
            switch self {
            case .all: return nil
            case .unwatched:
                if sectionType == "show" { return ("unwatchedLeaves", "1") }
                return ("unwatched", "1")
            }
        }
    }

    /// `GET /library/sections/{id}/all` with container paging. Paging requires
    /// **both** Start and Size (Size alone is silently ignored — PLAN.md §2.3).
    public func sectionItems(sectionID: Int, start: Int, size: Int,
                             sort: LibrarySort = .title,
                             filter: LibraryFilter = .all,
                             sectionType: String? = nil,
                             extraQuery: [(String, String)] = []) async throws -> (items: [PlexMetadata], totalSize: Int) {
        var query: [(String, String?)] = [
            ("X-Plex-Container-Start", "\(start)"),
            ("X-Plex-Container-Size", "\(size)"),
            ("sort", sort.rawValue),
        ]
        if let (name, value) = filter.queryValue(forSectionType: sectionType) {
            query.append((name, value))
        }
        // Step 3 (2026-12-31): server-driven filter selections and the
        // duplicates toggle compose in PlexLibraryFilterSupport; appended
        // as-is (token stays header-only, URLComponents encodes values).
        for (name, value) in extraQuery {
            query.append((name, value))
        }
        // Perf option 3 (2026-12-30): grid pages never need Media/summary/
        // genre payloads; Detail and playback re-resolve full items.
        query.append(contentsOf: Self.listProjection)
        let data = try await request(components("/library/sections/\(sectionID)/all", query))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return (response.container.metadata ?? [], response.container.totalSize ?? 0)
    }

    /// Loads a GUID → server ratingKey index across every movie/show
    /// library. Watchlist metadata lives on Plex's Discover host with
    /// `plex://...` GUID keys, so this index is how watchlist entries map to
    /// playable server items on the active server.
    ///
    /// `maxConcurrentSections` > 1 scans libraries in bounded parallel
    /// windows (2026-12-30 perf option 2); each library's page walk stays
    /// sequential and exact, and per-library results merge in library order
    /// so a duplicate GUID resolves identically to the sequential scan. The
    /// default keeps the exact sequential request order.
    public func libraryGuidIndex(pageSize: Int = 200,
                                 maxConcurrentSections: Int = 1) async throws -> [String: String] {
        let size = max(1, pageSize)
        let allSections = try await sections()
        // (libraryOrder, sectionID, type) — order drives the deterministic merge.
        let eligible: [(order: Int, sectionID: Int, type: String)] =
            allSections.enumerated().compactMap { order, section in
                guard let sectionID = section.sectionID,
                      let type = section.type, type == "movie" || type == "show" else { return nil }
                return (order, sectionID, type)
            }
        var index: [String: String] = [:]
        let concurrency = max(1, maxConcurrentSections)
        if concurrency == 1 {
            for library in eligible {
                let partial = try await scanSectionGuids(library.sectionID, type: library.type, size: size)
                for (guid, ratingKey) in partial { index[guid] = ratingKey }
            }
            return index
        }
        var offset = 0
        while offset < eligible.count {
            let upper = min(offset + concurrency, eligible.count)
            let window = Array(eligible[offset..<upper])
            offset = upper
            let scans: [(Int, [String: String])] =
                try await withThrowingTaskGroup(of: (Int, [String: String]).self) { group in
                    for library in window {
                        group.addTask {
                            let partial = try await self.scanSectionGuids(library.sectionID,
                                                                          type: library.type,
                                                                          size: size)
                            return (library.order, partial)
                        }
                    }
                    var collected: [(Int, [String: String])] = []
                    for try await pair in group { collected.append(pair) }
                    return collected.sorted { $0.0 < $1.0 }
                }
            for (_, partial) in scans {
                for (guid, ratingKey) in partial { index[guid] = ratingKey }
            }
        }
        return index
    }

    /// One library's GUID walk: sequential pages with the exact clamp/repeat
    /// guards the sequential index scan has always used.
    private func scanSectionGuids(_ sectionID: Int, type: String, size: Int) async throws -> [String: String] {
        var index: [String: String] = [:]
        var start = 0
        while true {
            let (items, totalSize) = try await sectionItems(
                sectionID: sectionID, start: start, size: size, sectionType: type)
            for item in items {
                if let guid = item.guid, !guid.isEmpty {
                    index[guid] = item.ratingKey
                }
            }
            if items.isEmpty { break }
            start += items.count
            if totalSize > 0 ? start >= totalSize : items.count < size { break }
        }
        return index
    }

    /// `GET /library/metadata/{ratingKey}` — full item incl. `Media[].Part[]`.
    /// Part keys carry analysis stamps; always re-resolve by ratingKey before
    /// using them (PLAN.md §6.2).
    public func item(ratingKey: String) async throws -> PlexMetadata {
        let data = try await request(components("/library/metadata/\(ratingKey)"))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        guard let metadata = response.container.metadata?.first else {
            throw PlexAPIError.decoding("item \(ratingKey) returned no metadata")
        }
        return metadata
    }

    /// `GET /library/metadata/{ratingKey}` with a marker/chapter include.
    /// Fresh analysis stamps (no `skipRefresh`) so part keys are current.
    public func fullItem(ratingKey: String) async throws -> PlexMetadata {
        let data = try await request(components("/library/metadata/\(ratingKey)", [
            ("includeMarkers", "1"),
            ("includeChapters", "1"),
        ]))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        guard let metadata = response.container.metadata?.first else {
            throw PlexAPIError.decoding("item \(ratingKey) returned no metadata")
        }
        return metadata
    }

    /// `GET /library/people/{tagKey}/media` — the LOCAL filmography for one
    /// person across every section in a single cross-section request
    /// (person-page increment 2026-12-31; wire truth `docs/person-page/`).
    /// Full metadata rows decode through the standard model; people arrays
    /// arrive trimmed to bare `{tag}` samples, and rows carry their own
    /// `plex://` guids so badge joins use the row guid tail. The hex
    /// `tagKey` is the navigation identity (numeric person ids are
    /// role-specific).
    public func personMedia(tagKey: String) async throws -> [PlexMetadata] {
        let data = try await request(components("/library/people/\(tagKey)/media"))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return response.container.metadata ?? []
    }

    /// `GET /library/metadata/{ratingKey}?skipRefresh=1` — cheap watch-state
    /// read used by the sync engine's reconcile/settle refetch (PLAN.md
    /// Appendix C.2/C.3). Header-only credentials through `components`; the
    /// token never enters the URL. No tokens are logged here.
    public func watchStateItem(ratingKey: String) async throws -> PlexMetadata {
        let data = try await request(components("/library/metadata/\(ratingKey)", [
            ("skipRefresh", "1"),
        ]))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        guard let metadata = response.container.metadata?.first else {
            throw PlexAPIError.decoding("item \(ratingKey) returned no metadata")
        }
        return metadata
    }

    /// Playback source for an original part: the part URL resolves against
    /// the server base, with identity headers + `X-Plex-Token` and
    /// `Accept: */*` for AetherEngine's ranged ingestion. Never a query token.
    public func playbackRequest(forPartKey partKey: String) -> PlexPlaybackSource {
        let url: URL
        if let absolute = URL(string: partKey), absolute.scheme != nil {
            url = absolute
        } else if let resolved = rawURL(path: partKey.hasPrefix("/") ? partKey : "/" + partKey) {
            url = resolved
        } else {
            url = baseURL.appendingPathComponent(partKey)
        }
        var headers = identity.headers(token: token)
        headers["Accept"] = "*/*"
        return PlexPlaybackSource(url: url, headers: headers)
    }

    /// `GET /library/metadata/{ratingKey}/children` — seasons for a show,
    /// episodes for a season (plus an "All episodes" `Directory` entry).
    public func children(ratingKey: String) async throws -> (items: [PlexMetadata], directories: [PlexDirectoryEntry]) {
        let data = try await request(components("/library/metadata/\(ratingKey)/children", [
            ("X-Plex-Container-Start", "0"),
            ("X-Plex-Container-Size", "200"),
        ]))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return (response.container.metadata ?? [], response.container.directory ?? [])
    }

    /// `GET /hubs/search?query=…` answers with `MediaContainer.Hub[]` (type
    /// hubs whose `Metadata` carries titles; people/collections arrive in each
    /// hub's `Directory[]`) — live-captured 2026-12-25 into
    /// `docs/phase-0/fixtures/search-hubs.json`. Flattens title hubs in
    /// movie → show → episode order; people hubs are P1.
    public static func parseSearch(_ data: Data) throws -> [PlexMetadata] {
        let response = try PlexJSON.decode(PlexHubResponse.self, from: data)
        let hubs = response.container.hubs ?? []
        let orderedTypes = ["movie", "show", "episode"]
        var result: [PlexMetadata] = []
        for type in orderedTypes {
            for hub in hubs where hub.type == type {
                result.append(contentsOf: hub.items ?? [])
            }
        }
        for hub in hubs where !orderedTypes.contains(hub.type ?? "") {
            result.append(contentsOf: hub.items ?? [])
        }
        return result
    }

    public func search(query: String, limit: Int = 40) async throws -> [PlexMetadata] {
        let data = try await request(components("/hubs/search", [
            ("query", query),
            ("limit", "\(limit)"),
            ("includeCollections", "1"),
        ]))
        return try Self.parseSearch(data)
    }

    // MARK: - Watch state (semantics frozen in PLAN.md §6.2/C.4/D)

    /// `PUT /:/scrobble` / `PUT /:/unscrobble` (live-verified 2026-12-24,
    /// PLAN §6.2 / Appendix D.5): `identifier` is the library plugin constant
    /// and `key` is the **ratingKey** — not a part key. Scrobble sets watched,
    /// restamps `lastViewedAt` and clears `viewOffset`; unscrobble clears
    /// `viewCount` and `lastViewedAt`. Both answer HTTP 200 empty.
    func watchStateComponents(_ watched: Bool, ratingKey: String) -> URLComponents {
        components(watched ? "/:/scrobble" : "/:/unscrobble", [
            ("identifier", "com.plexapp.plugins.library"),
            ("key", ratingKey),
        ])
    }

    public func setWatched(ratingKey: String, watched: Bool) async throws {
        _ = try await request(watchStateComponents(watched, ratingKey: ratingKey), method: "PUT")
    }
}