import XCTest
@testable import PlexKit

/// Phase 4 Step 3: `PlexWatchState` projection and the `skipRefresh=1`
/// watch-state read (header-only token, no URL credentials).
final class WatchStateTransportTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private let identity = PlexIdentity(
        clientIdentifier: "test-client-id", productName: "Amberclad", productVersion: "0.1.0",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple"
    )
    private let secretToken = "super-secret-token-12345"

    private func makeClient() -> PlexServerClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return PlexServerClient(baseURL: URL(string: "https://172-16-0-1.test.plex.direct:32400")!,
                                token: secretToken, identity: identity, session: session)
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.box.reset()
    }

    func testWatchStateProjectionFromMetadataFixture() throws {
        let url = repoRoot.appendingPathComponent("docs/phase-0/fixtures/episode-crossing.json")
        let data = try Data(contentsOf: url)
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        let metadata = try XCTUnwrap(response.container.metadata?.first)
        let state = PlexWatchState(metadata)

        XCTAssertNil(state.viewCount, "the fixture is unwatched (no viewCount)")
        XCTAssertEqual(state.viewOffsetMs, 1_082_000)
        XCTAssertEqual(state.lastViewedAt, 1_798_162_498)
        XCTAssertEqual(state.durationMs, 2_573_627)
        XCTAssertNil(state.viewedLeafCount)
        XCTAssertNil(state.leafCount)
        XCTAssertEqual(state.mediaType, "episode")
        XCTAssertFalse(state.isWatched)

        // Watched + cleared offset (`viewOffset: -1` is Plex's "cleared").
        let watchedJSON = #"{"MediaContainer":{"Metadata":[{"ratingKey":"1142","type":"movie","viewCount":2,"viewOffset":-1,"lastViewedAt":1798162500,"duration":1000}]}}"#
        let watched = try XCTUnwrap(
            try PlexJSON.decode(PlexMetadataResponse.self, from: Data(watchedJSON.utf8)).container.metadata?.first
        )
        let watchedState = PlexWatchState(watched)
        XCTAssertEqual(watchedState.viewCount, 2)
        XCTAssertNil(watchedState.viewOffsetMs, "negative viewOffset normalizes to nil")
        XCTAssertEqual(watchedState.lastViewedAt, 1_798_162_500)
        XCTAssertEqual(watchedState.durationMs, 1_000)
        XCTAssertTrue(watchedState.isWatched)

        // A live sub-threshold item projects its position and stays unwatched.
        let progressJSON = #"{"MediaContainer":{"Metadata":[{"ratingKey":"1142","type":"episode","viewCount":0,"viewOffset":257362,"lastViewedAt":1798162498,"duration":2573627,"viewedLeafCount":3,"leafCount":24}]}}"#
        let progress = try XCTUnwrap(
            try PlexJSON.decode(PlexMetadataResponse.self, from: Data(progressJSON.utf8)).container.metadata?.first
        )
        let progressState = PlexWatchState(progress)
        XCTAssertEqual(progressState.viewCount, 0)
        XCTAssertEqual(progressState.viewOffsetMs, 257_362)
        XCTAssertEqual(progressState.viewedLeafCount, 3)
        XCTAssertEqual(progressState.leafCount, 24)
        XCTAssertFalse(progressState.isWatched)
        XCTAssertNil(PlexWatchState(viewCount: 1, viewOffsetMs: 0).viewOffsetMs, "zero offset is no position")

        // Codable round trip (persisted server mirror values).
        let encoded = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(PlexWatchState.self, from: encoded), state)
    }

    func testWatchStateItemRequestsSkipRefresh() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (
            200,
            Data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"1142","type":"episode","viewCount":1,"viewOffset":-1}]}}"#.utf8)
        )
        let item = try await client.watchStateItem(ratingKey: "1142")
        XCTAssertEqual(item.ratingKey, "1142")
        XCTAssertEqual(item.viewCount, 1)

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "GET")
        let components = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.path, "/library/metadata/1142")
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["skipRefresh"], "1")
        XCTAssertEqual(query.count, 1, "only skipRefresh is added: \(query)")

        // The existing `item` read is untouched (no skipRefresh there).
        _ = try await client.item(ratingKey: "1142")
        let plain = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let plainComponents = URLComponents(url: try XCTUnwrap(plain.url), resolvingAgainstBaseURL: false)
        XCTAssertEqual(plainComponents?.path, "/library/metadata/1142")
        XCTAssertNil(plainComponents?.queryItems)
    }

    func testWatchStateItemTokenHeaderOnly() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (
            200,
            Data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"1142","type":"episode","viewCount":0}]}}"#.utf8)
        )
        _ = try await client.watchStateItem(ratingKey: "1142")
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let url = try XCTUnwrap(request.url)
        let raw = url.absoluteString
        XCTAssertFalse(raw.contains(secretToken), "token must never appear in the URL: \(raw)")
        XCTAssertFalse(raw.lowercased().contains("token"), "no token query item: \(raw)")
        let names = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map(\.name)
        XCTAssertFalse(names.contains("X-Plex-Token"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken,
                       "token is header-only")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "test-client-id")

        // A malformed response fails as `.decoding` and leaks nothing.
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{}}"#.utf8))
        do {
            _ = try await client.watchStateItem(ratingKey: "1142")
            XCTFail("expected a decoding error when the metadata array is empty")
        } catch let error as PlexAPIError {
            guard case .decoding = error else {
                return XCTFail("expected .decoding, got \(error)")
            }
            XCTAssertFalse(error.localizedDescription.contains(secretToken))
        }
    }
}
