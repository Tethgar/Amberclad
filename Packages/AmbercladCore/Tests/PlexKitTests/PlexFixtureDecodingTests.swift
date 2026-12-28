import XCTest
@testable import PlexKit

/// Decodes the sanitized Phase 0a fixtures (docs/phase-0/fixtures) so the
/// PlexKit model layer is regression-tested against the exact response shapes
/// observed on the live server (PMS 1.43.6.11212).
final class PlexFixtureDecodingTests: XCTestCase {
    private var fixtureDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
            .appendingPathComponent("docs/phase-0/fixtures", isDirectory: true)
    }

    private func fixtureData(_ name: String) throws -> Data {
        let url = fixtureDir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            // Fixtures are committed with the repo; a missing file is a real
            // failure, not a skip (verifier finding: silent skips hid gaps).
            XCTFail("fixture \(name) missing at \(url.path)")
            throw PlexAPIError.decoding("fixture \(name) missing")
        }
        return try Data(contentsOf: url)
    }

    func testMetadataFixturesDecode() throws {
        for name in ["item-ray-gunn.json", "item-interstellar.json", "item-clone-wars.json",
                     "episode-crossing.json", "continue-watching.json", "show-enterprise.json"] {
            let data = try fixtureData(name)
            let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
            XCTAssertFalse(response.container.metadata?.isEmpty ?? true, "\(name) had no metadata")
        }
    }

    func testContinueWatchingCarriesProgressAndParts() throws {
        let data = try fixtureData("continue-watching.json")
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        let item = try XCTUnwrap(response.container.metadata?.first)
        XCTAssertEqual(item.ratingKey, "1142")
        XCTAssertEqual(item.type, "episode")
        XCTAssertNotNil(item.viewOffset, "continue-watching items must carry viewOffset")
        XCTAssertGreaterThan(item.viewOffset ?? 0, 0)
        let partKey = try XCTUnwrap(item.firstMedia?.firstPart?.key)
        XCTAssertTrue(partKey.hasPrefix("/library/parts/"), "part keys are server-relative: \(partKey)")
        XCTAssertEqual(item.episodeCode, "S2 · E18")
    }

    func testRayGunnMediaShape() throws {
        let data = try fixtureData("item-ray-gunn.json")
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        let item = try XCTUnwrap(response.container.metadata?.first)
        XCTAssertEqual(item.ratingKey, "20082")
        let media = try XCTUnwrap(item.firstMedia)
        XCTAssertEqual(media.videoCodec, "hevc")
        XCTAssertNotNil(media.parts?.first?.streams, "parts embed Stream arrays")
    }

    func testHubFixturesDecode() throws {
        let data = try fixtureData("hubs-promoted.json")
        let response = try PlexJSON.decode(PlexHubResponse.self, from: data)
        let hubs = response.container.hubs ?? []
        XCTAssertFalse(hubs.isEmpty)
        XCTAssertTrue(hubs.contains { ($0.items?.isEmpty) != true }, "promoted hubs embed Metadata")
    }

    func testSectionsDecode() throws {
        let data = try fixtureData("library-sections.json")
        let response = try PlexJSON.decode(PlexSectionsResponse.self, from: data)
        let sections = PlexSection.videoLibraries(from: response.container.directories ?? [])
        XCTAssertFalse(sections.isEmpty)
        for section in sections {
            XCTAssertNotNil(section.sectionID, "section keys must parse to IDs: \(section.key)")
        }
        XCTAssertTrue(sections.contains { $0.type == "movie" })
        XCTAssertTrue(sections.contains { $0.type == "show" })
    }

    func testShowChildrenSplitSeasonsAndAllEpisodes() throws {
        let data = try fixtureData("show-enterprise-children.json")
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        let seasons = (response.container.metadata ?? []).filter { $0.type == "season" }
        XCTAssertFalse(seasons.isEmpty, "show children carry seasons as Metadata")
        XCTAssertTrue((response.container.directory ?? []).contains { $0.title == "All episodes" })
    }

    func testRedactorStripsTokens() {
        let input = "GET https://1.2.3.4:32400/library?X-Plex-Token=supersecret123&foo=bar"
        let output = PlexRedactor.redact(input)
        XCTAssertFalse(output.contains("supersecret123"))
        XCTAssertTrue(output.contains("<redacted>"))
    }

    func testHTTPErrorMapping() {
        XCTAssertEqual(PlexAPIError.httpError(status: 401, body: Data()), .tokenExpired)
        XCTAssertEqual(PlexAPIError.httpError(status: 498, body: Data()), .tokenExpired)
        if case .http(let status, _) = PlexAPIError.httpError(status: 500, body: Data("boom".utf8)) {
            XCTAssertEqual(status, 500)
        } else {
            XCTFail("expected .http")
        }
    }

    func testServerConnectionRankingPrefersLocalPlexDirectHTTPS() {
        let server = PlexServer(
            id: "s", name: "Server", provides: "server", owned: true, presence: true,
            accessToken: "t", publicAddress: "9.9.9.9",
            connections: [
                PlexConnection(address: "1.2.3.4", port: 32400, protocolField: "http",
                               uri: "http://1.2.3.4:32400", local: true),
                PlexConnection(address: "9.9.9.9", port: 32400, protocolField: "http",
                               uri: "http://9.9.9.9:32400", local: false),
                PlexConnection(address: "172-17-0-1.abc.plex.direct", port: 32400, protocolField: "https",
                               uri: "https://172-17-0-1.abc.plex.direct:32400", local: true),
            ]
        )
        let ranked = server.candidateConnections
        XCTAssertEqual(ranked.first?.uri, "https://172-17-0-1.abc.plex.direct:32400")
        XCTAssertEqual(ranked.last?.uri, "http://9.9.9.9:32400")
    }

    // MARK: - Cloud payloads (verifier C2: numeric account id)

    func testAccountFixtureParsesNumericID() throws {
        let data = try fixtureData("account.json")
        let account = try PlexCloudClient.parseAccount(data)
        // Real accounts send `id` as a JSON number, not a string.
        XCTAssertEqual(account.id, "123456787")
        XCTAssertEqual(account.title, "Owner")
        XCTAssertEqual(account.homeAdmin, true)
        // Verified live: the account fixture carries roles=["plexpass"] and
        // subscription.active=true; the parsed capability gates skip actions.
        XCTAssertEqual(account.plexPass, true)
    }

    func testAccountPlexPassCapabilityIsOptionalAndHonest() throws {
        func account(_ object: [String: Any]) throws -> PlexAccount {
            let data = try JSONSerialization.data(withJSONObject: object)
            return try PlexCloudClient.parseAccount(data)
        }

        // roles without plexpass → known not entitled.
        XCTAssertEqual(try account(["id": 1, "roles": ["viewer"]]).plexPass, false)
        // subscription.active is the fallback when roles is absent.
        XCTAssertEqual(try account(["id": 1, "subscription": ["active": true]]).plexPass, true)
        XCTAssertEqual(try account(["id": 1, "subscription": ["active": false]]).plexPass, false)
        // roles wins over subscription when both exist.
        XCTAssertEqual(try account(["id": 1, "roles": ["viewer"], "subscription": ["active": true]]).plexPass, false)
        // Neither field → unknown (nil); callers must not guess entitlement.
        XCTAssertNil(try account(["id": 1]).plexPass)
    }

    func testResourcesFixtureParsesServers() throws {
        let data = try fixtureData("resources.json")
        let resources = try PlexCloudClient.parseResources(data)
        XCTAssertEqual(resources.count, 1)
        let server = try XCTUnwrap(resources.first)
        XCTAssertTrue(server.isServer)
        XCTAssertEqual(server.name, "Server")
        XCTAssertFalse(server.connections.isEmpty, "resource must carry connections")
    }

    // MARK: - Search shape (verifier M1: Hub[] not Metadata[])

    func testSearchHubsFixtureFlattensTitles() throws {
        let data = try fixtureData("search-hubs.json")
        let results = try PlexServerClient.parseSearch(data)
        XCTAssertFalse(results.isEmpty, "hub-shaped search must not decode to empty")
        let types = Set(results.map { $0.type ?? "" })
        XCTAssertTrue(types.contains("movie"))
        XCTAssertTrue(types.contains("show"))
        XCTAssertTrue(types.contains("episode"))
        XCTAssertEqual(results.first?.type, "movie", "title hubs flatten movie-first")
        for item in results {
            XCTAssertFalse(item.ratingKey.isEmpty)
        }
    }

    // MARK: - Watch-state request contract (verifier C3)

    func testWatchStateRequestUsesVerifiedPUTContract() async throws {
        let identity = PlexIdentity(
            clientIdentifier: "test-client", productName: "AmbercladTests",
            productVersion: "1.0", platform: "Mac", platformVersion: "26.4",
            deviceName: "Test Mac", deviceVendor: "Apple"
        )
        RecordingURLProtocol.captured.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecordingURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let client = PlexServerClient(
            baseURL: URL(string: "https://172-17-0-1.test.plex.direct:32400")!,
            token: "test-token", identity: identity, session: session
        )

        try await client.setWatched(ratingKey: "1142", watched: true)
        let requests = RecordingURLProtocol.captured.all
        XCTAssertEqual(requests.count, 1,
                       "setWatched must issue exactly one request — no part-key re-resolution GET")
        let scrobble = try XCTUnwrap(requests.first)
        XCTAssertEqual(scrobble.httpMethod, "PUT")
        let scrobbleURL = try XCTUnwrap(scrobble.url)
        let scrobbleComponents = URLComponents(url: scrobbleURL, resolvingAgainstBaseURL: false)
        XCTAssertEqual(scrobbleComponents?.path, "/:/scrobble")
        let scrobbleQuery = Dictionary(
            uniqueKeysWithValues: (scrobbleComponents?.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(scrobbleQuery["identifier"], "com.plexapp.plugins.library")
        XCTAssertEqual(scrobbleQuery["key"], "1142", "key is the ratingKey, not a part key")
        XCTAssertEqual(scrobble.value(forHTTPHeaderField: "X-Plex-Token"), "test-token")

        try await client.setWatched(ratingKey: "1142", watched: false)
        let unscrobble = try XCTUnwrap(RecordingURLProtocol.captured.all.last)
        XCTAssertEqual(unscrobble.httpMethod, "PUT")
        let unscrobblePath = URLComponents(
            url: try XCTUnwrap(unscrobble.url), resolvingAgainstBaseURL: false
        )?.path
        XCTAssertEqual(unscrobblePath, "/:/unscrobble")
    }
}

/// Thread-safe capture box for the stub protocol below.
final class RequestCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func reset() { lock.withLock { requests = [] } }
    var all: [URLRequest] { lock.withLock { requests } }
    func record(_ request: URLRequest) { lock.withLock { requests.append(request) } }
}

/// Stub URLProtocol that records every request and answers 200 with an empty
/// body, matching the live scrobble/unscrobble behavior.
final class RecordingURLProtocol: URLProtocol, @unchecked Sendable {
    static let captured = RequestCaptureBox()

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override func startLoading() {
        Self.captured.record(request)
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://localhost")!,
            statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}