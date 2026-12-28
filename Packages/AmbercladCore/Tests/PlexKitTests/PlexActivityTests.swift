import XCTest
@testable import PlexKit

/// Activity feed foundation pinned to the live PMS 1.43.6.11212 captures
/// published in `docs/activity/fixtures/` (2026-12-27). What these tests pin:
///   - sessions rows carry embedded attribution: `User{id (String), thumb,
///     title}`, `Player{state, userID (Int wire → String), device, platform,
///     product}`, `Session{id, …}`; progress stamps ride along; row identity
///     is the `Session.id` (two sessions of one item stay distinct)
///   - history rows carry `accountID` (Int wire → normalized String) and
///     `viewedAt` (epoch seconds); the container pages ascending with
///     `totalSize`; owner rows use PMS-local id `1`, home-user rows use the
///     plex.tv account id
///   - tolerant scalars: `accountID`/`userID`/`User.id` String-or-Int →
///     String; `librarySectionID` String-or-Int (observed String on both
///     fixtures) → Int; the sessions container pools `Metadata`/`Video`/`Track`
///   - attribution: home-user ids match `PlexHomeUser.id`; the observed
///     owner-local id resolves to `.you`; any other unmatched or missing id
///     is `.unknown` — never mislabeled as the signed-in user
///   - `recentActivityHistory` probes totalSize with a 1-row page, then
///     fetches the last full page (start = totalSize − size, pageSize ≥ 1)
///   - the bearer rides in `X-Plex-Token` headers only, never a URL
///   - published fixtures stay free of dashed UUIDs, IPs, tokens, and full
///     Plex client identifiers (fixture conventions)
final class PlexActivityTests: XCTestCase {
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

    // MARK: - Fixture loading (docs/activity/fixtures, PMS 1.43.6.11212)

