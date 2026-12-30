import XCTest
@testable import PlexKit

final class PlexWatchlistTests: XCTestCase {
    private var session: URLSession!
    private let identity = PlexIdentity(
        clientIdentifier: "test-client", productName: "Amberclad", productVersion: "0.1.4",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple")

    override func setUp() {
        super.setUp()
        StubURLProtocol.box.reset()
        PagedURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    private func client() -> PlexWatchlistClient {
        PlexWatchlistClient(identity: identity,
                            baseURL: URL(string: "https://discover.provider.test")!,
                            session: session)
    }

    private func fixtureData() throws -> Data {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("docs/watchlist/fixtures/watchlist-page.json"))
    }

    func testPageSendsDiscoverQueryAndTokenHeaderOnly() async throws {
        StubURLProtocol.box.defaultResponse = (200, try fixtureData())
        let result = try await client().page(token: "profile-token", start: 0, size: 2)
        XCTAssertEqual(result.totalSize, 2)
        XCTAssertEqual(result.items.map(\.ratingKey), [
            "000000000000000000000001", "000000000000000000000002",
        ])
        XCTAssertEqual(result.items[0].guid, "plex://movie/000000000000000000000001")
        XCTAssertEqual(result.items[0].thumb, "https://metadata-static.plex.tv/sample/movie-poster.jpg")
        XCTAssertEqual(result.items[1].type, "show")

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "discover.provider.test")
        XCTAssertEqual(request.url?.path, "/library/sections/watchlist/all")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), "profile-token")
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") }), [
            "includeCollections": "1",
            "includeExternalMedia": "1",
            "includeGuids": "1",
            "X-Plex-Container-Start": "0",
            "X-Plex-Container-Size": "2",
        ])
        XCTAssertFalse(request.url?.absoluteString.contains("profile-token") ?? true)
    }

    func testAllPagesUntilTotalAndHandlesEmptyPages() async throws {
        let first = Data("""
        {"MediaContainer":{"totalSize":3,"size":2,"Metadata":[
          {"ratingKey":"a","guid":"plex://movie/a","type":"movie"},
          {"ratingKey":"b","guid":"plex://movie/b","type":"movie"}]}}
        """.utf8)
        let second = Data("""
        {"MediaContainer":{"totalSize":3,"size":1,"Metadata":[
          {"ratingKey":"c","guid":"plex://show/c","type":"show"}]}}
        """.utf8)
        let firstCopy = first
        let secondCopy = second
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SequenceURLProtocol.self]
        SequenceURLProtocol.responses = [(200, firstCopy), (200, secondCopy)]
        let seqSession = URLSession(configuration: configuration)
        defer { seqSession.invalidateAndCancel() }
        let seqClient = PlexWatchlistClient(identity: identity,
                                            baseURL: URL(string: "https://discover.provider.test")!,
                                            session: seqSession)
        let items = try await seqClient.all(token: "t", pageSize: 2)
        XCTAssertEqual(items.map(\.ratingKey), ["a", "b", "c"])
        XCTAssertEqual(SequenceURLProtocol.requests.count, 2)
    }

    func testEmptyWatchlistReturnsNoItems() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"totalSize":0,"size":0}}"#.utf8))
        let items = try await client().all(token: "t")
        XCTAssertTrue(items.isEmpty)
    }

    func testAddAndRemoveUsePUTDiscoverActions() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"size":0}}"#.utf8))
        try await client().add(token: "profile-token", ratingKey: "000000000000000000000001")
        try await client().remove(token: "profile-token", ratingKey: "000000000000000000000001")
        let requests = StubURLProtocol.box.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].httpMethod, "PUT")
        XCTAssertEqual(requests[0].url?.path, "/actions/addToWatchlist")
        XCTAssertEqual(requests[0].url?.query, "ratingKey=000000000000000000000001")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-Plex-Token"), "profile-token")
        XCTAssertEqual(requests[1].httpMethod, "PUT")
        XCTAssertEqual(requests[1].url?.path, "/actions/removeFromWatchlist")
        XCTAssertEqual(requests[1].url?.query, "ratingKey=000000000000000000000001")
    }

    func testHTTPFailureThrows() async {
        StubURLProtocol.box.defaultResponse = (500, Data(#"{"Error":{"error":"boom"}}"#.utf8))
        do {
            try await client().add(token: "t", ratingKey: "x")
            XCTFail("expected error")
        } catch let error as PlexAPIError {
            if case .http(let status, _) = error { XCTAssertEqual(status, 500) }
            else { XCTFail("expected http error, got \(error)") }
        } catch { XCTFail("unexpected error \(error)") }
    }

    func testUnauthorizedMapsToTokenExpired() async {
        StubURLProtocol.box.defaultResponse = (401, Data(#"{"Error":{"error":"Unauthorized"}}"#.utf8))
        do {
            try await client().add(token: "expired", ratingKey: "x")
            XCTFail("expected error")
        } catch let error as PlexAPIError {
            XCTAssertEqual(error, .tokenExpired)
        } catch { XCTFail("unexpected error \(error)") }
    }

    func testAllStopsWhenServerRepeatsFirstPage() async throws {
        let page = Data("""
        {"MediaContainer":{"totalSize":3,"size":2,"Metadata":[
          {"ratingKey":"a","guid":"plex://movie/a","type":"movie"},
          {"ratingKey":"b","guid":"plex://movie/b","type":"movie"}]}}
        """.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SequenceURLProtocol.self]
        SequenceURLProtocol.requests = []
        SequenceURLProtocol.responses = [(200, page), (200, page)]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = PlexWatchlistClient(identity: identity,
                                         baseURL: URL(string: "https://discover.provider.test")!,
                                         session: session)
        let items = try await client.all(token: "t", pageSize: 2)
        XCTAssertEqual(items.map(\.ratingKey), ["a", "b"])
        XCTAssertEqual(SequenceURLProtocol.requests.count, 2)
    }

    // MARK: - Perf options 2/3 (2026-12-30): parallel paging, list projection

    private func pagedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PagedURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func pagedClient(_ session: URLSession) -> PlexWatchlistClient {
        PlexWatchlistClient(identity: identity,
                            baseURL: URL(string: "https://discover.provider.test")!,
                            session: session)
    }

    private static func containerStart(_ request: URLRequest) -> Int? {
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        return Int(items.first { $0.name == "X-Plex-Container-Start" }?.value ?? "")
    }

    private static func watchlistPage(start: Int, count: Int, total: Int) -> Data {
        let metadata = (start..<start + count).map { index in
            #"{"ratingKey":"k\#(index)","guid":"plex://movie/k\#(index)","type":"movie","title":"Item \#(index)"}"#
        }.joined(separator: ",")
        return Data(#"{"MediaContainer":{"totalSize":\#(total),"size":\#(count),"Metadata":[\#(metadata)]}}"#.utf8)
    }

    func testAllFetchesRemainingPagesInParallelWindowsInProviderOrder() async throws {
        // totalSize 550, pageSize 100 → page 0 sequential, then windows of 4
        // ([100,200,300,400], [500]). The handler keys off the start
        // parameter, so task completion order cannot corrupt the result.
        PagedURLProtocol.handler = { request in
            let start = Self.containerStart(request) ?? 0
            guard start < 550 else {
                return (200, Data(#"{"MediaContainer":{"totalSize":550,"size":0}}"#.utf8))
            }
            return (200, Self.watchlistPage(start: start, count: min(100, 550 - start), total: 550))
        }
        let session = pagedSession()
        defer { session.invalidateAndCancel() }
        let items = try await pagedClient(session).all(token: "t", pageSize: 100)
        XCTAssertEqual(items.count, 550)
        XCTAssertEqual(items.map(\.ratingKey), (0..<550).map { "k\($0)" })
        let starts = Set(PagedURLProtocol.requests.compactMap { Self.containerStart($0) })
        XCTAssertEqual(starts, Set([0, 100, 200, 300, 400, 500]))
    }

    func testAllFallsBackToSequentialWalkWhenServerClampsPageSize() async throws {
        // The server returns 25 items for any size-100 request: the parallel
        // path must not assume uniform pages, so `all` keeps the exact
        // sequential advance (start += items.count).
        PagedURLProtocol.handler = { request in
            let start = Self.containerStart(request) ?? 0
            guard start < 60 else {
                return (200, Data(#"{"MediaContainer":{"totalSize":60,"size":0}}"#.utf8))
            }
            return (200, Self.watchlistPage(start: start, count: min(25, 60 - start), total: 60))
        }
        let session = pagedSession()
        defer { session.invalidateAndCancel() }
        let items = try await pagedClient(session).all(token: "t", pageSize: 100)
        XCTAssertEqual(items.count, 60)
        XCTAssertEqual(items.map(\.ratingKey), (0..<60).map { "k\($0)" })
        let starts = Set(PagedURLProtocol.requests.compactMap { Self.containerStart($0) })
        XCTAssertEqual(starts, Set([0, 25, 50]), "sequential advance follows the clamped page size")
    }

    func testSectionItemsAndPromotedHubsSendTheListProjection() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"totalSize":0,"size":0}}"#.utf8))
        let client = PlexServerClient(baseURL: URL(string: "https://server.test:32400")!,
                                      token: "server-token", identity: identity, session: session)
        _ = try await client.sectionItems(sectionID: 1, start: 0, size: 60)
        _ = try await client.promotedHubs()
        XCTAssertEqual(StubURLProtocol.box.requests.count, 2)
        for request in StubURLProtocol.box.requests {
            let query = Dictionary(uniqueKeysWithValues:
                (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                    .map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["excludeElements"], "Media,Genre,Country,Director,Writer,Producer,Role")
            XCTAssertEqual(query["excludeFields"], "summary,tagline")
        }
    }

    func testLibraryGuidIndexParallelSectionsMergeInLibraryOrder() async throws {
        // Three movie/show sections; a GUID present in sections 1 and 3 must
        // resolve to section 3's ratingKey exactly like the sequential scan
        // (later library wins), regardless of task completion order.
        let sections = Data("""
        {"MediaContainer":{"Directory":[
          {"key":"1","type":"movie","title":"Movies"},
          {"key":"2","type":"show","title":"TV Shows"},
          {"key":"3","type":"movie","title":"More Movies"}]}}
        """.utf8)
        PagedURLProtocol.handler = { request in
            guard let url = request.url else { return (500, Data()) }
            if url.path == "/library/sections" { return (200, sections) }
            // /library/sections/{id}/all
            let pathParts = url.path.split(separator: "/")
            guard pathParts.count == 4, let sectionID = Int(pathParts[2]),
                  Self.containerStart(request) == 0 else {
                return (200, Data(#"{"MediaContainer":{"totalSize":0,"size":0}}"#.utf8))
            }
            switch sectionID {
            case 1: return (200, Data("""
                {"MediaContainer":{"totalSize":2,"size":2,"Metadata":[
                  {"ratingKey":"11","guid":"plex://movie/shared","type":"movie"},
                  {"ratingKey":"12","guid":"plex://movie/one","type":"movie"}]}}
                """.utf8))
            case 2: return (200, Data("""
                {"MediaContainer":{"totalSize":1,"size":1,"Metadata":[
                  {"ratingKey":"21","guid":"plex://show/d","type":"show"}]}}
                """.utf8))
            default: return (200, Data("""
                {"MediaContainer":{"totalSize":1,"size":1,"Metadata":[
                  {"ratingKey":"31","guid":"plex://movie/shared","type":"movie"}]}}
                """.utf8))
            }
        }
        let session = pagedSession()
        defer { session.invalidateAndCancel() }
        let client = PlexServerClient(baseURL: URL(string: "https://server.test:32400")!,
                                      token: "server-token", identity: identity, session: session)
        let index = try await client.libraryGuidIndex(pageSize: 200, maxConcurrentSections: 3)
        XCTAssertEqual(index, [
            "plex://movie/shared": "31",
            "plex://movie/one": "12",
            "plex://show/d": "21",
        ])
        XCTAssertEqual(PagedURLProtocol.requests.count, 4)
    }

    func testLibraryGuidIndexPagesMovieAndShowSections() async throws {
        let sections = Data("""
        {"MediaContainer":{"Directory":[
          {"key":"1","type":"movie","title":"Movies"},
          {"key":"2","type":"show","title":"TV Shows"},
          {"key":"3","type":"artist","title":"Music"}]}}
        """.utf8)
        let moviesPage1 = Data("""
        {"MediaContainer":{"totalSize":3,"size":2,"Metadata":[
          {"ratingKey":"11","guid":"plex://movie/a","type":"movie"},
          {"ratingKey":"12","guid":"plex://movie/b","type":"movie"}]}}
        """.utf8)
        let moviesPage2 = Data("""
        {"MediaContainer":{"totalSize":3,"size":1,"Metadata":[
          {"ratingKey":"13","guid":"plex://movie/c","type":"movie"}]}}
        """.utf8)
        let showsPage = Data("""
        {"MediaContainer":{"totalSize":1,"size":1,"Metadata":[
          {"ratingKey":"21","guid":"plex://show/d","type":"show"}]}}
        """.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SequenceURLProtocol.self]
        SequenceURLProtocol.requests = []
        SequenceURLProtocol.responses = [(200, sections), (200, moviesPage1),
                                         (200, moviesPage2), (200, showsPage)]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = PlexServerClient(baseURL: URL(string: "https://server.test:32400")!,
                                      token: "server-token", identity: identity, session: session)
        let index = try await client.libraryGuidIndex(pageSize: 2)
        XCTAssertEqual(index, [
            "plex://movie/a": "11",
            "plex://movie/b": "12",
            "plex://movie/c": "13",
            "plex://show/d": "21",
        ])
        let requests = SequenceURLProtocol.requests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests[0].url?.path, "/library/sections")
        XCTAssertEqual(requests[1].url?.path, "/library/sections/1/all")
        XCTAssertEqual(requests[2].url?.path, "/library/sections/1/all")
        XCTAssertEqual(requests[3].url?.path, "/library/sections/2/all")
        func query(_ request: URLRequest, _ name: String) -> String? {
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == name }?.value
        }
        XCTAssertEqual(query(requests[1], "X-Plex-Container-Start"), "0")
        XCTAssertEqual(query(requests[2], "X-Plex-Container-Start"), "2")
        XCTAssertEqual(query(requests[1], "X-Plex-Container-Size"), "2")
    }

    func testAvailabilityResolvesFreshAndCachedMatches() {
        let index = ["plex://movie/a": "11"]
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/a", serverIndex: index, activeServerID: "s1",
            cachedServerID: "s0", cachedServerRatingKey: "99"),
                       .onServer(ratingKey: "11"))
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/missing", serverIndex: index, activeServerID: "s1",
            cachedServerID: "s1", cachedServerRatingKey: "99"),
                       .notOnServer)
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/a", serverIndex: nil, activeServerID: "s1",
            cachedServerID: "s1", cachedServerRatingKey: "11"),
                       .onServer(ratingKey: "11"))
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/a", serverIndex: nil, activeServerID: "s1",
            cachedServerID: "s1", cachedServerRatingKey: nil),
                       .notOnServer)
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/a", serverIndex: nil, activeServerID: "s1",
            cachedServerID: "s2", cachedServerRatingKey: "11"),
                       .unknown)
        XCTAssertEqual(PlexWatchlistClient.availability(
            guid: "plex://movie/a", serverIndex: nil, activeServerID: nil,
            cachedServerID: nil, cachedServerRatingKey: nil),
                       .unknown)
    }

    func testSortOrdersMatchWatchlistMenu() {
        let first = metadata(ratingKey: "1", title: "Zeta", guid: "plex://movie/1",
                             originallyAvailableAt: "2020-01-01", audienceRating: 7.5,
                             rating: 5, addedAt: 100)
        let second = metadata(ratingKey: "2", title: "alpha", guid: "plex://movie/2",
                              originallyAvailableAt: "2024-01-01", audienceRating: nil,
                              rating: 9, addedAt: 300)
        let third = metadata(ratingKey: "3", title: "Beta", guid: "plex://movie/3",
                             originallyAvailableAt: nil, audienceRating: 9,
                             rating: nil, addedAt: 200)
        let items = [first, second, third]
        func keys(_ sort: PlexWatchlistSort, _ ascending: Bool) -> [String] {
            PlexWatchlistSort.sorted(items, by: sort, ascending: ascending).map(\.ratingKey)
        }
        XCTAssertEqual(keys(.addedAt, false), ["1", "2", "3"])
        XCTAssertEqual(keys(.addedAt, true), ["3", "2", "1"])
        XCTAssertEqual(keys(.title, true), ["2", "3", "1"])
        XCTAssertEqual(keys(.title, false), ["1", "3", "2"])
        XCTAssertEqual(keys(.releaseDate, false), ["2", "1", "3"])
        XCTAssertEqual(keys(.releaseDate, true), ["1", "2", "3"])
        XCTAssertEqual(keys(.audienceRating, false), ["3", "1", "2"])
        XCTAssertEqual(keys(.audienceRating, true), ["1", "3", "2"])
        XCTAssertEqual(keys(.criticRating, false), ["2", "1", "3"])
        XCTAssertEqual(keys(.criticRating, true), ["1", "2", "3"])
        XCTAssertEqual(keys(.availableAt, false), ["2", "3", "1"])
        XCTAssertEqual(keys(.availableAt, true), ["1", "3", "2"])

        // Equal optional values fall through to the title tie-break rather
        // than preserving an arbitrary input order.
        let tiedA = metadata(ratingKey: "a", title: "Zulu", guid: "plex://movie/a",
                             audienceRating: 8, rating: 8)
        let tiedB = metadata(ratingKey: "b", title: "Alpha", guid: "plex://movie/b",
                             audienceRating: 8, rating: 8)
        XCTAssertEqual(PlexWatchlistSort.sorted([tiedA, tiedB], by: .audienceRating,
                                                ascending: false).map(\.ratingKey), ["b", "a"])
        XCTAssertEqual(PlexWatchlistSort.sorted([tiedA, tiedB], by: .criticRating,
                                                ascending: true).map(\.ratingKey), ["b", "a"])
    }

    func testRemoteArtworkPolicyRequiresHTTPS() {
        XCTAssertTrue(PlexArtworkPolicy.isAllowedRemoteURL(
            URL(string: "https://metadata-static.plex.tv/a/poster.jpg")!))
        XCTAssertTrue(PlexArtworkPolicy.isAllowedRemoteURL(
            URL(string: "https://image.tmdb.org/t/p/original/poster.jpg")!))
        XCTAssertFalse(PlexArtworkPolicy.isAllowedRemoteURL(
            URL(string: "http://metadata-static.plex.tv/a/poster.jpg")!))
        XCTAssertFalse(PlexArtworkPolicy.isAllowedRemoteURL(
            URL(string: "file:///tmp/poster.jpg")!))
    }

    func testDiscoverKeyUsesGUIDLastPathSegmentNotServerRatingKey() {
        let movie = PlexMetadata.fixture(ratingKey: "12345", guid: "plex://movie/5d776827880197001ec90904")
        XCTAssertEqual(PlexWatchlistClient.discoverKey(for: movie), "5d776827880197001ec90904")
        let show = PlexMetadata.fixture(ratingKey: "999", guid: "plex://show/abcdef0123456789abcdef01")
        XCTAssertEqual(PlexWatchlistClient.discoverKey(for: show), "abcdef0123456789abcdef01")
        let numeric = PlexMetadata.fixture(ratingKey: "12345", guid: "com.plexapp.agents.imdb://tt123")
        XCTAssertNil(PlexWatchlistClient.discoverKey(for: numeric))
        let episode = PlexMetadata.fixture(ratingKey: "12345", guid: "plex://episode/abcdef0123456789abcdef01")
        XCTAssertNil(PlexWatchlistClient.discoverKey(for: episode))
        let season = PlexMetadata.fixture(ratingKey: "12345", guid: "plex://season/abcdef0123456789abcdef01")
        XCTAssertNil(PlexWatchlistClient.discoverKey(for: season))
        let missing = PlexMetadata.fixture(ratingKey: "12345", guid: nil)
        XCTAssertNil(PlexWatchlistClient.discoverKey(for: missing))
    }
}

