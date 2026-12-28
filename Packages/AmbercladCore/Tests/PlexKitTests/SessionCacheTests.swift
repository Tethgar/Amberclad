import XCTest
@testable import PlexKit

/// Phase 6 Step 5: the offline session cache — round-trip, atomic write,
/// corrupt/missing → nil, and the structural guarantee that no token ever
/// rides in the cached JSON (PLAN §7 Step 5).
final class SessionCacheTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-session-cache-tests-\(UUID().uuidString)",
                                   isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeStore(name: String = "session.json") -> SessionCacheStore {
        SessionCacheStore(url: tempDir.appendingPathComponent(name))
    }

    /// A fixed timestamp keeps the Date round-trip exact.
    private let savedAt = Date(timeIntervalSince1970: 1_700_000_000)

    private func sampleSession() -> CachedSession {
        CachedSession(
            account: CachedAccount(id: "123456787", title: "Owner", friendlyName: "owner@home",
                                   email: "owner@example.com", home: true, homeAdmin: true,
                                   guest: false, plexPass: true),
            servers: [
                CachedServer(id: "Living Room", name: "Living Room", provides: "server,player",
                             owned: true, presence: true, publicAddress: nil,
                             connections: [
                                 CachedConnection(address: "172-16-0-1", port: 32400,
                                                  protocolField: "https",
                                                  uri: "https://172-16-0-1.x.plex.direct:32400",
                                                  local: true),
                                 CachedConnection(address: "203.0.113.9", port: 32400,
                                                  protocolField: "https",
                                                  uri: "https://203.0.113.9:32400",
                                                  local: false),
                             ]),
                CachedServer(id: "Studio", name: "Studio", provides: "server",
                             owned: false, presence: false, publicAddress: "203.0.113.10",
                             connections: []),
            ],
            homeUsers: [
                CachedHomeUser(id: "1", title: "Owner", guest: false, homeAdmin: true,
                               email: "owner@example.com", username: "owner"),
                CachedHomeUser(id: "2", title: "Guest", guest: true, homeAdmin: false,
                               email: nil, username: nil),
            ],
            sections: [
                CachedSection(key: "2", title: "Movies", type: "movie", uuid: "sec-movies",
                              scanning: false, agent: nil),
            ],
            activeServerID: "Living Room",
            lastBaseURL: "https://172-16-0-1.x.plex.direct:32400",
            savedAt: savedAt)
    }

    // MARK: - Round trip

    func testSaveLoadRoundTripPreservesEverything() throws {
        let store = makeStore()
        let session = sampleSession()
        try store.save(session)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded, session)
        XCTAssertEqual(loaded.savedAt, savedAt)
        XCTAssertEqual(loaded.servers.count, 2)
        XCTAssertEqual(loaded.servers.first?.connections.count, 2)
        XCTAssertEqual(loaded.activeServerID, "Living Room")
        XCTAssertEqual(loaded.lastBaseURL, "https://172-16-0-1.x.plex.direct:32400")
    }

    func testSaveOverwritesPreviousSessionAtomically() throws {
        let store = makeStore()
        try store.save(sampleSession())
        var newer = sampleSession()
        newer.activeServerID = "Studio"
        newer.savedAt = Date(timeIntervalSince1970: 1_700_000_100)
        try store.save(newer)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.activeServerID, "Studio")
        XCTAssertEqual(loaded.savedAt, Date(timeIntervalSince1970: 1_700_000_100))
    }

    func testSaveCreatesMissingParentDirectories() throws {
        let nested = tempDir.appendingPathComponent("a/b/c/session.json")
        let store = SessionCacheStore(url: nested)
        try store.save(sampleSession())
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.path))
        XCTAssertEqual(store.load(), sampleSession())
    }

    func testRemoveDeletesTheFile() throws {
        let store = makeStore()
        try store.save(sampleSession())
        store.remove()
        XCTAssertNil(store.load())
        store.remove() // missing file is not an error
    }

    // MARK: - Missing / corrupt

    func testMissingFileLoadsNil() {
        XCTAssertNil(makeStore().load())
    }

    func testCorruptFileLoadsNil() throws {
        try Data("not-a-cached-session".utf8).write(to: makeStore().url)
        XCTAssertNil(makeStore().load())
    }

    func testTruncatedJSONLoadsNil() throws {
        let store = makeStore()
        try store.save(sampleSession())
        let data = try Data(contentsOf: store.url)
        try data.dropLast(20).write(to: store.url) // cut the JSON short
        XCTAssertNil(store.load())
    }

    // MARK: - No token in the cache (structural guarantee)

    func testCachedJSONContainsNoTokenSentinel() throws {
        // A live resource carries the token; the cache DTO has no token field,
        // so the sentinel must never appear in the written bytes.
        let sentinel = "SENTINEL-server-token-do-not-cache"
        let resource = PlexResource(name: "Living Room", provides: "server", presence: true,
                                    owned: true, accessToken: sentinel,
                                    connections: [], publicAddress: nil, home: nil, ownerId: nil)
        let cached = CachedServer(id: resource.id, name: resource.name, provides: resource.provides,
                                  owned: resource.owned, presence: resource.presence,
                                  publicAddress: resource.publicAddress,
                                  connections: resource.connections.map {
                                      CachedConnection(address: $0.address, port: $0.port,
                                                       protocolField: $0.protocolField,
                                                       uri: $0.uri, local: $0.local)
                                  })
        let session = CachedSession(account: nil, servers: [cached], homeUsers: [],
                                    sections: [], activeServerID: cached.id,
                                    lastBaseURL: nil, savedAt: savedAt)
        let store = makeStore()
        try store.save(session)
        let raw = try Data(contentsOf: store.url)
        let text = String(data: raw, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains(sentinel), "tokens must never ride in the session cache")
        XCTAssertFalse(text.lowercased().contains("accesstoken"))
        // Round-trip still works without a token.
        XCTAssertEqual(store.load(), session)
    }

    // MARK: - Conversion helpers

    func testConversionHelpersRebuildLiveModels() throws {
        let session = sampleSession()
        let server = try XCTUnwrap(session.servers.first)
        let rebuilt = server.toServer(accessToken: "server-token")
        XCTAssertEqual(rebuilt.id, server.id)
        XCTAssertEqual(rebuilt.name, server.name)
        XCTAssertEqual(rebuilt.accessToken, "server-token")
        XCTAssertEqual(rebuilt.connections.count, server.connections.count)
        // Candidate ranking + primary base URL survive the cache round trip.
        XCTAssertEqual(rebuilt.primaryBaseURL?.absoluteString,
                       "https://172-16-0-1.x.plex.direct:32400")
        let account = try XCTUnwrap(session.account).toAccount()
        XCTAssertEqual(account.id, "123456787")
        XCTAssertEqual(account.plexPass, true)
        let user = try XCTUnwrap(session.homeUsers.first).toHomeUser()
        XCTAssertEqual(user.title, "Owner")
        let section = try XCTUnwrap(session.sections.first).toSection()
        XCTAssertEqual(section.sectionID, 2)
    }
}
