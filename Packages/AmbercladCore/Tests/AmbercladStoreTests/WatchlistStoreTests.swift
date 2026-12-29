import XCTest
import PlexKit
@testable import AmbercladStore

final class WatchlistStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-watchlist-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func makeStore() throws -> SQLiteWatchlistStore {
        try SQLiteWatchlistStore(path: tempDir.appendingPathComponent("amberclad.sqlite").path)
    }

    private func item(_ key: String, type: String = "movie") throws -> PlexMetadata {
        try JSONDecoder().decode(PlexMetadata.self, from: Data("""
        {"ratingKey":"\(key)","guid":"plex://\(type)/\(key)","type":"\(type)","title":"Item \(key)","year":2024,
         "thumb":"https://metadata-static.plex.tv/sample/\(key).jpg"}
        """.utf8))
    }

    func testReplaceReadsBackInOrderAndRoundTripsMetadata() async throws {
        let store = try makeStore()
        let rows = [
            WatchlistCachedItem(userID: "owner", item: try item("k1"), serverID: "s1",
                                serverRatingKey: "100", position: 0, updatedAt: 10),
            WatchlistCachedItem(userID: "owner", item: try item("k2", type: "show"), serverID: "s1",
                                serverRatingKey: nil, position: 1, updatedAt: 10),
        ]
        try await store.replace(userID: "owner", items: rows)
        let fetched = try await store.items(userID: "owner")
        XCTAssertEqual(fetched, rows)
        XCTAssertEqual(fetched[0].item.guid, "plex://movie/k1")
        XCTAssertEqual(fetched[1].item.thumb, "https://metadata-static.plex.tv/sample/k2.jpg")
        await store.close()
    }

    func testReplaceSwapsFullListAndIsolatesProfiles() async throws {
        let store = try makeStore()
        try await store.replace(userID: "owner", items: [
            WatchlistCachedItem(userID: "owner", item: try item("a"), position: 0, updatedAt: 1),
            WatchlistCachedItem(userID: "owner", item: try item("b"), position: 1, updatedAt: 1),
        ])
        try await store.replace(userID: "kid", items: [
            WatchlistCachedItem(userID: "kid", item: try item("c"), position: 0, updatedAt: 2),
        ])
        try await store.replace(userID: "owner", items: [
            WatchlistCachedItem(userID: "owner", item: try item("b"), position: 0, updatedAt: 3),
        ])
        let ownerItems = try await store.items(userID: "owner")
        let kidItems = try await store.items(userID: "kid")
        XCTAssertEqual(ownerItems.map(\.item.ratingKey), ["b"])
        XCTAssertEqual(kidItems.map(\.item.ratingKey), ["c"])
        await store.close()
    }

    func testRemoveAndWipeAreScoped() async throws {
        let store = try makeStore()
        for user in ["owner", "kid"] {
            try await store.replace(userID: user, items: [
                WatchlistCachedItem(userID: user, item: try item("\(user)-1"), position: 0, updatedAt: 1),
                WatchlistCachedItem(userID: user, item: try item("\(user)-2"), position: 1, updatedAt: 1),
            ])
        }
        try await store.remove(userID: "owner", ratingKey: "owner-1")
        let ownerAfterRemove = try await store.items(userID: "owner")
        let kidBeforeWipe = try await store.items(userID: "kid")
        XCTAssertEqual(ownerAfterRemove.map(\.item.ratingKey), ["owner-2"])
        XCTAssertEqual(kidBeforeWipe.count, 2)
        try await store.wipe(userID: "owner")
        let ownerAfterWipe = try await store.items(userID: "owner")
        let kidAfterWipe = try await store.items(userID: "kid")
        XCTAssertTrue(ownerAfterWipe.isEmpty)
        XCTAssertEqual(kidAfterWipe.count, 2)
        await store.close()
    }
}
