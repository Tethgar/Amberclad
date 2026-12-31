import XCTest
@testable import PlexKit

/// Gap increment #7 (trailers & extras on Detail, 2026-12-31): the extras
/// response decodes the captured wire shape in `docs/detail-extras/`
/// directly (a missing/corrupt fixture fails the test), the pure policy
/// (playable filter, trailers-first ordering, kind labels) is pinned, and
/// the `/extras` route keeps the token header-only.
final class PlexExtrasTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func data(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw PlexAPIError.decoding("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    /// Synthetic clip from a minimal JSON fragment (the model is
    /// Decodable-only; this also exercises the tolerant field decode).
    private func clip(_ json: String) throws -> PlexExtraClip {
        try PlexJSON.decode(PlexExtraClip.self, from: Data(json.utf8))
    }

    // MARK: - Fixture decode

    func testExtrasFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexExtrasResponse.self,
            from: try data("docs/detail-extras/library-metadata-extras.json"))
        let clips = try XCTUnwrap(response.container.clips)
        XCTAssertEqual(response.container.size, 11)
        XCTAssertEqual(clips.count, 11)
        XCTAssertEqual(Set(clips.map(\.ratingKey)).count, clips.count,
                       "extras ratingKeys are unique within an item")

        // The capture's first row (server index 1): a proxy-hosted trailer.
        let trailer = try XCTUnwrap(clips.first { $0.ratingKey == "7882" })
        XCTAssertEqual(trailer.subtype, "trailer")
        XCTAssertEqual(trailer.extraType, 1)
        XCTAssertEqual(trailer.duration, 150_000)
        XCTAssertNotNil(trailer.title)
        XCTAssertNotNil(trailer.thumb?.hasPrefix("/library/metadata/"),
                        "thumbs are server-relative paths")
        let partKey = try XCTUnwrap(trailer.media?.first?.parts?.first?.key)
        XCTAssertTrue(partKey.hasPrefix("/services/iva/"),
                      "provider clips proxy through server-relative part keys")

        // Every captured subtype/extraType pairing is decodable.
        let subtypes = Set(clips.compactMap(\.subtype))
        XCTAssertTrue(subtypes.isSuperset(of: ["trailer", "interview", "behindTheScenes", "sceneOrSample"]))
    }

    func testExtrasFixtureIsAllPlayable() throws {
        let response = try PlexJSON.decode(
            PlexExtrasResponse.self,
            from: try data("docs/detail-extras/library-metadata-extras.json"))
        let clips = try XCTUnwrap(response.container.clips)
        // "Ship whatever plays" (user decision 2026-12-30): this server
        // proxied every captured clip, so none is filtered out.
        XCTAssertEqual(PlexExtrasSupport.playable(clips).count, clips.count)
    }

    // MARK: - Pure policy

    func testPlayableDropsMedialessClipsAndEmptyKeys() throws {
        let playable = try clip(#"{"ratingKey":"1","Media":[{"Part":[{"key":"/services/x.mp4"}]}]}"#)
        let medialess = try clip(#"{"ratingKey":"2"}"#)
        let emptyKey = try clip(#"{"ratingKey":"3","Media":[{"Part":[{"key":""}]}]}"#)
        let noParts = try clip(#"{"ratingKey":"4","Media":[{}]}"#)
        XCTAssertEqual(
            PlexExtrasSupport.playable([medialess, noParts, playable, emptyKey]).map(\.ratingKey),
            ["1"])
    }

    func testOrderingPutsTrailersFirstThenGroups() throws {
        let scene = try clip(#"{"ratingKey":"s","subtype":"sceneOrSample","index":1}"#)
        let trailer = try clip(#"{"ratingKey":"t","subtype":"trailer","index":2}"#)
        let interview = try clip(#"{"ratingKey":"i","subtype":"interview","index":3}"#)
        let bts = try clip(#"{"ratingKey":"b","subtype":"behindTheScenes","index":4}"#)
        let unknown = try clip(#"{"ratingKey":"u","index":5}"#)
        let ordered = PlexExtrasSupport.ordered([scene, unknown, interview, trailer, bts])
        XCTAssertEqual(ordered.map(\.ratingKey), ["t", "b", "i", "s", "u"])
    }

    func testOrderingWithinGroupUsesIndexThenTitle() throws {
        let later = try clip(#"{"ratingKey":"a","subtype":"trailer","index":9}"#)
        let earlier = try clip(#"{"ratingKey":"b","subtype":"trailer","index":2}"#)
        let noIndex = try clip(#"{"ratingKey":"c","subtype":"trailer"}"#)
        let ordered = PlexExtrasSupport.ordered([later, noIndex, earlier])
        XCTAssertEqual(ordered.map(\.ratingKey), ["b", "a", "c"])

        let titleA = try clip(#"{"ratingKey":"x","subtype":"trailer","title":"Z"}"#)
        let titleB = try clip(#"{"ratingKey":"y","subtype":"trailer","title":"A"}"#)
        XCTAssertEqual(
            PlexExtrasSupport.ordered([titleA, titleB]).map(\.ratingKey), ["y", "x"],
            "equal rank+index falls back to title")
    }

    func testLabelPolicyPrefersSubtypeWithExtraTypeFallback() throws {
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l1","subtype":"trailer"}"#)), "Trailer")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l2","subtype":"interview"}"#)), "Interview")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l3","subtype":"behindTheScenes"}"#)), "Behind the Scenes")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l4","subtype":"featurette"}"#)), "Behind the Scenes")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l5","subtype":"sceneOrSample"}"#)), "Scene")
        // extraType fallback when the subtype is unknown/absent.
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l6","extraType":1}"#)), "Trailer")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l7","extraType":6}"#)), "Scene")
        XCTAssertEqual(PlexExtrasSupport.label(for: try clip(#"{"ratingKey":"l8"}"#)), "Extra")
    }

    func testTolerantDecodeMissingOptionalFields() throws {
        let minimal = try clip(#"{"ratingKey":"only-key"}"#)
        XCTAssertEqual(minimal.ratingKey, "only-key")
        XCTAssertNil(minimal.title)
        XCTAssertNil(minimal.subtype)
        XCTAssertNil(minimal.extraType)
        XCTAssertNil(minimal.duration)
        XCTAssertNil(minimal.media)
        XCTAssertTrue(PlexExtrasSupport.playable([minimal]).isEmpty,
                      "a medialess clip is never playable")
    }

    // MARK: - Route contract (stub transport)

    private let identity = PlexIdentity(
        clientIdentifier: "test-client-id", productName: "Amberclad", productVersion: "0.1.0",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple"
    )
    private let routeToken = "route-contract-token"

    private func makeStubClient() -> PlexServerClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return PlexServerClient(baseURL: URL(string: "https://server.test:32400")!,
                                token: routeToken, identity: identity,
                                session: URLSession(configuration: configuration))
    }

    func testMetadataExtrasRouteContract() async throws {
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"size":0}}"#.utf8))
        let clips = try await makeStubClient().metadataExtras(ratingKey: "7882")
        XCTAssertTrue(clips.isEmpty)
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/metadata/7882/extras")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), routeToken)
        XCTAssertFalse(try XCTUnwrap(request.url).query?.contains(routeToken) ?? false,
                       "the token must never ride in the URL")
    }
}
