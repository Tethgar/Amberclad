import XCTest
@testable import PlexKit

/// Person-page increment (2026-12-31): the three route shapes decode the
/// captured wire files in `docs/person-page/` directly (a missing/corrupt
/// fixture fails the test), the clients send the documented contracts with
/// the token header-only (including credits pagination continuation and the
/// PMS `/media` route through `PlexServerClient`), and the pure policy
/// (roles line, life line, most-recent-first ordering, GUID-tail badge
/// joins) is pinned.
final class PlexPersonTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func fixture(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw PlexAPIError.decoding("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    // MARK: - Stubbed session (route-contract tests)

    private var session: URLSession!
    private let identity = PlexIdentity(clientIdentifier: "test-client",
                                        productName: "AmbercladTest",
                                        productVersion: "0.0.1",
                                        platform: "Mac",
                                        platformVersion: "26.4",
                                        deviceName: "Test Mac",
                                        deviceVendor: "Apple")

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

    private func client() -> PlexPersonClient {
        PlexPersonClient(identity: identity,
                         baseURL: URL(string: "https://discover.provider.test")!,
                         session: session)
    }

    // MARK: - Bio fixture

    func testBioFixtureDecode() throws {
        let bio = try XCTUnwrap(try PlexPersonClient.parseBio(
            fixture("docs/person-page/discover-person-bio.json")))
        XCTAssertEqual(bio.name, "Matt Reeves")
        XCTAssertNotNil(bio.thumb?.hasPrefix("https://"), "headshot is an absolute public URL")
        XCTAssertFalse((bio.summary ?? "").isEmpty, "full biography text")
        XCTAssertEqual(bio.bornAt, "1966-04-27", "YYYY-MM-DD strings (verified live)")
        XCTAssertNil(bio.diedAt)
        XCTAssertEqual(bio.birthPlace, "Rockville Center, New York, USA")
        XCTAssertEqual(bio.knownFor, "Directing")

        let creditTypes = try XCTUnwrap(bio.creditTypes)
        XCTAssertGreaterThanOrEqual(creditTypes.count, 5)
        let counts = creditTypes.compactMap(\.count)
        XCTAssertEqual(counts, counts.sorted(by: >), "wire order is count-descending")
        XCTAssertTrue(creditTypes.contains { $0.title == "Director" && $0.count == 43 })

        let external = try XCTUnwrap(bio.external)
        XCTAssertFalse(external.isEmpty)
        XCTAssertTrue(external.allSatisfy { ($0.url ?? "").hasPrefix("https://") })
        XCTAssertTrue(external.contains { $0.source == "instagram" })
    }

    func testBioEmptyContainerIsNilNotError() throws {
        // Unknown persons answer 200 totalSize:0 with no rows — "no Discover
        // entry", never a throw (community-documented; wall-blocked live).
        let empty = #"{"MediaContainer":{"size":0,"totalSize":0}}"#
        XCTAssertNil(try PlexPersonClient.parseBio(Data(empty.utf8)))
    }

    // MARK: - Credits fixture

    func testCreditsFixtureDecode() throws {
        let groups = try PlexPersonClient.parseCredits(
            fixture("docs/person-page/discover-person-credits.json"))
        XCTAssertEqual(groups.count, 7, "seven role groups verified live")
        XCTAssertEqual(Set(groups.map(\.title)), [
            "Director", "Producer", "Writer", "Actor", "Appearances", "Editor", "Additional Credits",
        ])
        XCTAssertEqual(groups.map(\.type), [
            "director", "producer", "writer", "actor", "appeared", "editor", "other",
        ], "open-string type values; display groups by title")
        let totalCredits = groups.reduce(0) { $0 + $1.credits.count }
        XCTAssertEqual(totalCredits, 54, "14+19+8+1+9+1+2 at container size 100")

        let director = try XCTUnwrap(groups.first { $0.title == "Director" })
        let row = try XCTUnwrap(director.credits.first)
        XCTAssertEqual(row.ratingKey.count, 24, "hex Discover id — the badge join key")
        XCTAssertTrue(row.ratingKey.allSatisfy { $0.isHexDigit })
        XCTAssertTrue(row.thumb?.hasPrefix("https://") ?? false)
        XCTAssertTrue(["movie", "show"].contains(row.type ?? ""))
        XCTAssertNotNil(row.year)
        XCTAssertNotNil(row.title)
    }

    func testCreditsToleratesMetadataContainerKey() throws {
        // Community DTOs accept `Metadata` where the live server sends
        // `CreditGroup` — the decoder stays tolerant of both.
        let alt = #"{"MediaContainer":{"size":1,"Metadata":[{"title":"Director","type":"director","Credit":[{"order":0,"Metadata":{"ratingKey":"aaaabbbbccccddddeeeeffff","title":"T","type":"movie"}}]}]}}"#
        let groups = try PlexPersonClient.parseCredits(Data(alt.utf8))
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.credits.first?.title, "T")
    }

    func testCreditsArrayShapedMetadataTolerated() throws {
        let alt = #"{"MediaContainer":{"CreditGroup":[{"title":"Actor","Credit":[{"Metadata":[{"ratingKey":"x1","title":"T"}]}]}]}}"#
        let groups = try PlexPersonClient.parseCredits(Data(alt.utf8))
        XCTAssertEqual(groups.first?.credits.first?.title, "T")
    }

    // MARK: - PMS media fixture

    func testPersonMediaFixtureDecode() throws {
        let data = try fixture("docs/person-page/pms-person-media.json")
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        let rows = try XCTUnwrap(response.container.metadata)
        XCTAssertEqual(rows.count, 5, "Elias Koteas: 1 movie + 4 shows in one cross-section call")
        let types = Set(rows.map(\.type))
        XCTAssertEqual(types, ["movie", "show"], "group rows by type; viewGroup is unreliable")

        let movie = try XCTUnwrap(rows.first { $0.type == "movie" })
        XCTAssertEqual(movie.title, "Let Me In")
        XCTAssertTrue(movie.thumb?.hasPrefix("/library/metadata/") ?? false,
                      "local thumbs are server-relative paths")
        // Rows carry their own plex:// guids (an early probe misread this as
        // null via a case-sensitive key lookup) — the badge join uses the
        // guid tail directly, no full GUID-index scan needed on this page.
        XCTAssertEqual(movie.guid, "plex://movie/5d776875fb0d55001f510da7")
        let show = try XCTUnwrap(rows.first { $0.type == "show" })
        XCTAssertTrue(show.guid?.hasPrefix("plex://show/") ?? false)

        // People arrays arrive trimmed to bare {tag} samples (Let Me In's
        // visible cast is truncated to 3; the person's credit itself lives
        // server-side): character names absent, Director = Matt Reeves.
        let directorTags = movie.director?.compactMap(\.displayName) ?? []
        XCTAssertEqual(directorTags, ["Matt Reeves"])
        XCTAssertNil(movie.director?.first?.character, "trimmed crew entries carry no role string")
        let roleTags = movie.role?.compactMap(\.displayName) ?? []
        XCTAssertTrue(roleTags.contains("Kodi Smit-McPhee"))
        XCTAssertNil(movie.role?.first?.character, "trimmed cast entries carry no character")
    }

    // MARK: - Route contracts (stubbed session)

    func testBioSendsTokenHeaderOnlyAndJSONAccept() async throws {
        StubURLProtocol.box.defaultResponse = (200, try fixture("docs/person-page/discover-person-bio.json"))
        let bio = try await client().personBio(tagKey: "5d77682de6d55c002040bab6", token: "profile-token")
        XCTAssertNotNil(bio)

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "discover.provider.test")
        XCTAssertEqual(request.url?.path, "/library/people/5d77682de6d55c002040bab6")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), "profile-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.url?.query, "no query on the bio route")
        XCTAssertFalse(request.url?.absoluteString.contains("profile-token") ?? true,
                       "token never rides in the URL")
    }

    func testCreditsSendsContainerParamsAndStopsOnPartialPage() async throws {
        StubURLProtocol.box.defaultResponse = (200, try fixture("docs/person-page/discover-person-credits.json"))
        let groups = try await client().personCredits(tagKey: "abc", token: "profile-token")
        XCTAssertEqual(groups.count, 7)

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.url?.path, "/library/people/abc/credits")
        let query = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url),
                                                resolvingAgainstBaseURL: false)?.queryItems)
        let params = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(params["X-Plex-Container-Start"], "0")
        XCTAssertEqual(params["X-Plex-Container-Size"], "100", "Plex Web's cloud page size")
        XCTAssertEqual(StubURLProtocol.box.requests.count, 1,
                       "a partial page (< size groups) ends the loop immediately")
    }

    func testPersonMediaRouteIsServerClientScoped() async throws {
        // The local route rides PlexServerClient (server token) — stub the
        // session and pin the real path + header-only token (replaces the
        // earlier string-literal-only pin — verifier m1, 2026-12-31).
        let server = PlexServerClient(baseURL: URL(string: "https://pms.test")!,
                                      token: "server-token",
                                      identity: identity,
                                      session: session)
        StubURLProtocol.box.defaultResponse = (200, try fixture("docs/person-page/pms-person-media.json"))
        let rows = try await server.personMedia(tagKey: "5d7768285af944001f1f6f16")
        XCTAssertEqual(rows.count, 5)

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.host, "pms.test")
        XCTAssertEqual(request.url?.path, "/library/people/5d7768285af944001f1f6f16/media")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), "server-token")
        XCTAssertFalse(request.url?.absoluteString.contains("server-token") ?? true,
                       "token never rides in the URL")
    }

    func testCreditsPaginationContinuesPastFullPage() async throws {
        // A FULL page (count == requested size) advances `start`; the next
        // partial page ends the loop. The single-partial-page test above
        // cannot exercise the continuation branch (verifier m1, 2026-12-31).
        func page(_ titles: [String]) -> Data {
            let groups = titles.map { title in
                "{\"title\":\"\(title)\",\"type\":\"other\",\"Credit\":[{\"Metadata\":{\"ratingKey\":\"k-\(title)\",\"title\":\"T\"}}]}"
            }
            return Data("{\"MediaContainer\":{\"size\":\(titles.count),\"CreditGroup\":[\(groups.joined(separator: ","))]}}".utf8)
        }
        StubURLProtocol.box.enqueue((200, page(["A", "B"])))
        StubURLProtocol.box.enqueue((200, page(["C"])))
        let groups = try await client().personCredits(tagKey: "abc", token: "profile-token", pageSize: 2)
        XCTAssertEqual(groups.compactMap(\.title), ["A", "B", "C"], "full + partial pages concatenate in wire order")
        XCTAssertEqual(StubURLProtocol.box.requests.count, 2)
        let starts = StubURLProtocol.box.requests.compactMap { request -> String? in
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "X-Plex-Container-Start" }?.value
        }
        XCTAssertEqual(starts, ["0", "2"], "start advances by the page size")
    }

    // MARK: - Policy

    func testRolesLineUsesFirstTwoCreditTypeTitles() throws {
        let bio = try PlexPersonClient.parseBio(fixture("docs/person-page/discover-person-bio.json"))
        XCTAssertEqual(PlexPersonSupport.rolesLine(bio), "Producer, Writer")
        XCTAssertNil(PlexPersonSupport.rolesLine(nil), "no bio → no roles line")

        let noRoles = PlexPersonBio(name: nil, thumb: nil, summary: nil, bornAt: nil, diedAt: nil,
                                    birthPlace: nil, knownFor: nil, creditTypes: [], external: nil)
        XCTAssertNil(PlexPersonSupport.rolesLine(noRoles))
    }

    func testLifeLineFormatsDateOnlyStringsInUTC() throws {
        // Both formatters are UTC-pinned: a local-timezone display formatter
        // shifts the calendar day one earlier west of UTC (verifier M1,
        // 2026-12-31 — this machine is UTC−5, so the pin is load-bearing).
        let bio = try PlexPersonClient.parseBio(fixture("docs/person-page/discover-person-bio.json"))
        XCTAssertEqual(PlexPersonSupport.lifeLine(bio),
                       "Born April 27, 1966 in Rockville Center, New York, USA")

        let withDeath = PlexPersonBio(name: "X", thumb: nil, summary: nil, bornAt: "1900-01-02",
                                      diedAt: "1980-12-31", birthPlace: nil, knownFor: nil,
                                      creditTypes: nil, external: nil)
        XCTAssertEqual(PlexPersonSupport.lifeLine(withDeath),
                       "Born January 2, 1900 · Died December 31, 1980")
        XCTAssertNil(PlexPersonSupport.lifeLine(nil))
    }

    func testMostRecentFirstOrdersByAvailableThenYearStably() throws {
        // PlexMetadata decodes from the wire only (no public initializer);
        // minimal JSON snippets keep the ordering policy test focused.
        func item(_ ratingKey: String, _ available: String?, _ year: Int?) throws -> PlexMetadata {
            var fields = ["\"ratingKey\":\"\(ratingKey)\""]
            if let available { fields.append("\"originallyAvailableAt\":\"\(available)\"") }
            if let year { fields.append("\"year\":\(year)") }
            return try PlexJSON.decode(PlexMetadata.self,
                                       from: Data("{\(fields.joined(separator: ","))}".utf8))
        }
        let ordered = PlexPersonSupport.mostRecentFirst(try [
            item("a", "2010-10-01", 2010),
            item("b", "2028-02-17T00:00:00.000Z", 2028),
            item("c", nil, 1999),
            item("d", "garbage", 2005),
            item("e", nil, nil),
        ])
        XCTAssertEqual(ordered.map(\.ratingKey), ["b", "a", "d", "c", "e"],
                       "date wins; year proxy for date-less; unknowns last; ties keep wire order")
    }

    func testPlexTailIndexAndBadgeJoin() throws {
        let index = [
            "plex://movie/5d77682de6d55c002040bab6": "1169",
            "plex://show/6000abcd0000abcd0000ef01": "2001",
            "com.plexapp.agents.imdb://tt0468569?lang=en": "3002",
            "tvdb://71123": "3003",
        ]
        let tails = PlexPersonSupport.plexTailIndex(index)
        XCTAssertEqual(tails, [
            "5d77682de6d55c002040bab6": "1169",
            "6000abcd0000abcd0000ef01": "2001",
        ], "non-plex guids carry no Discover hex and are skipped")

        XCTAssertEqual(PlexPersonSupport.localRatingKey(creditRatingKey: "5d77682de6d55c002040bab6",
                                                        tailIndex: tails), "1169")
        XCTAssertNil(PlexPersonSupport.localRatingKey(creditRatingKey: "ffffffffffffffffffffffff",
                                                      tailIndex: tails),
                     "unmatched global rows simply get no badge")
        XCTAssertNil(PlexPersonSupport.localRatingKey(creditRatingKey: "  ", tailIndex: tails))
    }
}