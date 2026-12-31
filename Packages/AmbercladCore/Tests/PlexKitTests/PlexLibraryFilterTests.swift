import XCTest
@testable import PlexKit

/// Step 3 increment (library filters + collections, 2026-12-31): the
/// server-driven filter field/value models decode the captured wire shapes
/// in `docs/library-filters/` directly (a missing/corrupt fixture fails the
/// test), plus the pure helpers (value-route key splitting, apply-query
/// union/intersection composition, duplicates constant) and the collections
/// route decode against the real empty envelope.
final class PlexLibraryFilterTests: XCTestCase {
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

    private func moviesFields() throws -> [PlexLibraryFilterField] {
        try XCTUnwrap(PlexJSON.decode(
            PlexLibraryFiltersResponse.self,
            from: try data("docs/library-filters/library-filters-movies.json"))
            .container.fields)
    }

    // MARK: - Field-list fixture decode

    func testMoviesFilterFieldsFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexLibraryFiltersResponse.self,
            from: try data("docs/library-filters/library-filters-movies.json"))
        XCTAssertEqual(response.container.size, 28)
        XCTAssertEqual(response.container.title1, "Movies")
        let fields = try XCTUnwrap(response.container.fields)
        XCTAssertEqual(fields.count, 28)
        // The apply parameter is unique within a section (it is the field id).
        XCTAssertEqual(Set(fields.map(\.id)).count, fields.count)

        let genre = try XCTUnwrap(fields.first { $0.filter == "genre" })
        XCTAssertEqual(genre.title, "Genre")
        XCTAssertEqual(genre.filterType, "string")
        XCTAssertEqual(genre.key, "/library/sections/1/genre")
        XCTAssertFalse(genre.isBoolean)

        let hdr = try XCTUnwrap(fields.first { $0.filter == "hdr" })
        XCTAssertEqual(hdr.filterType, "boolean")
        XCTAssertTrue(hdr.isBoolean)

        let unwatched = try XCTUnwrap(fields.first { $0.filter == "unwatched" })
        XCTAssertTrue(unwatched.isBoolean)
    }

    func testTVFilterFieldsFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexLibraryFiltersResponse.self,
            from: try data("docs/library-filters/library-filters-tv.json"))
        XCTAssertEqual(response.container.size, 15)
        XCTAssertEqual(response.container.title1, "TV Shows")
        let fields = try XCTUnwrap(response.container.fields)
        XCTAssertEqual(fields.count, 15)

        // TV value routes carry a `?type=2` query suffix in `key` —
        // splitFieldKey must keep it intact (covered below).
        let collection = try XCTUnwrap(fields.first { $0.filter == "collection" })
        XCTAssertEqual(collection.key, "/library/sections/2/collection?type=2")

        XCTAssertNotNil(fields.first { $0.filter == "network" })
        let unwatchedLeaves = try XCTUnwrap(fields.first { $0.filter == "unwatchedLeaves" })
        XCTAssertTrue(unwatchedLeaves.isBoolean)
    }

    // MARK: - Value-list fixture decode

    func testGenreValuesFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexLibraryFilterValuesResponse.self,
            from: try data("docs/library-filters/library-filter-values-genre.json"))
        XCTAssertEqual(response.container.size, 28)
        let values = try XCTUnwrap(response.container.values)
        XCTAssertEqual(values.count, 28)

        let action = try XCTUnwrap(values.first { $0.title == "Action" })
        XCTAssertEqual(action.key, "227")
        XCTAssertEqual(action.applyToken, "227")
        XCTAssertEqual(action.fastKey, "/library/sections/1/all?genre=227")

        // applyToken falls back to the title when the server omits `key`.
        let titleOnly = PlexLibraryFilterValue(title: "Sample Value", key: nil, fastKey: nil)
        XCTAssertEqual(titleOnly.applyToken, "Sample Value")
        let empty = PlexLibraryFilterValue(title: nil, key: nil, fastKey: nil)
        XCTAssertEqual(empty.applyToken, "")
    }

    func testCollectionValuesEmptyFixtureDecode() throws {
        // No collections materialized on the lab server: a clean empty
        // value list ("server state, not an error"), titled "By Collection".
        let response = try PlexJSON.decode(
            PlexLibraryFilterValuesResponse.self,
            from: try data("docs/library-filters/library-filter-values-collection-empty.json"))
        XCTAssertEqual(response.container.size, 0)
        XCTAssertEqual(response.container.title2, "By Collection")
        XCTAssertTrue((response.container.values ?? []).isEmpty)
    }

    func testCollectionsRouteEmptyEnvelopeDecodes() throws {
        // Real capture of GET /library/sections/1/collections while no
        // collections exist — the route returns a Metadata envelope with no
        // rows (size 0), never an error.
        let response = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/library-filters/library-section-collections-empty.json"))
        XCTAssertEqual(response.container.size, 0)
        XCTAssertTrue((response.container.metadata ?? []).isEmpty)
    }

    func testPopulatedCollectionsFixtureDecode() throws {
        // After the user created a manual collection (2026-12-31): one row
        // in the ratingKey space with type "collection", subtype "movie",
        // childCount and a composite poster thumb.
        let response = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/library-filters/library-section-collections.json"))
        XCTAssertEqual(response.container.size, 1)
        let rows = try XCTUnwrap(response.container.metadata)
        XCTAssertEqual(rows.count, 1)
        let collection = rows[0]
        XCTAssertEqual(collection.ratingKey, "20638")
        XCTAssertEqual(collection.title, "Test")
        XCTAssertEqual(collection.type, "collection")
        XCTAssertEqual(collection.childCount, 3)
        XCTAssertNotNil(collection.thumb)
    }

    func testPopulatedCollectionValuesFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexLibraryFilterValuesResponse.self,
            from: try data("docs/library-filters/library-filter-values-collection.json"))
        XCTAssertEqual(response.container.size, 1)
        let values = try XCTUnwrap(response.container.values)
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values[0].title, "Test")
        XCTAssertEqual(values[0].applyToken, "131861")
        XCTAssertEqual(values[0].fastKey, "/library/sections/1/all?collection=131861")
    }

    func testCollectionItemsFixtureDecode() throws {
        // Member browse keeps the server's natural order (no sort param is
        // sent); rows are plain movie metadata.
        let response = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/library-filters/library-collection-items.json"))
        XCTAssertEqual(response.container.size, 3)
        XCTAssertEqual(response.container.totalSize, 3)
        let members = try XCTUnwrap(response.container.metadata)
        XCTAssertEqual(members.count, 3)
        XCTAssertEqual(members.map(\.type), ["movie", "movie", "movie"])
        XCTAssertEqual(members.first?.title, "9")
    }

    func testCollectionIdSpacesAreDistinct() throws {
        // Browse rows live in the ratingKey space while the collection
        // filter value carries the tag id — the client must not mix them.
        let browse = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/library-filters/library-section-collections.json"))
        let values = try PlexJSON.decode(
            PlexLibraryFilterValuesResponse.self,
            from: try data("docs/library-filters/library-filter-values-collection.json"))
        let ratingKey = try XCTUnwrap(browse.container.metadata?.first?.ratingKey)
        let tagKey = try XCTUnwrap(values.container.values?.first?.key)
        XCTAssertNotEqual(ratingKey, tagKey)
    }

    // MARK: - splitFieldKey

    func testSplitFieldKeyPlainPath() {
        let split = PlexServerClient.splitFieldKey("/library/sections/1/genre")
        XCTAssertEqual(split.path, "/library/sections/1/genre")
        XCTAssertTrue(split.query.isEmpty)
    }

    func testSplitFieldKeyValueSuffix() {
        let split = PlexServerClient.splitFieldKey("/library/sections/2/collection?type=2")
        XCTAssertEqual(split.path, "/library/sections/2/collection")
        XCTAssertEqual(split.query.count, 1)
        XCTAssertEqual(split.query.first?.0, "type")
        XCTAssertEqual(split.query.first?.1, "2")
    }

    func testSplitFieldKeyMultipleParamsAndPercentDecoding() {
        let split = PlexServerClient.splitFieldKey("/x?type=2&lang=en%20US")
        XCTAssertEqual(split.path, "/x")
        XCTAssertEqual(split.query.count, 2)
        XCTAssertEqual(split.query.first?.0, "type")
        XCTAssertEqual(split.query.last?.1, "en US")
    }

    // MARK: - applyQuery composition

    func testApplyQueryBooleanAndUnionSemantics() throws {
        let fields = try moviesFields()
        let genre = try XCTUnwrap(fields.first { $0.filter == "genre" })
        let hdr = try XCTUnwrap(fields.first { $0.filter == "hdr" })

        // One field's tokens comma-join (union); a disabled boolean is
        // omitted entirely.
        let selections = [
            PlexLibraryFilterSupport.Selection(boolean: hdr, enabled: false),
            PlexLibraryFilterSupport.Selection(values: genre, tokens: ["227", "16"]),
        ]
        XCTAssertEqual(PlexLibraryFilterSupport.applyQuery(selections).map { "\($0.0)=\($0.1)" },
                       ["genre=227,16"])

        // An enabled boolean applies as field=1, in input order.
        let enabled = PlexLibraryFilterSupport.Selection(boolean: hdr, enabled: true)
        XCTAssertEqual(
            PlexLibraryFilterSupport.applyQuery([enabled] + selections).map { "\($0.0)=\($0.1)" },
            ["hdr=1", "genre=227,16"])
    }

    func testApplyQueryDropsEmptySelections() throws {
        let fields = try moviesFields()
        let genre = try XCTUnwrap(fields.first { $0.filter == "genre" })
        let year = try XCTUnwrap(fields.first { $0.filter == "year" })
        let selections = [
            PlexLibraryFilterSupport.Selection(values: genre, tokens: []),
            PlexLibraryFilterSupport.Selection(values: year, tokens: ["2026"]),
        ]
        XCTAssertEqual(PlexLibraryFilterSupport.applyQuery(selections).map { "\($0.0)=\($0.1)" },
                       ["year=2026"])
    }

    func testSelectionInitStates() throws {
        let fields = try moviesFields()
        let genre = try XCTUnwrap(fields.first { $0.filter == "genre" })

        let single = PlexLibraryFilterSupport.Selection(
            value: PlexLibraryFilterValue(title: "Action", key: "227", fastKey: nil),
            field: genre)
        XCTAssertTrue(single.enabled)
        XCTAssertEqual(single.tokens, ["227"])

        let blank = PlexLibraryFilterSupport.Selection(
            value: PlexLibraryFilterValue(title: nil, key: nil, fastKey: nil),
            field: genre)
        XCTAssertFalse(blank.enabled)
        XCTAssertTrue(blank.tokens.isEmpty)
    }

    func testTokensFromValuesPreservesOrderAndDropsEmpties() {
        let values = [
            PlexLibraryFilterValue(title: "A", key: "1", fastKey: nil),
            PlexLibraryFilterValue(title: nil, key: nil, fastKey: nil),
            PlexLibraryFilterValue(title: "B", key: nil, fastKey: nil),
        ]
        XCTAssertEqual(PlexLibraryFilterSupport.tokens(from: values), ["1", "B"])
    }

    func testDuplicatesQueryConstant() {
        XCTAssertEqual(PlexLibraryFilterSupport.duplicatesQuery.name, "duplicate")
        XCTAssertEqual(PlexLibraryFilterSupport.duplicatesQuery.value, "1")
    }

    // MARK: - Route contracts (stub transport)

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

    private func queryItems(of request: URLRequest) throws -> [(String, String)] {
        let components = try XCTUnwrap(
            URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        return (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
    }

    func testFilterValuesRouteSplitsFieldKeySuffixKeepsTokenHeaderOnly() async throws {
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"size":0}}"#.utf8))
        _ = try await makeStubClient().libraryFilterValues(
            fieldKey: "/library/sections/2/collection?type=2")
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/sections/2/collection")
        XCTAssertEqual(try queryItems(of: request).first { $0.0 == "type" }?.1, "2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), routeToken)
        XCTAssertFalse(try XCTUnwrap(request.url).query?.contains(routeToken) ?? false,
                       "the token must never ride in the URL")
    }

    func testSectionItemsAppendsExtraQueryAfterBuiltins() async throws {
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (
            200, Data(#"{"MediaContainer":{"totalSize":0,"size":0}}"#.utf8))
        _ = try await makeStubClient().sectionItems(
            sectionID: 1, start: 0, size: 60,
            extraQuery: [("genre", "227,16"), ("duplicate", "1")])
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/sections/1/all")
        let names = try queryItems(of: request).map(\.0)
        let sortIndex = try XCTUnwrap(names.firstIndex(of: "sort"))
        let genreIndex = try XCTUnwrap(names.firstIndex(of: "genre"))
        let duplicateIndex = try XCTUnwrap(names.firstIndex(of: "duplicate"))
        let projectionIndex = try XCTUnwrap(names.firstIndex(of: "excludeElements"))
        XCTAssertLessThan(sortIndex, genreIndex)
        XCTAssertLessThan(genreIndex, duplicateIndex)
        XCTAssertLessThan(duplicateIndex, projectionIndex)
        XCTAssertEqual(try queryItems(of: request).first { $0.0 == "genre" }?.1, "227,16")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), routeToken)
    }

    func testCollectionItemsSendsContainerParamsAndNoSort() async throws {
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (
            200, Data(#"{"MediaContainer":{"totalSize":3,"size":3}}"#.utf8))
        _ = try await makeStubClient().collectionItems(ratingKey: "20638", start: 0, size: 10)
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/collections/20638/items")
        let query = try queryItems(of: request)
        XCTAssertTrue(query.contains { $0.0 == "X-Plex-Container-Start" })
        XCTAssertTrue(query.contains { $0.0 == "X-Plex-Container-Size" })
        XCTAssertFalse(query.contains { $0.0 == "sort" },
                       "members keep the server's natural collection order")
    }

    func testSectionCollectionsPathAndHeaderOnlyToken() async throws {
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"size":0}}"#.utf8))
        _ = try await makeStubClient().sectionCollections(sectionID: 1)
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/sections/1/collections")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), routeToken)
        XCTAssertFalse(try XCTUnwrap(request.url).query?.contains(routeToken) ?? false)
    }
}