/// Sequence responder for pagination tests (StubURLProtocol only returns a
/// single default response).
final class SequenceURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [(Int, Data)] = []
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let (status, body) = Self.responses.isEmpty ? (500, Data()) : Self.responses.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Handler-driven responder for parallel-paging tests: each test supplies a
/// closure keyed off the request URL, so bounded-concurrent fetches are
/// deterministic regardless of task completion order.
final class PagedURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.withLock {
            handler = nil
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body): (Int, Data) = Self.lock.withLock {
            Self.requests.append(request)
            return Self.handler?(request) ?? (200, Data())
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension PlexMetadata {
    static func fixture(ratingKey: String, guid: String?) -> PlexMetadata {
        let json: [String: Any] = {
            var object: [String: Any] = ["ratingKey": ratingKey, "type": "movie", "title": "Test"]
            if let guid { object["guid"] = guid }
            return object
        }()
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(PlexMetadata.self, from: data)
    }
}

private func metadata(ratingKey: String, title: String, guid: String?,
                      originallyAvailableAt: String? = nil,
                      audienceRating: Double? = nil, rating: Double? = nil,
                      addedAt: Int? = nil) -> PlexMetadata {
    var object: [String: Any] = ["ratingKey": ratingKey, "type": "movie", "title": title]
    if let guid { object["guid"] = guid }
    if let originallyAvailableAt { object["originallyAvailableAt"] = originallyAvailableAt }
    if let audienceRating { object["audienceRating"] = audienceRating }
    if let rating { object["rating"] = rating }
    if let addedAt { object["addedAt"] = addedAt }
    let data = try! JSONSerialization.data(withJSONObject: object)
    return try! JSONDecoder().decode(PlexMetadata.self, from: data)
}
