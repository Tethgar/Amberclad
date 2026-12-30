import XCTest
@testable import PlexKit

/// PlexKit contract tests for the global catalog (Discover) search client.
/// Wire shape is coupled to the sanitized live capture
/// `docs/discover-search/fixtures/discover-search-dune.json` (2026-12-29):
/// the probe wraps the raw `MediaContainer` in a summary object, so tests
/// unwrap `.response` before feeding the stub transport.
final class PlexDiscoverSearchTests: XCTestCase {
    private var session: URLSession!
    private let identity = PlexIdentity(
        clientIdentifier: "test-client", productName: "Amberclad", productVersion: "0.1.5",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple")

    override func setUp() {
        super.setUp()
        StubURLProtocol.box.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    private func client() -> PlexDiscoverSearchClient {
        PlexDiscoverSearchClient(identity: identity,
                                 baseURL: URL(string: "https://discover.provider.test")!,
                                 session: session)
    }

    /// The probe stores the unwrapped `MediaContainer` contents under
    /// `.response`; re-wrap into the raw wire shape (`{"MediaContainer": …}`)
    /// the client parses.
    private func liveFixtureData() throws -> Data {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let wrapped = try Data(contentsOf: root.appendingPathComponent(
            "docs/discover-search/fixtures/discover-search-dune.json"))
        let object = try JSONSerialization.jsonObject(with: wrapped)
        guard let dictionary = object as? [String: Any],
              let response = dictionary["response"] else {
            throw PlexAPIError.decoding("fixture wrapper missing response")
        }
        return try JSONSerialization.data(withJSONObject: ["MediaContainer": response])
    }

    func testSearchSendsDiscoverContractAndTokenHeaderOnly() async throws {
        StubURLProtocol.box.defaultResponse = (200, try liveFixtureData())
        let results = try await client().search(token: "profile-token", query: "dune")
        XCTAssertFalse(results.isEmpty)

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "discover.provider.test")
        XCTAssertEqual(request.url?.path, "/library/search")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), "profile-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") }), [
            "query": "dune",
            "searchTypes": "movies,tv",
            "searchProviders": "discover,PLEXAVOD",
            "limit": "30",
        ])
        XCTAssertFalse(request.url?.absoluteString.contains("profile-token") ?? true)
    }

    func testLimitParameterPassesThrough() async throws {
        StubURLProtocol.box.defaultResponse = (200, try liveFixtureData())
        _ = try await client().search(token: "t", query: "dune", limit: 5)
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "limit" }?.value, "5")
    }

    /// Parses the real 2026-12-29 capture: one `external` group of 20
    /// movie/show hits, per-result scores, hex discover keys with matching
    /// `plex://` GUIDs, and hex-string Genre ids that the flexible decoder
    /// maps to `nil` (2026-12-30 single-pass option 6).
    func testParsesLiveFixture() async throws {
        StubURLProtocol.box.defaultResponse = (200, try liveFixtureData())
        let results = try await client().search(token: "t", query: "dune")

        XCTAssertEqual(results.count, 20)
        XCTAssertTrue(results.allSatisfy { $0.item.type == "movie" || $0.item.type == "show" })
        XCTAssertTrue(results.allSatisfy { $0.groupID == "external" })
        XCTAssertTrue(results.allSatisfy { $0.score != nil })

        let first = try XCTUnwrap(results.first)
        XCTAssertEqual(first.item.ratingKey, "5d7768273c3c2a001fbcb51a")
        XCTAssertEqual(first.item.title, "Dune")
        XCTAssertEqual(first.item.year, 1984)
        XCTAssertEqual(first.item.originallyAvailableAt, "1984-12-14")
        XCTAssertEqual(first.item.duration, 8_160_000)
        XCTAssertEqual(first.score ?? 0, 0.93, accuracy: 0.0001)
        XCTAssertEqual(first.item.guid, "plex://movie/5d7768273c3c2a001fbcb51a")
        XCTAssertEqual(first.discoverKey, "5d7768273c3c2a001fbcb51a")
        XCTAssertTrue(first.item.thumb?.hasPrefix("https://") == true)

        // Genre tags survive with their text; hex-string provider ids decode
        // to nil so PlexTag.id keeps the PMS Int shape.
        let genres = try XCTUnwrap(first.item.genre)
        XCTAssertFalse(genres.isEmpty)
        XCTAssertEqual(genres.first?.tag, "Action")
        XCTAssertTrue(genres.allSatisfy { $0.id == nil })
    }

    /// Option 6 (2026-12-30): the single-pass decoder tolerates provider
    /// String-shaped ids — a defensive Media tree with String `Media.id` /
    /// `Part.id` decodes with nil ids instead of breaking the PMS Int model
    /// (the old repair path stripped Media pre-decode).
    func testParseToleratesStringShapedMediaAndTagIds() throws {
        let payload = Data("""
        {"MediaContainer":{"SearchResults":[{"id":"external","SearchResult":[
          {"score":0.5,"Metadata":{"ratingKey":"aaaaaaaaaaaaaaaaaaaaaaaa",
            "guid":"plex://movie/aaaaaaaaaaaaaaaaaaaaaaaa","type":"movie","title":"T",
            "Genre":[{"id":"5d9c046c08fd000000000001","tag":"Action","filter":"Action"}],
            "Media":[{"id":"media-1","container":"mkv",
              "Part":[{"id":"part-1","size":123,"container":"mkv",
                "Stream":[{"streamType":2,"codec":"aac","index":1}]}]}]}}]}]}}
        """.utf8)
        let results = try PlexDiscoverSearchClient.parseSearch(payload)
        XCTAssertEqual(results.count, 1)
        let item = results[0].item
        let tag = try XCTUnwrap(item.genre?.first)
        XCTAssertNil(tag.id)
        XCTAssertEqual(tag.tag, "Action")
        let media = try XCTUnwrap(item.media)
        XCTAssertEqual(media.count, 1)
        XCTAssertNil(media[0].id)
        XCTAssertNil(media[0].firstPart?.id)
        XCTAssertEqual(media[0].firstPart?.streams?.first?.codec, "aac")
    }

    func testDedupesAcrossGroupsAndFiltersNonMovieShowTypes() throws {
        let payload = Data("""
        {"MediaContainer":{"identifier":"tv.plex.provider.discover","size":2,"SearchResults":[
          {"id":"external","title":"More Ways To Watch","size":3,"SearchResult":[
            {"score":0.9,"Metadata":{"ratingKey":"aaaaaaaaaaaaaaaaaaaaaaaa","guid":"plex://movie/aaaaaaaaaaaaaaaaaaaaaaaa","type":"movie","title":"First"}},
            {"score":0.8,"Metadata":{"ratingKey":"bbbbbbbbbbbbbbbbbbbbbbbb","guid":"plex://show/bbbbbbbbbbbbbbbbbbbbbbbb","type":"show","title":"Second"}},
            {"score":0.7,"Metadata":{"ratingKey":"cccccccccccccccccccccccc","type":"person","title":"Some Person"}}]},
          {"id":"plex","title":"Free On Demand","size":2,"SearchResult":[
            {"Metadata":{"ratingKey":"aaaaaaaaaaaaaaaaaaaaaaaa","guid":"plex://movie/aaaaaaaaaaaaaaaaaaaaaaaa","type":"movie","title":"First (dupe)"}},
            {"Metadata":{"ratingKey":"dddddddddddddddddddddddd","guid":"plex://movie/dddddddddddddddddddddd","type":"movie","title":"Third"}}]}]}}
        """.utf8)
        let results = try PlexDiscoverSearchClient.parseSearch(payload)
        XCTAssertEqual(results.map(\.item.ratingKey), [
            "aaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbb", "dddddddddddddddddddddddd",
        ])
        XCTAssertEqual(results.map(\.groupID), ["external", "external", "plex"])
        XCTAssertEqual(results.map(\.item.title), ["First", "Second", "Third"])
        XCTAssertEqual(results.first?.score, 0.9)
        XCTAssertNil(results.last?.score)
    }

    func testMissingMediaContainerThrowsDecodingError() async {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"Error":{"error":"nope"}}"#.utf8))
        do {
            _ = try await client().search(token: "t", query: "x")
            XCTFail("expected error")
        } catch let error as PlexAPIError {
            if case .decoding = error { /* expected */ }
            else { XCTFail("expected decoding error, got \(error)") }
        } catch { XCTFail("unexpected error \(error)") }
    }

    func testHTTPFailureMaps() async {
        StubURLProtocol.box.defaultResponse = (500, Data(#"{"Error":{"error":"boom"}}"#.utf8))
        do {
            _ = try await client().search(token: "t", query: "x")
            XCTFail("expected error")
        } catch let error as PlexAPIError {
            if case .http(let status, _) = error { XCTAssertEqual(status, 500) }
            else { XCTFail("expected http error, got \(error)") }
        } catch { XCTFail("unexpected error \(error)") }

        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (401, Data(#"{"Error":{"error":"Unauthorized"}}"#.utf8))
        do {
            _ = try await client().search(token: "expired", query: "x")
            XCTFail("expected error")
        } catch let error as PlexAPIError {
            XCTAssertEqual(error, .tokenExpired)
        } catch { XCTFail("unexpected error \(error)") }
    }

    func testResultDiscoverKeyPrefersGuidThenHexRatingKey() throws {
        let withGuid = try discoverMetadata(ratingKey: "5d7768273c3c2a001fbcb51a",
                                            guid: "plex://movie/5d7768273c3c2a001fbcb51a")
        XCTAssertEqual(PlexDiscoverSearchClient.Result(item: withGuid, groupID: "external", score: nil).discoverKey,
                       "5d7768273c3c2a001fbcb51a")
        let hexOnly = try discoverMetadata(ratingKey: "abcdef0123456789abcdef01", guid: nil)
        XCTAssertEqual(PlexDiscoverSearchClient.Result(item: hexOnly, groupID: "external", score: nil).discoverKey,
                       "abcdef0123456789abcdef01")
        // External-only GUID + non-hex ratingKey: no watchlist affordance.
        let externalOnly = try discoverMetadata(ratingKey: "12345", guid: "imdb://tt0111161")
        XCTAssertNil(PlexDiscoverSearchClient.Result(item: externalOnly, groupID: "external", score: nil).discoverKey)
        let numeric = try discoverMetadata(ratingKey: "12345", guid: nil)
        XCTAssertNil(PlexDiscoverSearchClient.Result(item: numeric, groupID: "external", score: nil).discoverKey)
    }
}

private func discoverMetadata(ratingKey: String, guid: String?) throws -> PlexMetadata {
    var object: [String: Any] = ["ratingKey": ratingKey, "type": "movie", "title": "Test"]
    if let guid { object["guid"] = guid }
    let data = try JSONSerialization.data(withJSONObject: object)
    return try JSONDecoder().decode(PlexMetadata.self, from: data)
}