    /// Repo root from this test file's location (the same idiom
    /// `PlexDownloadQueueTests` uses to read published fixtures).
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    /// Reads a published capture. A missing/corrupt fixture fails the test —
    /// these files are the regression guard for the wire shapes.
    private func capturedFixture(_ name: String) throws -> Data {
        let url = repoRoot.appendingPathComponent("docs/activity/fixtures/\(name)")
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("captured fixture missing: \(url.path)")
            throw PlexAPIError.transport("fixture \(name) missing")
        }
        return try Data(contentsOf: url)
    }

    private func data(_ json: String) -> Data { Data(json.utf8) }

    /// Scanner factories for the fixture-hygiene pins.
    private func dashedUUIDPattern() throws -> NSRegularExpression {
        try NSRegularExpression(
            pattern: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    }

    private func IPAddressPattern() throws -> NSRegularExpression {
        try NSRegularExpression(pattern: "([0-9]{1,3}\\.){3}[0-9]{1,3}")
    }

    private func historyRow(_ ratingKey: String, viewedAt: Int?) throws -> PlexActivityHistoryRow {
        var json = "{\"ratingKey\":\"\(ratingKey)\""
        if let viewedAt { json += ",\"viewedAt\":\(viewedAt)" }
        json += "}"
        return try PlexJSON.decode(PlexActivityHistoryRow.self, from: data(json))
    }

    // MARK: - Captured fixture: sessions-live.json

    func testSessionsFixtureDecodesWithEmbeddedAttribution() throws {
        let fixture = try capturedFixture("sessions-live.json")
        let response = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: fixture)
        let rows = response.container.rows
        XCTAssertFalse(rows.isEmpty, "the published capture holds at least one live session")

        let row = try XCTUnwrap(rows.first)
        XCTAssertFalse(row.ratingKey.isEmpty)
        XCTAssertNotNil(row.title)

        // Attribution rides in the row (no separate lookup for "watching now").
        let user = try XCTUnwrap(row.user)
        XCTAssertNotNil(user.id)
        XCTAssertNotNil(user.title)
        XCTAssertNotNil(user.thumb, "avatar URL shape is captured for later (feed renders initials in v1)")

        let player = try XCTUnwrap(row.player)
        XCTAssertEqual(player.state, "playing", "the captured session was mid-playback")
        XCTAssertEqual(player.userID, user.id, "Player.userID (Int wire) normalizes to the User.id string")
        XCTAssertNotNil(player.device)
        XCTAssertNotNil(player.platform)
        XCTAssertNotNil(player.product)

        XCTAssertNotNil(row.activitySession?.id)
        // Row identity is the Session.id (two sessions of one item stay distinct).
        XCTAssertEqual(row.id, row.activitySession?.id)

        // librarySectionID arrives as a String on the session/history wire.
        XCTAssertEqual(row.librarySectionID, 1)

        // Progress stamps → fraction.
        let viewOffset = try XCTUnwrap(row.viewOffset)
        let duration = try XCTUnwrap(row.duration)
        XCTAssertGreaterThan(duration, 0)
        XCTAssertLessThan(viewOffset, duration)
        let fraction = try XCTUnwrap(row.progressFraction)
        XCTAssertGreaterThan(fraction, 0)
        XCTAssertLessThan(fraction, 1)
    }

    func testPublishedFixturesStayFreeOfIdentifiersAndNetworkAddresses() throws {
        let dashedUUID = try dashedUUIDPattern()
        for name in ["sessions-live.json", "sessions-history.json"] {
            let raw = try String(contentsOf: repoRoot.appendingPathComponent("docs/activity/fixtures/\(name)"), encoding: .utf8)
            XCTAssertEqual(dashedUUID.numberOfMatches(in: raw, range: NSRange(raw.startIndex..., in: raw)), 0,
                           "\(name): tracked fixtures stay free of dashed UUIDs (Phase 6 convention)")
            XCTAssertFalse(raw.contains("-com-plexapp-"),
                           "\(name): no full Plex client identifiers (Phase 6 convention)")
            let ips = try IPAddressPattern().matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
            XCTAssertTrue(ips.isEmpty, "\(name): no IP-like patterns")
        }
        let live = try String(contentsOf: repoRoot.appendingPathComponent("docs/activity/fixtures/sessions-live.json"), encoding: .utf8)
        XCTAssertTrue(live.contains("<redacted-uuid>"),
                      "the capture carried transient playback/client UUIDs — they must show as redacted")
        XCTAssertTrue(live.contains("<redacted-client-id>"),
                      "machineIdentifier/Session.id carried a Plex client identifier — it must show as redacted")
        XCTAssertTrue(live.contains("<omitted-network-address>"),
                      "Player/Session address fields must show as omitted")
    }

    // MARK: - Captured fixture: sessions-history.json

    func testHistoryFixtureDecodesAscendingWithAccountIDs() throws {
        let fixture = try capturedFixture("sessions-history.json")
        let response = try PlexJSON.decode(PlexActivityHistoryResponse.self, from: fixture)
        let container = response.container
        let rows = try XCTUnwrap(container.metadata)

        XCTAssertEqual(container.totalSize, 881, "pinned to the published capture")
        XCTAssertEqual(rows.count, 50)

        // Wire order is ascending viewedAt (oldest first) — the feed reverses.
        let stamps = rows.compactMap { $0.viewedAt }
        XCTAssertEqual(stamps.count, rows.count, "every row carries viewedAt")
        XCTAssertEqual(stamps, stamps.sorted())

        // accountID (Int wire) normalizes to String; the capture spans the
        // owner (PMS-local 1) and one home user (plex.tv account id).
        let accounts = Set(rows.compactMap { $0.accountID })
        XCTAssertEqual(accounts, ["1", "123456789"])

        // Episode context + deep-link key.
        let episode = try XCTUnwrap(rows.first { $0.type == "episode" })
        XCTAssertNotNil(episode.historyKey)
        XCTAssertNotNil(episode.title)
        let episodeKey = try XCTUnwrap(episode.key)
        XCTAssertTrue(episodeKey.hasPrefix("/library/metadata/"), "history rows deep-link by library key")
        XCTAssertNotNil(episode.episodeLine, "parentIndex/index present → episode line renders")
        // librarySectionID arrives as a String on the history wire.
        XCTAssertEqual(rows.first?.librarySectionID, 2)
    }

    func testHistoryFixtureAccountsResolveAgainstHomeUsers() throws {
        let response = try PlexJSON.decode(PlexActivityHistoryResponse.self,
                                           from: try capturedFixture("sessions-history.json"))
        let rows = try XCTUnwrap(response.container.metadata)
        // The real home-users listing shapes (ids as served; title from the
        // D14 listing). The owner's PMS-local id never matches a home user.
        let homeUsers = [
            PlexHomeUser(id: "123456788", title: "Owner", guest: false, homeAdmin: true, email: nil, username: nil),
            PlexHomeUser(id: "123456789", title: "User B", guest: false, homeAdmin: false, email: nil, username: nil),
        ]
        let userBRows = rows.filter { $0.accountID == "123456789" }
        XCTAssertFalse(userBRows.isEmpty)
        for row in userBRows {
            XCTAssertEqual(PlexActivityResolver.attribute(accountID: row.accountID, homeUsers: homeUsers),
                           .homeUser(name: "User B"))
        }
        let ownerRows = rows.filter { $0.accountID == "1" }
        XCTAssertFalse(ownerRows.isEmpty)
        for row in ownerRows {
            XCTAssertEqual(PlexActivityResolver.attribute(accountID: row.accountID, homeUsers: homeUsers), .you)
        }
    }

    // MARK: - Tolerant id scalars

    func testAccountIDAcceptsStringIntAndMissing() throws {
        let intRow = try PlexJSON.decode(PlexActivityHistoryRow.self,
                                         from: data("{\"ratingKey\":\"1\",\"accountID\":7}"))
        XCTAssertEqual(intRow.accountID, "7")
        let stringRow = try PlexJSON.decode(PlexActivityHistoryRow.self,
                                            from: data("{\"ratingKey\":\"1\",\"accountID\":\"7\"}"))
        XCTAssertEqual(stringRow.accountID, "7")
        let missingRow = try PlexJSON.decode(PlexActivityHistoryRow.self, from: data("{\"ratingKey\":\"1\"}"))
        XCTAssertNil(missingRow.accountID)
        XCTAssertNil(missingRow.viewedAt)
    }

    func testLibrarySectionIDAcceptsStringIntAndMissing() throws {
        let stringRow = try PlexJSON.decode(PlexActivityHistoryRow.self,
                                            from: data("{\"ratingKey\":\"1\",\"librarySectionID\":\"2\"}"))
        XCTAssertEqual(stringRow.librarySectionID, 2, "String wire shape (observed on session/history rows)")
        let intRow = try PlexJSON.decode(PlexActivityHistoryRow.self,
                                         from: data("{\"ratingKey\":\"1\",\"librarySectionID\":7}"))
        XCTAssertEqual(intRow.librarySectionID, 7, "Int wire shape (library responses)")
        let missingRow = try PlexJSON.decode(PlexActivityHistoryRow.self, from: data("{\"ratingKey\":\"1\"}"))
        XCTAssertNil(missingRow.librarySectionID)
    }

    func testUserIDAcceptsStringIntAndMissing() throws {
        func player(_ json: String) throws -> PlexActivityPlayer {
            try PlexJSON.decode(PlexActivityPlayer.self, from: data(json))
        }
        XCTAssertEqual(try player("{\"state\":\"playing\",\"userID\":123456789}").userID, "123456789")
        XCTAssertEqual(try player("{\"state\":\"paused\",\"userID\":\"123456789\"}").userID, "123456789")
        XCTAssertNil(try player("{\"state\":\"playing\"}").userID)
        XCTAssertEqual(try player("{\"state\":\"playing\"}").state, "playing")

        func user(_ json: String) throws -> PlexActivityUser {
            try PlexJSON.decode(PlexActivityUser.self, from: data(json))
        }
        XCTAssertEqual(try user("{\"id\":123456789,\"title\":\"User B\"}").id, "123456789")
        XCTAssertEqual(try user("{\"id\":\"123456789\"}").id, "123456789")
        XCTAssertNil(try user("{\"title\":\"Guest\"}").id)
    }

    func testSessionsContainerPoolsMetadataVideoAndTrackKeys() throws {
        // Tolerance pin (synthetic — not a claimed capture): the classic
        // Video/Track split must never hide rows from the feed.
        let pooled = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data("""
        {"MediaContainer":{"Video":[{"ratingKey":"1"}],"Track":[{"ratingKey":"2"}]}}
        """))
        XCTAssertEqual(pooled.container.rows.map(\.ratingKey), ["1", "2"])
        let modern = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"3"}]}}
        """))
        XCTAssertEqual(modern.container.rows.map(\.ratingKey), ["3"])
        let empty = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data("{\"MediaContainer\":{}}"))
        XCTAssertTrue(empty.container.rows.isEmpty)
    }

    // MARK: - Attribution (pure)

    func testResolverAttributionTable() {
        let homeUsers = [
            PlexHomeUser(id: "123456789", title: "User B", guest: false, homeAdmin: false, email: nil, username: nil),
            PlexHomeUser(id: "123456790", title: "Test", guest: false, homeAdmin: false, email: nil, username: nil),
        ]
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "123456789", homeUsers: homeUsers),
                       .homeUser(name: "User B"))
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "1", homeUsers: homeUsers), .you,
                       "the observed PMS-local owner id resolves to the signed-in user")
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: nil, homeUsers: homeUsers), .unknown)
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "", homeUsers: homeUsers), .unknown)
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "999999", homeUsers: homeUsers), .unknown,
                       "a foreign/shared-server id is never mislabeled as the signed-in user")
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "1", homeUsers: []), .you,
                       "the owner id stands on its own observation, independent of the listing")
        XCTAssertEqual(PlexActivityResolver.attribute(accountID: "123456789", homeUsers: []), .unknown,
                       "a home user missing from a stale listing degrades to unknown, not .you")
    }

    // MARK: - Ordering + paging (pure)

    func testNewestFirstOrdersDescendingAndKeepsTiesInWireOrder() throws {
        let rows = [
            try historyRow("1", viewedAt: 100),
            try historyRow("2", viewedAt: 300),
            try historyRow("3", viewedAt: 100),
            try historyRow("4", viewedAt: nil),
            try historyRow("5", viewedAt: 0),
        ]
        let page = PlexActivityHistoryPage(rows: rows, totalSize: 5)
        XCTAssertEqual(page.newestFirst.rows.map(\.ratingKey), ["2", "1", "3", "5", "4"],
                       "descending viewedAt; the 100-tie keeps wire order; 0 sorts above nil-last")
        XCTAssertEqual(page.newestFirst.totalSize, 5, "paging metadata rides along")
        XCTAssertEqual(page.rows.map(\.ratingKey), ["1", "2", "3", "4", "5"], "the original slice is untouched")
    }

    func testLastPageStart() {
        XCTAssertEqual(PlexActivityHistoryPage.lastPageStart(totalSize: 881, pageSize: 100), 781)
        XCTAssertEqual(PlexActivityHistoryPage.lastPageStart(totalSize: 5, pageSize: 100), 0)
        XCTAssertEqual(PlexActivityHistoryPage.lastPageStart(totalSize: 0, pageSize: 20), 0)
        XCTAssertEqual(PlexActivityHistoryPage.lastPageStart(totalSize: 881, pageSize: 0), 880,
                       "pageSize clamps to ≥ 1 — a nonsensical size can't push start past the container")
        XCTAssertEqual(PlexActivityHistoryPage.lastPageStart(totalSize: 881, pageSize: -5), 880)
    }

    func testHistoryQueryPairs() {
        func pairs(_ query: [(String, String?)]) -> [String: String] {
            var result: [String: String] = [:]
            for (name, value) in query { result[name] = value ?? "" }
            return result
        }
        XCTAssertEqual(pairs(PlexServerClient.activityHistoryQuery(start: 781, size: 100, accountID: nil)),
                       ["X-Plex-Container-Start": "781", "X-Plex-Container-Size": "100"])
        XCTAssertEqual(pairs(PlexServerClient.activityHistoryQuery(start: 0, size: 20, accountID: "123456789")),
                       ["X-Plex-Container-Start": "0", "X-Plex-Container-Size": "20",
                        "accountID": "123456789"])
        XCTAssertEqual(pairs(PlexServerClient.activityHistoryQuery(start: 0, size: 20, accountID: "")),
                       ["X-Plex-Container-Start": "0", "X-Plex-Container-Size": "20"],
                       "an empty filter is omitted, not sent blank")
    }

    // MARK: - Client flow (stubbed transport)

    private func queryItems(_ url: URL) -> [String: String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [:] }
        var result: [String: String] = [:]
        for item in components.queryItems ?? [] { result[item.name] = item.value ?? "" }
        return result
    }

    func testRecentActivityHistoryProbesThenFetchesLastPage() async throws {
        StubURLProtocol.box.defaultResponse = (200, data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"99","viewedAt":100}],"totalSize":881}}
        """))
        let client = makeClient()
        let page = try await client.recentActivityHistory(size: 100)

        let requests = StubURLProtocol.box.requests
        XCTAssertEqual(requests.count, 2, "a totalSize probe + the last full page")
        for request in requests {
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.path.hasSuffix("/status/sessions/history/all"), "read-only history endpoint")
        }
        let first = try XCTUnwrap(requests.first?.url)
        let firstQuery = queryItems(first)
        XCTAssertEqual(firstQuery["X-Plex-Container-Start"], "0")
        XCTAssertEqual(firstQuery["X-Plex-Container-Size"], "1")
        let second = try XCTUnwrap(requests.last?.url)
        let secondQuery = queryItems(second)
        XCTAssertEqual(secondQuery["X-Plex-Container-Start"], "781", "lastPageStart(881, 100)")
        XCTAssertEqual(secondQuery["X-Plex-Container-Size"], "100")
        XCTAssertEqual(page.totalSize, 881)
        XCTAssertEqual(page.rows.count, 1)
    }

    func testRecentActivityHistoryClampsNonsensicalSize() async throws {
        StubURLProtocol.box.defaultResponse = (200, data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"99","viewedAt":100}],"totalSize":881}}
        """))
        let client = makeClient()
        _ = try await client.recentActivityHistory(size: 0)
        let second = try XCTUnwrap(StubURLProtocol.box.requests.last?.url)
        let secondQuery = queryItems(second)
        XCTAssertEqual(secondQuery["X-Plex-Container-Start"], "880", "lastPageStart(881, clamped 1)")
        XCTAssertEqual(secondQuery["X-Plex-Container-Size"], "1", "the request size clamps too, not just the offset")
    }

    func testActivityRequestsCarryBearerInHeaderOnly() async throws {
        StubURLProtocol.box.defaultResponse = (200, data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"20042","title":"Drummer Boy","type":"movie",
         "viewOffset":100,"duration":200,
         "User":{"id":"123456789","title":"User B"},
         "Player":{"state":"playing","userID":123456789,"device":"Sample Device",
                   "platform":"Android","product":"Plex for Android (TV)"},
         "Session":{"id":"session-1","bandwidth":100,"location":"lan"}}]}}
        """))
        let client = makeClient()
        let sessions = try await client.activitySessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.user?.title, "User B")
        XCTAssertEqual(sessions.first?.player?.userID, "123456789")
        XCTAssertEqual(sessions.first?.progressFraction, 0.5)

        _ = try await client.activityHistory(start: 0, size: 20, accountID: "123456789")

        for request in StubURLProtocol.box.requests {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
            XCTAssertFalse(url.absoluteString.contains(secretToken),
                           "the bearer never rides in the URL")
        }
    }

    func testEpisodeLineRendersShowAndSeasonEpisode() throws {
        let row = try PlexJSON.decode(PlexActivityHistoryRow.self, from: data("""
        {"ratingKey":"1142","type":"episode","grandparentTitle":"Star Trek: The Next Generation",
         "parentIndex":4,"index":11}
        """))
        XCTAssertEqual(row.episodeLine, "Star Trek: The Next Generation · S4 · E11")
        let movie = try PlexJSON.decode(PlexActivityHistoryRow.self, from: data("{\"ratingKey\":\"1\",\"type\":\"movie\"}"))
        XCTAssertNil(movie.episodeLine)
    }

    func testSessionRowIdentityStaysDistinctForSameItemInTwoSessions() throws {
        // The core "watching now" case: two devices playing one item at once
        // must not collide in SwiftUI diffing (verifier fix round).
        let response = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data("""
        {"MediaContainer":{"Metadata":[
          {"ratingKey":"20042","title":"Drummer Boy","Session":{"id":"session-a"}},
          {"ratingKey":"20042","title":"Drummer Boy","Session":{"id":"session-b"}}]}}
        """))
        let rows = response.container.rows
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.id), ["session-a", "session-b"])
        XCTAssertNotEqual(rows[0].id, rows[1].id)
        // Fallback: no Session dict → ratingKey identity.
        let fallback = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"20042"}]}}
        """))
        XCTAssertEqual(fallback.container.rows.first?.id, "20042")
    }
}
