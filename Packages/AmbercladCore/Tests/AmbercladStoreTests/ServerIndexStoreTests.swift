import XCTest
@testable import AmbercladStore

/// Schema v4 (2026-12-30 perf option 2): persisted server GUID index —
/// fresh/TTL reads, per-server isolation, atomic replace.
final class ServerIndexStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-server-index-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeStore() throws -> SQLiteServerIndexStore {
        try SQLiteServerIndexStore(path: tempDir.appendingPathComponent("amberclad.sqlite").path)
    }

    func testReplaceReadsBackAndIsolatesServers() async throws {
        let store = try makeStore()
        let now = Int(Date().timeIntervalSince1970)
        try await store.replace(serverID: "s1", index: ["plex://movie/a": "11", "plex://show/b": "21"],
                                fetchedAt: now)
        try await store.replace(serverID: "s2", index: ["plex://movie/x": "99"], fetchedAt: now)
        let first = try await store.index(serverID: "s1", maxAgeSeconds: 3600)
        XCTAssertEqual(first, ["plex://movie/a": "11", "plex://show/b": "21"])
        let second = try await store.index(serverID: "s2", maxAgeSeconds: 3600)
        XCTAssertEqual(second, ["plex://movie/x": "99"])
        await store.close()
    }

    func testStaleScanMissesAndFreshReplaceSupersedes() async throws {
        let store = try makeStore()
        let now = Int(Date().timeIntervalSince1970)
        try await store.replace(serverID: "s1", index: ["plex://movie/a": "11"], fetchedAt: now - 10_000)
        let stale = try await store.index(serverID: "s1", maxAgeSeconds: 3600)
        XCTAssertNil(stale, "a scan older than the TTL is a miss")
        try await store.replace(serverID: "s1", index: ["plex://movie/a": "12", "plex://movie/b": "13"],
                                fetchedAt: now)
        let fresh = try await store.index(serverID: "s1", maxAgeSeconds: 3600)
        XCTAssertEqual(fresh, ["plex://movie/a": "12", "plex://movie/b": "13"],
                       "the fresh scan fully replaces the stale one")
        await store.close()
    }

    func testEmptyScanAndMissingServerReadBackAsNil() async throws {
        let store = try makeStore()
        let now = Int(Date().timeIntervalSince1970)
        try await store.replace(serverID: "s1", index: [:], fetchedAt: now)
        let empty = try await store.index(serverID: "s1", maxAgeSeconds: 3600)
        XCTAssertNil(empty, "an empty scan stores no rows and rescans cheaply")
        let missing = try await store.index(serverID: "missing", maxAgeSeconds: 3600)
        XCTAssertNil(missing)
        await store.close()
    }
}