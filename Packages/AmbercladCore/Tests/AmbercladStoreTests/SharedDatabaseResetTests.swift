import XCTest
@testable import AmbercladStore
@testable import SyncKit
@testable import DownloadsKit

/// The app's sync, downloads, watchlist and GUID-index stores share one SQLite
/// file. This integration test exercises the primitive reset sequence used by
/// the app coordinators: close every handle, delete the file and sidecars, then
/// reopen every schema without retaining an unlinked connection.
final class SharedDatabaseResetTests: XCTestCase {
    func testCloseDeleteAndReopenEverySharedStore() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("AmbercladSharedReset-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directory) }
        let database = directory.appendingPathComponent("amberclad.sqlite")
        let path = database.path

        let sync = try SQLiteSyncStore(path: path)
        let downloads = try SQLiteDownloadsStore(path: path)
        let watchlist = try SQLiteWatchlistStore(path: path)
        let serverIndex = try SQLiteServerIndexStore(path: path)
        await sync.close()
        await downloads.close()
        await watchlist.close()
        await serverIndex.close()

        let scope = SyncScope(serverID: "server-test", userID: "user-test")
        do {
            _ = try await sync.rows(scope: scope)
            XCTFail("a closed sync handle must not remain usable")
        } catch {
            // Expected: the old connection was closed before unlinking.
        }

        for suffix in ["", "-wal", "-shm"] {
            let candidate = path + suffix
            if fileManager.fileExists(atPath: candidate) {
                try fileManager.removeItem(atPath: candidate)
            }
        }

        let reopenedSync = try SQLiteSyncStore(path: path)
        let reopenedDownloads = try SQLiteDownloadsStore(path: path)
        let reopenedWatchlist = try SQLiteWatchlistStore(path: path)
        let reopenedServerIndex = try SQLiteServerIndexStore(path: path)
        let rows = try await reopenedSync.rows(scope: scope)
        let records = try await reopenedDownloads.records(
            scope: DownloadScope(serverID: scope.serverID, userID: scope.userID))
        let items = try await reopenedWatchlist.items(userID: scope.userID)
        let index = try await reopenedServerIndex.index(serverID: scope.serverID, maxAgeSeconds: 3600)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(records.isEmpty)
        XCTAssertTrue(items.isEmpty)
        XCTAssertNil(index)

        await reopenedSync.close()
        await reopenedDownloads.close()
        await reopenedWatchlist.close()
        await reopenedServerIndex.close()
    }
}
