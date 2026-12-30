import XCTest
@testable import AmbercladStore
import SyncKit
import PlexKit
import DownloadsKit

/// Phase 4 Step 5: schema versioning — fresh migrate, idempotent reopen,
/// future schema refused without writes, corrupt database surfaced.
/// Phase 6 Step 3: the schema became v2 (additive downloads tables); the
/// watchlist cache added v3 (`watchlist_cache`); the persisted server GUID
/// index added v4 (`server_guid_index`). These tests assert the current
/// shape and v1→current data preservation.
final class MigrationTests: XCTestCase {
    /// The eight tables a fully migrated database contains.
    private let allTables: Set<String> = ["sync_sessions", "sync_outbox", "watch_state",
                                          "local_history", "downloads", "download_queue_state",
                                          "watchlist_cache", "server_guid_index"]
    private func makeTempDatabasePath() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-migration-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("amberclad.sqlite").path
    }

    private func tableNames(at path: String) throws -> Set<String> {
        let connection = try SQLiteConnection(path: path)
        defer { connection.close() }
        let statement = try connection.prepare(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        )
        defer { statement.finalize() }
        var names = Set<String>()
        while try statement.step() {
            if let name = statement.columnText(0) { names.insert(name) }
        }
        return names
    }

    private func indexNames(at path: String) throws -> Set<String> {
        let connection = try SQLiteConnection(path: path)
        defer { connection.close() }
        let statement = try connection.prepare(
            "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%'"
        )
        defer { statement.finalize() }
        var names = Set<String>()
        while try statement.step() {
            if let name = statement.columnText(0) { names.insert(name) }
        }
        return names
    }

    private func userVersion(at path: String) throws -> Int {
        let connection = try SQLiteConnection(path: path)
        defer { connection.close() }
        return try connection.userVersion()
    }

    func testFreshDatabaseMigratesToCurrentVersion() async throws {
        let path = makeTempDatabasePath()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))

        let store = try SQLiteSyncStore(path: path)
        await store.close()

        XCTAssertEqual(try userVersion(at: path), 4, "fresh database is migrated to schema version 4")
        let tables = try tableNames(at: path)
        XCTAssertEqual(tables, allTables, "exactly the four v1 tables, the two v2 downloads tables, the v3 watchlist_cache and the v4 server_guid_index exist")
        let indexes = try indexNames(at: path)
        for expected in ["idx_sessions_scope", "idx_outbox_scope", "idx_outbox_key",
                         "idx_watch_recent", "idx_history_scope", "idx_history_completed_once",
                         "idx_downloads_unique", "idx_downloads_status", "idx_downloads_section",
                         "idx_watchlist_position"] {
            XCTAssertTrue(indexes.contains(expected), "missing index \(expected): \(indexes)")
        }

        // The partial unique index enforces one completed event per session at the schema level.
        let schemaConnection = try SQLiteConnection(path: path)
        defer { schemaConnection.close() }
        let indexSQL = try schemaConnection.prepare(
            "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'idx_history_completed_once'"
        )
        defer { indexSQL.finalize() }
        XCTAssertTrue(try indexSQL.step())
        let sql = try XCTUnwrap(indexSQL.columnText(0))
        XCTAssertTrue(sql.contains("UNIQUE"))
        XCTAssertTrue(sql.contains("WHERE event = 'completed'"))
        XCTAssertTrue(sql.contains("session_id IS NOT NULL"))

        // WAL journal mode was applied to the database file.
        let pragma = try schemaConnection.prepare("PRAGMA journal_mode")
        defer { pragma.finalize() }
        XCTAssertTrue(try pragma.step())
        XCTAssertEqual(pragma.columnText(0)?.lowercased(), "wal")
    }

    func testMigrationIsIdempotentOnReopen() async throws {
        let path = makeTempDatabasePath()
        let scope = SyncScope(serverID: "server-1", userID: "123456787")
        let row = OutboxRow(rowID: "row-1", sessionID: nil, scope: scope, ratingKey: "1142",
                            kind: .timeline, status: .pending,
                            payload: .timeline(TimelineReport(ratingKey: "1142", state: "playing",
                                                              timeMs: 1_000, durationMs: 2_000,
                                                              updated: 100, offline: false)),
                            eventEpoch: 100, commandID: 1, createdAt: 100, updatedAt: 100)
        let mirror = WatchStateRow(scope: scope, ratingKey: "1142", positionMs: 1_000,
                                   durationMs: 2_000, watched: false, playCount: 0,
                                   localUpdatedAt: 100, source: .playback, pending: true,
                                   title: "The Crossing")
        let entry = HistoryEntry(scope: scope, ratingKey: "1142", title: "The Crossing",
                                 event: .started, occurredAt: 100)

        let first = try SQLiteSyncStore(path: path)
        _ = try await first.commit(SyncCommit(upsertRows: [row], upsertMirror: [mirror],
                                              history: [entry]))
        await first.close()

        // Reopen twice; the migration is a no-op at the current version and data is intact.
        let second = try SQLiteSyncStore(path: path)
        let secondRows = try await second.rows(scope: scope)
        await second.close()
        let third = try SQLiteSyncStore(path: path)
        let thirdRows = try await third.rows(scope: scope)
        let thirdMirror = try await third.mirror(scope: scope, ratingKey: "1142")
        let thirdHistory = try await third.history(scope: scope, includeDeleted: false, limit: nil)
        await third.close()

        XCTAssertEqual(try userVersion(at: path), 4)
        XCTAssertEqual(secondRows.count, 1)
        XCTAssertEqual(thirdRows, secondRows, "reopen preserves rows exactly")
        XCTAssertEqual(thirdMirror?.title, "The Crossing")
        XCTAssertEqual(thirdHistory.count, 1)
        XCTAssertEqual(thirdHistory.first?.event, .started)
        XCTAssertEqual(try tableNames(at: path), allTables)

        // Running the migration directly again is also a no-op.
        let connection = try SQLiteConnection(path: path)
        defer { connection.close() }
        XCTAssertNoThrow(try SQLiteMigrations.migrate(connection))
        XCTAssertEqual(try connection.userVersion(), 4)
    }

    /// A v1 database with sync rows migrates forward to the current schema in
    /// place, preserving every sync row and leaving the new tables empty.
    func testV1DatabaseMigratesToCurrentVersionPreservingData() async throws {
        let path = makeTempDatabasePath()
        let scope = SyncScope(serverID: "server-1", userID: "123456787")
        // DownloadsKit and SyncKit each define their own scope value type with
        // the same server/user pair; the downloads store takes a DownloadScope.
        let downloadScope = DownloadScope(serverID: "server-1", userID: "123456787")

        // Build a v1 database by hand: v1 statements, version 1, sync data.
        let raw = try SQLiteConnection(path: path)
        for statement in SQLiteMigrations.version1Statements {
            try raw.execute(statement)
        }
        try raw.setUserVersion(1)
        let mirrorInsert = try raw.prepare(
            "INSERT INTO watch_state (server_id, user_uuid, rating_key, position_ms, duration_ms, watched, play_count, local_updated_at, source, title) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
        )
        mirrorInsert.bind(1, scope.serverID)
        mirrorInsert.bind(2, scope.userID)
        mirrorInsert.bind(3, "1142")
        mirrorInsert.bind(4, 1_000)
        mirrorInsert.bind(5, 2_000)
        mirrorInsert.bind(6, 0)
        mirrorInsert.bind(7, 0)
        mirrorInsert.bind(8, 100)
        mirrorInsert.bind(9, "playback")
        mirrorInsert.bind(10, "The Crossing")
        _ = try mirrorInsert.step()
        let historyInsert = try raw.prepare(
            "INSERT INTO local_history (server_id, user_uuid, rating_key, event, occurred_at) VALUES (?, ?, ?, ?, ?)"
        )
        historyInsert.bind(1, scope.serverID)
        historyInsert.bind(2, scope.userID)
        historyInsert.bind(3, "1142")
        historyInsert.bind(4, "started")
        historyInsert.bind(5, 100)
        _ = try historyInsert.step()
        raw.close()
        XCTAssertEqual(try userVersion(at: path), 1, "fixture is a v1 database")
        XCTAssertEqual(try tableNames(at: path),
                       ["sync_sessions", "sync_outbox", "watch_state", "local_history"],
                       "the v1 fixture has no downloads tables yet")

        // Opening it migrates v1 → the current schema in one transaction.
        let store = try SQLiteSyncStore(path: path)
        let downloads = try SQLiteDownloadsStore(path: path)
        let preservedRows = try await store.rows(scope: scope)
        let preservedMirror = try await store.mirror(scope: scope, ratingKey: "1142")
        let preservedHistory = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        let downloadRows = try await downloads.records(scope: downloadScope)
        await store.close()
        await downloads.close()

        XCTAssertEqual(try userVersion(at: path), 4, "v1 migrated forward to the current version")
        XCTAssertEqual(try tableNames(at: path), allTables)
        XCTAssertEqual(preservedRows.count, 0, "no outbox rows were seeded — sanity")
        XCTAssertEqual(preservedMirror?.title, "The Crossing", "the v1 mirror row survived")
        XCTAssertEqual(preservedMirror?.positionMs, 1_000)
        XCTAssertEqual(preservedHistory.count, 1)
        XCTAssertEqual(preservedHistory.first?.event, .started)
        XCTAssertTrue(downloadRows.isEmpty, "the new v2 downloads tables start empty")
    }

    func testFutureUserVersionRejectedWithoutWrite() async throws {
        let path = makeTempDatabasePath()
        let scope = SyncScope(serverID: "server-1", userID: "123456787")
        // Seed a v1 database with one history row so we can prove nothing changed.
        let seed = try SQLiteSyncStore(path: path)
        _ = try await seed.commit(SyncCommit(history: [
            HistoryEntry(scope: scope, ratingKey: "1142", event: .started, occurredAt: 100),
        ]))
        await seed.close()

        // Pretend a newer app version migrated the database forward.
        let raw = try SQLiteConnection(path: path)
        try raw.setUserVersion(99)
        raw.close()
        let tablesBefore = try tableNames(at: path)
        let dataBefore = try Data(contentsOf: URL(fileURLWithPath: path))

        XCTAssertThrowsError(try SQLiteSyncStore(path: path)) { error in
            guard case StoreError.futureSchema(let version) = error else {
                return XCTFail("expected .futureSchema, got \(error)")
            }
            XCTAssertEqual(version, 99)
            XCTAssertTrue(error.localizedDescription.contains("newer"), error.localizedDescription)
        }
        // Direct migration attempt is refused the same way.
        let connection = try SQLiteConnection(path: path)
        XCTAssertThrowsError(try SQLiteMigrations.migrate(connection)) { error in
            guard case StoreError.futureSchema(let version) = error else {
                return XCTFail("expected .futureSchema, got \(error)")
            }
            XCTAssertEqual(version, 99)
        }
        connection.close()

        // Nothing was written or downgraded: version, schema and bytes are unchanged.
        XCTAssertEqual(try userVersion(at: path), 99, "future schema version is left untouched")
        XCTAssertEqual(try tableNames(at: path), tablesBefore, "no tables were created")
        let dataAfter = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(dataAfter, dataBefore, "opening a future database performs no writes")

        // The seeded history is still readable after restoring a supported version.
        let restore = try SQLiteConnection(path: path)
        try restore.setUserVersion(2)
        restore.close()
        let reopened = try SQLiteSyncStore(path: path)
        let entries = try await reopened.history(scope: scope, includeDeleted: false, limit: nil)
        await reopened.close()
        XCTAssertEqual(entries.count, 1, "existing data survived the refused future-schema open")
    }

    func testFutureVersionWithoutWALIsByteIdenticalAfterOpenAttempt() async throws {
        let path = makeTempDatabasePath()
        // Build a rollback-journal (non-WAL) database that claims a future schema.
        let raw = try SQLiteConnection(path: path)
        try raw.execute("CREATE TABLE future_marker (value TEXT NOT NULL)")
        try raw.execute("INSERT INTO future_marker (value) VALUES ('precious')")
        try raw.setUserVersion(99)
        raw.close()

        // Fixture is in rollback-journal mode (header write/read format bytes are 1).
        let probe = try SQLiteConnection(path: path)
        let journalStatement = try probe.prepare("PRAGMA journal_mode")
        defer { journalStatement.finalize() }
        XCTAssertTrue(try journalStatement.step())
        XCTAssertEqual(journalStatement.columnText(0)?.lowercased(), "delete",
                       "fixture starts in rollback journal mode")
        probe.close()

        let beforeOpen = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(beforeOpen[18], 1, "fixture header write version is legacy (rollback)")
        XCTAssertEqual(beforeOpen[19], 1, "fixture header read version is legacy (rollback)")

        XCTAssertThrowsError(try SQLiteSyncStore(path: path)) { error in
            guard case StoreError.futureSchema(let version) = error else {
                return XCTFail("expected .futureSchema, got \(error)")
            }
            XCTAssertEqual(version, 99)
        }

        let afterOpen = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertEqual(afterOpen, beforeOpen,
                       "a future-version database is byte-identical after the refused open (no WAL pragma, no writes)")
        XCTAssertEqual(afterOpen[18], 1, "the refused open never switched the file to WAL")
        XCTAssertEqual(afterOpen[19], 1, "the refused open never switched the file to WAL")

        // A supported database takes the normal path: WAL is enabled only after
        // the version check, and the backed-up fixture's bytes stay untouched.
        XCTAssertEqual(try userVersion(at: path), 99)
        let normalPath = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: normalPath)
        let rows = try await store.rows(scope: SyncScope(serverID: "s", userID: "u"))
        XCTAssertTrue(rows.isEmpty)
        await store.close()
        let afterNormal = try Data(contentsOf: URL(fileURLWithPath: normalPath))
        XCTAssertEqual(afterNormal[18], 2, "normal open enables WAL after the version check")
        XCTAssertEqual(afterNormal[19], 2)
    }

    func testCorruptDatabaseSurfacesActionableError() throws {
        let path = makeTempDatabasePath()
        let garbage = Data("this is definitely not a sqlite database file — corrupt fixture".utf8)
            + Data(repeating: 0x5A, count: 2048)
        try garbage.write(to: URL(fileURLWithPath: path))

        XCTAssertThrowsError(try SQLiteSyncStore(path: path)) { error in
            guard case StoreError.corrupt(let detail) = error else {
                return XCTFail("expected .corrupt, got \(error)")
            }
            XCTAssertFalse(detail.isEmpty, "corrupt error carries a detail message")
            let description = error.localizedDescription
            XCTAssertTrue(description.contains("corrupt"), "actionable description: \(description)")
            XCTAssertTrue(description.contains("unreadable"), "actionable description: \(description)")
        }
        XCTAssertThrowsError(try SQLiteConnection(path: path)) { error in
            guard case StoreError.corrupt = error else {
                return XCTFail("expected .corrupt from the raw connection, got \(error)")
            }
        }
        // The corrupt file is surfaced, never silently overwritten.
        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertTrue(after.starts(with: garbage.prefix(32)))
    }
}
