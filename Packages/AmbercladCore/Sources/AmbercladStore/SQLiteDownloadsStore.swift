import Foundation
import SQLite3
import DownloadsKit

/// SQLite implementation of `DownloadsStore` (Phase 6 plan §4.1/§4.3).
///
/// - One writer actor owning one connection; every mutation is
///   `BEGIN IMMEDIATE … COMMIT` (a second connection to the same WAL file
///   is safe with the 2 s busy timeout — the sync store keeps its own).
/// - Every statement carries `server_id` + `user_uuid` in its columns/WHERE:
///   there is no unscoped read or write path.
/// - `upsert` is a full-row `INSERT … ON CONFLICT(id) DO UPDATE`; the unique
///   index `(server_id, user_uuid, rating_key, media_index, part_index,
///   variant)` enforces one row per item version/part/variant.
/// - The store never touches the filesystem: `wipeScope` returns counts and
///   the coordinator removes files after confirmation.
public actor SQLiteDownloadsStore: DownloadsStore {
    private static let columns = "id, server_id, user_uuid, rating_key, media_type, parent_rating_key, grandparent_rating_key, library_section_id, title, series_title, episode_code, year, duration_ms, variant, media_index, part_index, part_count, part_key, part_size, observed_total, container, profile_label, root_kind, relative_path, temp_relative_path, artwork_poster_path, artwork_backdrop_path, byte_count, sha256, etag, last_modified, status, availability, failure_kind, error_message, attempts, next_attempt_at, queue_item_id, queue_status, queue_poll_after, server_error_text, snapshot, created_at, started_at, completed_at, updated_at"
    /// One placeholder per column in `columns`, computed so the two can never
    /// drift apart (a miscount here is a hard SQLite error, not a silent bug).
    private static let placeholders = Array(repeating: "?", count: columns.split(separator: ",").count)
        .joined(separator: ", ")

    private let connection: SQLiteConnection

    /// Opens (creating if needed) the database at `path` and migrates it.
    /// Throws `StoreError.futureSchema` for a newer database without writing
    /// to it, and `StoreError.corrupt` for an unreadable file.
    public init(path: String) throws {
        let connection = try SQLiteConnection(path: path)
        do {
            try SQLiteMigrations.migrate(connection)
        } catch {
            connection.close()
            throw error
        }
        self.connection = connection
    }

    /// Closes the underlying connection (teardown / crash-restart tests).
    public func close() {
        connection.close()
    }

    public var isClosed: Bool { connection.isClosed }

    private func requireOpen() throws {
        if connection.isClosed {
            throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed")
        }
    }

    // MARK: - Queries

    public func record(id: String, scope: DownloadScope) async throws -> DownloadRecord? {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM downloads WHERE id = ? AND server_id = ? AND user_uuid = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, id)
        statement.bind(2, scope.serverID)
        statement.bind(3, scope.userID)
        guard try statement.step() else { return nil }
        return try readRecord(statement)
    }

    public func records(scope: DownloadScope) async throws -> [DownloadRecord] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM downloads WHERE server_id = ? AND user_uuid = ? ORDER BY updated_at DESC, created_at DESC, id ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        var records: [DownloadRecord] = []
        while try statement.step() {
            records.append(try readRecord(statement))
        }
        return records
    }

    public func records(scope: DownloadScope, ratingKey: String) async throws -> [DownloadRecord] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM downloads WHERE server_id = ? AND user_uuid = ? AND rating_key = ? ORDER BY updated_at DESC, created_at DESC, id ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        statement.bind(3, ratingKey)
        var records: [DownloadRecord] = []
        while try statement.step() {
            records.append(try readRecord(statement))
        }
        return records
    }

    public func records(scope: DownloadScope, sectionID: Int) async throws -> [DownloadRecord] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.columns) FROM downloads WHERE server_id = ? AND user_uuid = ? AND library_section_id = ? ORDER BY updated_at DESC, created_at DESC, id ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        statement.bind(3, sectionID)
        var records: [DownloadRecord] = []
        while try statement.step() {
            records.append(try readRecord(statement))
        }
        return records
    }

    // MARK: - Mutations

    /// Full-row write: insert, or replace every column of the existing row
    /// (the engine owns all transitions; `snapshot` is stored as JSON).
    ///
    /// `id` is a global primary key (download ids are UUIDs in practice), so a
    /// same-id row normally belongs to the same scope. The `ON CONFLICT(id)`
    /// update is guarded by a `WHERE` on `server_id`/`user_uuid`: a row whose
    /// id collides across scopes is never moved or overwritten — the guard
    /// makes the update a no-op instead of letting one scope clobber another's
    /// row (defence in depth; the engine never produces such a collision).
    public func upsert(_ record: DownloadRecord) async throws {
        try requireOpen()
        let snapshotData: Data
        do {
            snapshotData = try JSONEncoder().encode(record.snapshot)
        } catch {
            throw StoreError.encoding("download snapshot: \(error)")
        }
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let statement = try connection.prepare(
                "INSERT INTO downloads (\(Self.columns)) VALUES (\(Self.placeholders)) "
                + "ON CONFLICT(id) DO UPDATE SET "
                + "server_id = excluded.server_id, user_uuid = excluded.user_uuid, rating_key = excluded.rating_key, "
                + "media_type = excluded.media_type, parent_rating_key = excluded.parent_rating_key, "
                + "grandparent_rating_key = excluded.grandparent_rating_key, library_section_id = excluded.library_section_id, "
                + "title = excluded.title, series_title = excluded.series_title, episode_code = excluded.episode_code, "
                + "year = excluded.year, duration_ms = excluded.duration_ms, variant = excluded.variant, "
                + "media_index = excluded.media_index, part_index = excluded.part_index, part_count = excluded.part_count, "
                + "part_key = excluded.part_key, part_size = excluded.part_size, observed_total = excluded.observed_total, "
                + "container = excluded.container, profile_label = excluded.profile_label, root_kind = excluded.root_kind, "
                + "relative_path = excluded.relative_path, temp_relative_path = excluded.temp_relative_path, "
                + "artwork_poster_path = excluded.artwork_poster_path, artwork_backdrop_path = excluded.artwork_backdrop_path, "
                + "byte_count = excluded.byte_count, sha256 = excluded.sha256, etag = excluded.etag, last_modified = excluded.last_modified, "
                + "status = excluded.status, availability = excluded.availability, failure_kind = excluded.failure_kind, "
                + "error_message = excluded.error_message, attempts = excluded.attempts, next_attempt_at = excluded.next_attempt_at, "
                + "queue_item_id = excluded.queue_item_id, queue_status = excluded.queue_status, queue_poll_after = excluded.queue_poll_after, "
                + "server_error_text = excluded.server_error_text, snapshot = excluded.snapshot, created_at = excluded.created_at, "
                + "started_at = excluded.started_at, completed_at = excluded.completed_at, updated_at = excluded.updated_at "
                + "WHERE downloads.server_id = excluded.server_id AND downloads.user_uuid = excluded.user_uuid"
            )
            defer { statement.finalize() }
            bindRecord(statement, record: record, snapshot: snapshotData, start: 1)
            _ = try statement.step()
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    public func delete(id: String, scope: DownloadScope) async throws {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let statement = try connection.prepare(
                "DELETE FROM downloads WHERE id = ? AND server_id = ? AND user_uuid = ?"
            )
            defer { statement.finalize() }
            statement.bind(1, id)
            statement.bind(2, scope.serverID)
            statement.bind(3, scope.userID)
            _ = try statement.step()
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    public func queueState(scope: DownloadScope) async throws -> DownloadQueueState? {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT queue_id, updated_at FROM download_queue_state WHERE server_id = ? AND user_uuid = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        guard try statement.step(),
              let queueID = statement.columnText(0) else { return nil }
        return DownloadQueueState(queueID: queueID, updatedAt: statement.columnInt(1))
    }

    public func setQueueState(_ state: DownloadQueueState?, scope: DownloadScope) async throws {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            if let state {
                let statement = try connection.prepare(
                    "INSERT INTO download_queue_state (server_id, user_uuid, queue_id, updated_at) VALUES (?, ?, ?, ?) "
                    + "ON CONFLICT(server_id, user_uuid) DO UPDATE SET queue_id = excluded.queue_id, updated_at = excluded.updated_at"
                )
                defer { statement.finalize() }
                statement.bind(1, scope.serverID)
                statement.bind(2, scope.userID)
                statement.bind(3, state.queueID)
                statement.bind(4, state.updatedAt)
                _ = try statement.step()
            } else {
                let statement = try connection.prepare(
                    "DELETE FROM download_queue_state WHERE server_id = ? AND user_uuid = ?"
                )
                defer { statement.finalize() }
                statement.bind(1, scope.serverID)
                statement.bind(2, scope.userID)
                _ = try statement.step()
            }
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    /// Deletes every download row and the queue state of one scope in one
    /// transaction; returns the download row count. The queue-state row is
    /// auxiliary metadata (its id is re-created on the next compatible
    /// enqueue) and is not counted.
    public func wipeScope(_ scope: DownloadScope) async throws -> DownloadWipeResult {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let rows = try connection.prepare(
                "DELETE FROM downloads WHERE server_id = ? AND user_uuid = ?"
            )
            defer { rows.finalize() }
            rows.bind(1, scope.serverID)
            rows.bind(2, scope.userID)
            _ = try rows.step()
            let count = connection.changes
            let queue = try connection.prepare(
                "DELETE FROM download_queue_state WHERE server_id = ? AND user_uuid = ?"
            )
            defer { queue.finalize() }
            queue.bind(1, scope.serverID)
            queue.bind(2, scope.userID)
            _ = try queue.step()
            try connection.execute("COMMIT")
            return DownloadWipeResult(scope: scope, rows: count)
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    // MARK: - Binding / reading

    private func bindRecord(_ statement: SQLiteStatement, record: DownloadRecord,
                            snapshot: Data, start: Int32) {
        statement.bind(start + 0, record.id)
        statement.bind(start + 1, record.scope.serverID)
        statement.bind(start + 2, record.scope.userID)
        statement.bind(start + 3, record.ratingKey)
        statement.bind(start + 4, record.mediaType)
        statement.bind(start + 5, record.parentRatingKey)
        statement.bind(start + 6, record.grandparentRatingKey)
        statement.bind(start + 7, record.librarySectionID)
        statement.bind(start + 8, record.title)
        statement.bind(start + 9, record.seriesTitle)
        statement.bind(start + 10, record.episodeCode)
        statement.bind(start + 11, record.year)
        statement.bind(start + 12, record.durationMS)
        statement.bind(start + 13, record.variant.rawValue)
        statement.bind(start + 14, record.mediaIndex)
        statement.bind(start + 15, record.partIndex)
        statement.bind(start + 16, record.partCount)
        statement.bind(start + 17, record.partKey)
        statement.bind(start + 18, record.partSize)
        statement.bind(start + 19, record.observedTotal)
        statement.bind(start + 20, record.container)
        statement.bind(start + 21, record.profileLabel)
        statement.bind(start + 22, record.rootKind.rawValue)
        statement.bind(start + 23, record.relativePath)
        statement.bind(start + 24, record.tempRelativePath)
        statement.bind(start + 25, record.artworkPosterPath)
        statement.bind(start + 26, record.artworkBackdropPath)
        statement.bind(start + 27, record.byteCount)
        statement.bind(start + 28, record.sha256)
        statement.bind(start + 29, record.etag)
        statement.bind(start + 30, record.lastModified)
        statement.bind(start + 31, record.status.rawValue)
        statement.bind(start + 32, record.availability.rawValue)
        statement.bind(start + 33, record.failureKind?.rawValue)
        statement.bind(start + 34, record.errorMessage)
        statement.bind(start + 35, record.attempts)
        statement.bind(start + 36, record.nextAttemptAt)
        statement.bind(start + 37, record.queueItemID)
        statement.bind(start + 38, record.queueStatus)
        statement.bind(start + 39, record.queuePollAfter)
        statement.bind(start + 40, record.serverErrorText)
        statement.bind(start + 41, snapshot)
        statement.bind(start + 42, record.createdAt)
        statement.bind(start + 43, record.startedAt)
        statement.bind(start + 44, record.completedAt)
        statement.bind(start + 45, record.updatedAt)
    }

    private func readRecord(_ statement: SQLiteStatement) throws -> DownloadRecord {
        guard let id = statement.columnText(0),
              let serverID = statement.columnText(1), let userID = statement.columnText(2),
              let ratingKey = statement.columnText(3),
              let variantRaw = statement.columnText(13), let variant = DownloadVariant(rawValue: variantRaw),
              let statusRaw = statement.columnText(31), let status = DownloadStatus(rawValue: statusRaw),
              let availabilityRaw = statement.columnText(32),
              let availability = DownloadAvailability(rawValue: availabilityRaw),
              let rootRaw = statement.columnText(22), let rootKind = DownloadRootKind(rawValue: rootRaw),
              let snapshotData = statement.columnBlob(41) else {
            throw StoreError.decoding("malformed downloads row")
        }
        let snapshot: DownloadSnapshot
        do {
            snapshot = try JSONDecoder().decode(DownloadSnapshot.self, from: snapshotData)
        } catch {
            throw StoreError.decoding("download snapshot: \(error)")
        }
        return DownloadRecord(id: id,
                              scope: DownloadScope(serverID: serverID, userID: userID),
                              ratingKey: ratingKey,
                              mediaType: statement.columnText(4),
                              parentRatingKey: statement.columnText(5),
                              grandparentRatingKey: statement.columnText(6),
                              librarySectionID: statement.columnIntOpt(7),
                              title: statement.columnText(8),
                              seriesTitle: statement.columnText(9),
                              episodeCode: statement.columnText(10),
                              year: statement.columnIntOpt(11),
                              durationMS: statement.columnIntOpt(12),
                              variant: variant,
                              mediaIndex: statement.columnInt(14),
                              partIndex: statement.columnInt(15),
                              partCount: statement.columnInt(16),
                              partKey: statement.columnText(17),
                              partSize: statement.columnInt64Opt(18),
                              observedTotal: statement.columnInt64Opt(19),
                              container: statement.columnText(20),
                              profileLabel: statement.columnText(21),
                              rootKind: rootKind,
                              relativePath: statement.columnText(23),
                              tempRelativePath: statement.columnText(24),
                              artworkPosterPath: statement.columnText(25),
                              artworkBackdropPath: statement.columnText(26),
                              byteCount: statement.columnInt64Opt(27),
                              sha256: statement.columnText(28),
                              etag: statement.columnText(29),
                              lastModified: statement.columnText(30),
                              status: status,
                              availability: availability,
                              // Optional diagnostic: an unknown future kind
                              // reads as nil rather than failing the row.
                              failureKind: statement.columnText(33).flatMap(DownloadFailureKind.init(rawValue:)),
                              errorMessage: statement.columnText(34),
                              attempts: statement.columnInt(35),
                              nextAttemptAt: statement.columnIntOpt(36),
                              queueItemID: statement.columnText(37),
                              queueStatus: statement.columnText(38),
                              queuePollAfter: statement.columnIntOpt(39),
                              serverErrorText: statement.columnText(40),
                              snapshot: snapshot,
                              createdAt: statement.columnInt(42),
                              startedAt: statement.columnIntOpt(43),
                              completedAt: statement.columnIntOpt(44),
                              updatedAt: statement.columnInt(45))
    }
}

// Int64 optional column reader (the shared connection type only exposes Int
// optionals; byte counts need the full 64-bit range).
private extension SQLiteStatement {
    func columnInt64Opt(_ index: Int32) -> Int64? {
        isNull(index) ? nil : columnInt64(index)
    }
}
