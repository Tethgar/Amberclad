import Foundation
import SQLite3
import SyncKit
import PlexKit

/// SQLite implementation of `SyncStore` (PLAN.md Step 5 / Appendix B).
///
/// - One writer actor owning one connection; every mutation is
///   `BEGIN IMMEDIATE … COMMIT`; `commit(_:)` is a single transaction so a
///   tracker snapshot, its outbox rows, the mirror and history land together.
/// - Every statement carries `server_id` + `user_uuid` in its columns/WHERE:
///   there is no unscoped read or write path.
/// - Rows are inserted with an autoincrementing `seq` (store-assigned,
///   monotonic per scope because it is monotonic globally) and keep that `seq`
///   on update.
public actor SQLiteSyncStore: SyncStore {
    private static let sessionColumns = "session_id, server_id, user_uuid, rating_key, state, snapshot, created_at, updated_at, ended_at"
    private static let outboxColumns = "row_id, seq, session_id, server_id, user_uuid, rating_key, kind, status, payload, may_complete, explicit, offline, event_epoch, command_id, base_view_count, base_view_offset_ms, base_last_viewed_at, attempts, next_attempt_at, sent_at, settle_after, confirmed_at, last_error, created_at, updated_at"
    private static let mirrorColumns = "server_id, user_uuid, rating_key, metadata_key, media_type, grandparent_key, parent_key, position_ms, duration_ms, watched, play_count, last_viewed_at, server_watched, server_play_count, server_view_offset_ms, server_last_viewed_at, server_synced_at, local_updated_at, source, pending, title, series_title, episode_code, artwork_key"
    private static let historyColumns = "id, session_id, server_id, user_uuid, rating_key, media_type, title, series_title, episode_code, artwork_key, position_ms, duration_ms, event, occurred_at, deleted_at"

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

    public func loadSessions(scope: SyncScope) async throws -> [SyncSessionRecord] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.sessionColumns) FROM sync_sessions WHERE server_id = ? AND user_uuid = ? ORDER BY updated_at DESC, session_id ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        var sessions: [SyncSessionRecord] = []
        while try statement.step() {
            sessions.append(try readSession(statement))
        }
        return sessions
    }

    public func rows(scope: SyncScope) async throws -> [OutboxRow] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.outboxColumns) FROM sync_outbox WHERE server_id = ? AND user_uuid = ? ORDER BY seq ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        var rows: [OutboxRow] = []
        while try statement.step() {
            rows.append(try readOutboxRow(statement))
        }
        return rows
    }

    public func mirror(scope: SyncScope, ratingKey: String) async throws -> WatchStateRow? {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.mirrorColumns) FROM watch_state WHERE server_id = ? AND user_uuid = ? AND rating_key = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        statement.bind(3, ratingKey)
        guard try statement.step() else { return nil }
        return try readMirrorRow(statement)
    }

    public func mirrorRows(scope: SyncScope) async throws -> [WatchStateRow] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT \(Self.mirrorColumns) FROM watch_state WHERE server_id = ? AND user_uuid = ? ORDER BY last_viewed_at IS NULL, last_viewed_at DESC, rating_key ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        var rows: [WatchStateRow] = []
        while try statement.step() {
            rows.append(try readMirrorRow(statement))
        }
        return rows
    }

    public func history(scope: SyncScope, includeDeleted: Bool, limit: Int?) async throws -> [HistoryEntry] {
        try requireOpen()
        if let limit, limit <= 0 { return [] }
        let deletedClause = includeDeleted ? "" : " AND deleted_at IS NULL"
        let limitClause = limit.map { " LIMIT \($0)" } ?? ""
        let statement = try connection.prepare(
            "SELECT \(Self.historyColumns) FROM local_history WHERE server_id = ? AND user_uuid = ?\(deletedClause) ORDER BY occurred_at DESC, id DESC\(limitClause)"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        var entries: [HistoryEntry] = []
        while try statement.step() {
            entries.append(try readHistoryEntry(statement))
        }
        return entries
    }

    // MARK: - Mutations

    public func clearHistory(scope: SyncScope, now: Int) async throws {
        try requireOpen()
        let statement = try connection.prepare(
            "UPDATE local_history SET deleted_at = ? WHERE server_id = ? AND user_uuid = ? AND deleted_at IS NULL"
        )
        defer { statement.finalize() }
        statement.bind(1, now)
        statement.bind(2, scope.serverID)
        statement.bind(3, scope.userID)
        _ = try statement.step()
    }

    public func deleteHistory(scope: SyncScope, id: Int64, now: Int) async throws {
        try requireOpen()
        let statement = try connection.prepare(
            "UPDATE local_history SET deleted_at = ? WHERE id = ? AND server_id = ? AND user_uuid = ? AND deleted_at IS NULL"
        )
        defer { statement.finalize() }
        statement.bind(1, now)
        statement.bind(2, id)
        statement.bind(3, scope.serverID)
        statement.bind(4, scope.userID)
        _ = try statement.step()
    }

    /// Deletes ALL rows for `scope` (outbox, sessions, mirror, history) in
    /// one transaction and returns the deleted counts. Every DELETE is
    /// scoped by `(server_id, user_uuid)`; other scopes are untouched.
    public func wipeScope(_ scope: SyncScope) async throws -> ScopeWipeResult {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let rows = try wipeDelete("sync_outbox", scope: scope)
            let sessions = try wipeDelete("sync_sessions", scope: scope)
            let mirrorRows = try wipeDelete("watch_state", scope: scope)
            let history = try wipeDelete("local_history", scope: scope)
            try connection.execute("COMMIT")
            return ScopeWipeResult(scope: scope, sessions: sessions, rows: rows,
                                   mirrorRows: mirrorRows, history: history)
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    private func wipeDelete(_ table: String, scope: SyncScope) throws -> Int {
        let statement = try connection.prepare(
            "DELETE FROM \(table) WHERE server_id = ? AND user_uuid = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, scope.serverID)
        statement.bind(2, scope.userID)
        _ = try statement.step()
        return connection.changes
    }

    /// One transaction for the whole commit: `BEGIN IMMEDIATE … COMMIT`, with
    /// ROLLBACK on any failure (nothing from a failed commit is visible).
    public func commit(_ commit: SyncCommit) async throws -> SyncCommitResult {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            for session in commit.upsertSessions {
                try writeSession(session)
            }
            for sessionID in commit.deleteSessionIDs {
                try deleteSession(sessionID)
            }
            for rowID in commit.deleteRowIDs {
                try deleteOutboxRow(rowID)
            }
            var inserted: [OutboxRow] = []
            for row in commit.upsertRows {
                if let stored = try writeOutboxRow(row) {
                    inserted.append(stored)
                }
            }
            for row in commit.upsertMirror {
                try writeMirrorRow(row)
            }
            for key in commit.clearMirrorPending {
                try clearMirrorPending(key)
            }
            for entry in commit.history {
                try insertHistory(entry)
            }
            try connection.execute("COMMIT")
            return SyncCommitResult(insertedRows: inserted)
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.sqlite(code: SQLITE_ERROR, message: String(describing: error))
        }
    }

    // MARK: - Session writes

    private func writeSession(_ record: SyncSessionRecord) throws {
        let snapshotData: Data
        do {
            snapshotData = try JSONEncoder().encode(record.snapshot)
        } catch {
            throw StoreError.encoding("session snapshot: \(error)")
        }
        let statement = try connection.prepare("""
            INSERT INTO sync_sessions (session_id, server_id, user_uuid, rating_key, state, snapshot, created_at, updated_at, ended_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(session_id) DO UPDATE SET
              server_id = excluded.server_id, user_uuid = excluded.user_uuid, rating_key = excluded.rating_key,
              state = excluded.state, snapshot = excluded.snapshot, updated_at = excluded.updated_at,
              ended_at = excluded.ended_at
            """)
        defer { statement.finalize() }
        statement.bind(1, record.sessionID.uuidString)
        statement.bind(2, record.scope.serverID)
        statement.bind(3, record.scope.userID)
        statement.bind(4, record.ratingKey)
        statement.bind(5, record.state.rawValue)
        statement.bind(6, snapshotData)
        statement.bind(7, record.updatedAt)
        statement.bind(8, record.updatedAt)
        let endedAt: Int? = record.state == .ended ? record.updatedAt : nil
        statement.bind(9, endedAt)
        _ = try statement.step()
    }

    private func deleteSession(_ sessionID: UUID) throws {
        guard let scope = try lookupScope(in: "sync_sessions", keyColumn: "session_id",
                                          key: sessionID.uuidString) else { return }
        let statement = try connection.prepare(
            "DELETE FROM sync_sessions WHERE session_id = ? AND server_id = ? AND user_uuid = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, sessionID.uuidString)
        statement.bind(2, scope.serverID)
        statement.bind(3, scope.userID)
        _ = try statement.step()
    }

    // MARK: - Outbox writes

    /// Inserts a new row (returning it with the store-assigned `seq`) or
    /// updates an existing row in place (keeping its original `seq`).
    private func writeOutboxRow(_ row: OutboxRow) throws -> OutboxRow? {
        let payloadData: Data
        do {
            payloadData = try JSONEncoder().encode(row.payload)
        } catch {
            throw StoreError.encoding("outbox payload: \(error)")
        }
        var existingSeq: Int64?
        do {
            let lookup = try connection.prepare(
                "SELECT seq FROM sync_outbox WHERE row_id = ? AND server_id = ? AND user_uuid = ?"
            )
            defer { lookup.finalize() }
            lookup.bind(1, row.rowID)
            lookup.bind(2, row.scope.serverID)
            lookup.bind(3, row.scope.userID)
            if try lookup.step() {
                existingSeq = lookup.columnInt64(0)
            }
        }
        if existingSeq != nil {
            let statement = try connection.prepare("""
                UPDATE sync_outbox SET session_id = ?, server_id = ?, user_uuid = ?, rating_key = ?, kind = ?, status = ?, payload = ?, may_complete = ?, explicit = ?, offline = ?, event_epoch = ?, command_id = ?, base_view_count = ?, base_view_offset_ms = ?, base_last_viewed_at = ?, attempts = ?, next_attempt_at = ?, sent_at = ?, settle_after = ?, confirmed_at = ?, last_error = ?, created_at = ?, updated_at = ? WHERE row_id = ? AND server_id = ? AND user_uuid = ?
                """)
            defer { statement.finalize() }
            bindOutboxMutableFields(statement, row: row, payload: payloadData, start: 1)
            statement.bind(24, row.rowID)
            statement.bind(25, row.scope.serverID)
            statement.bind(26, row.scope.userID)
            _ = try statement.step()
            return nil
        }
        let statement = try connection.prepare("""
            INSERT INTO sync_outbox (row_id, session_id, server_id, user_uuid, rating_key, kind, status, payload, may_complete, explicit, offline, event_epoch, command_id, base_view_count, base_view_offset_ms, base_last_viewed_at, attempts, next_attempt_at, sent_at, settle_after, confirmed_at, last_error, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """)
        defer { statement.finalize() }
        statement.bind(1, row.rowID)
        bindOutboxMutableFields(statement, row: row, payload: payloadData, start: 2)
        _ = try statement.step()
        var stored = row
        stored.seq = connection.lastInsertRowID
        return stored
    }

    private func bindOutboxMutableFields(_ statement: SQLiteStatement, row: OutboxRow,
                                         payload: Data, start: Int32) {
        statement.bind(start + 0, row.sessionID?.uuidString)
        statement.bind(start + 1, row.scope.serverID)
        statement.bind(start + 2, row.scope.userID)
        statement.bind(start + 3, row.ratingKey)
        statement.bind(start + 4, row.kind.rawValue)
        statement.bind(start + 5, row.status.rawValue)
        statement.bind(start + 6, payload)
        statement.bind(start + 7, row.mayComplete)
        statement.bind(start + 8, row.explicit)
        statement.bind(start + 9, row.offline)
        statement.bind(start + 10, row.eventEpoch)
        statement.bind(start + 11, row.commandID)
        statement.bind(start + 12, row.base?.viewCount)
        statement.bind(start + 13, row.base?.viewOffsetMs)
        statement.bind(start + 14, row.base?.lastViewedAt)
        statement.bind(start + 15, row.attempts)
        statement.bind(start + 16, row.nextAttemptAt)
        statement.bind(start + 17, row.sentAt)
        statement.bind(start + 18, row.settleAfter)
        statement.bind(start + 19, row.confirmedAt)
        statement.bind(start + 20, row.lastError)
        statement.bind(start + 21, row.createdAt)
        statement.bind(start + 22, row.updatedAt)
    }

    private func deleteOutboxRow(_ rowID: String) throws {
        guard let scope = try lookupScope(in: "sync_outbox", keyColumn: "row_id", key: rowID) else {
            return
        }
        let statement = try connection.prepare(
            "DELETE FROM sync_outbox WHERE row_id = ? AND server_id = ? AND user_uuid = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, rowID)
        statement.bind(2, scope.serverID)
        statement.bind(3, scope.userID)
        _ = try statement.step()
    }

    /// Looks up the owning scope of a row/session so deletes can carry the
    /// scope columns in their WHERE clause too.
    private func lookupScope(in table: String, keyColumn: String, key: String) throws -> SyncScope? {
        let statement = try connection.prepare(
            "SELECT server_id, user_uuid FROM \(table) WHERE \(keyColumn) = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, key)
        guard try statement.step(), let serverID = statement.columnText(0),
              let userID = statement.columnText(1) else {
            return nil
        }
        return SyncScope(serverID: serverID, userID: userID)
    }

    // MARK: - Mirror writes

    private func writeMirrorRow(_ row: WatchStateRow) throws {
        let statement = try connection.prepare("""
            INSERT INTO watch_state (server_id, user_uuid, rating_key, metadata_key, media_type, grandparent_key, parent_key, position_ms, duration_ms, watched, play_count, last_viewed_at, server_watched, server_play_count, server_view_offset_ms, server_last_viewed_at, server_synced_at, local_updated_at, source, pending, title, series_title, episode_code, artwork_key)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(server_id, user_uuid, rating_key) DO UPDATE SET
              metadata_key = excluded.metadata_key, media_type = excluded.media_type,
              grandparent_key = excluded.grandparent_key, parent_key = excluded.parent_key,
              position_ms = excluded.position_ms, duration_ms = excluded.duration_ms,
              watched = excluded.watched, play_count = excluded.play_count, last_viewed_at = excluded.last_viewed_at,
              server_watched = excluded.server_watched, server_play_count = excluded.server_play_count,
              server_view_offset_ms = excluded.server_view_offset_ms, server_last_viewed_at = excluded.server_last_viewed_at,
              server_synced_at = excluded.server_synced_at, local_updated_at = excluded.local_updated_at,
              source = excluded.source, pending = excluded.pending, title = excluded.title,
              series_title = excluded.series_title, episode_code = excluded.episode_code,
              artwork_key = excluded.artwork_key
            """)
        defer { statement.finalize() }
        statement.bind(1, row.scope.serverID)
        statement.bind(2, row.scope.userID)
        statement.bind(3, row.ratingKey)
        statement.bind(4, row.metadataKey)
        statement.bind(5, row.mediaType)
        statement.bind(6, row.grandparentKey)
        statement.bind(7, row.parentKey)
        statement.bind(8, row.positionMs)
        statement.bind(9, row.durationMs)
        statement.bind(10, row.watched)
        statement.bind(11, row.playCount)
        statement.bind(12, row.lastViewedAt)
        statement.bind(13, row.serverWatched)
        statement.bind(14, row.serverPlayCount)
        statement.bind(15, row.serverViewOffsetMs)
        statement.bind(16, row.serverLastViewedAt)
        statement.bind(17, row.serverSyncedAt)
        statement.bind(18, row.localUpdatedAt)
        statement.bind(19, row.source.rawValue)
        statement.bind(20, row.pending)
        statement.bind(21, row.title)
        statement.bind(22, row.seriesTitle)
        statement.bind(23, row.episodeCode)
        statement.bind(24, row.artworkKey)
        _ = try statement.step()
    }

    private func clearMirrorPending(_ key: WatchStateKey) throws {
        let statement = try connection.prepare(
            "UPDATE watch_state SET pending = 0 WHERE server_id = ? AND user_uuid = ? AND rating_key = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, key.scope.serverID)
        statement.bind(2, key.scope.userID)
        statement.bind(3, key.ratingKey)
        _ = try statement.step()
    }

    // MARK: - History writes

    private func insertHistory(_ entry: HistoryEntry) throws {
        let columns = Self.historyColumns
        let placeholders = "?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?"
        let sql: String
        if entry.id != 0 {
            // Explicit ids are inserted verbatim (a duplicate id is a constraint
            // error, which rolls the enclosing commit back — atomicity).
            sql = "INSERT INTO local_history (\(columns)) VALUES (\(placeholders))"
        } else if entry.event == .completed, entry.sessionID != nil {
            // Unique partial index: at most one `completed` event per session.
            sql = "INSERT OR IGNORE INTO local_history (session_id, server_id, user_uuid, rating_key, media_type, title, series_title, episode_code, artwork_key, position_ms, duration_ms, event, occurred_at, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
        } else {
            sql = "INSERT INTO local_history (session_id, server_id, user_uuid, rating_key, media_type, title, series_title, episode_code, artwork_key, position_ms, duration_ms, event, occurred_at, deleted_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
        }
        let statement = try connection.prepare(sql)
        defer { statement.finalize() }
        var index: Int32 = 1
        if entry.id != 0 {
            statement.bind(index, entry.id)
            index += 1
        }
        statement.bind(index, entry.sessionID?.uuidString)
        statement.bind(index + 1, entry.scope.serverID)
        statement.bind(index + 2, entry.scope.userID)
        statement.bind(index + 3, entry.ratingKey)
        statement.bind(index + 4, entry.mediaType)
        statement.bind(index + 5, entry.title)
        statement.bind(index + 6, entry.seriesTitle)
        statement.bind(index + 7, entry.episodeCode)
        statement.bind(index + 8, entry.artworkKey)
        statement.bind(index + 9, entry.positionMs)
        statement.bind(index + 10, entry.durationMs)
        statement.bind(index + 11, entry.event.rawValue)
        statement.bind(index + 12, entry.occurredAt)
        statement.bind(index + 13, entry.deletedAt)
        _ = try statement.step()
    }

    // MARK: - Readers

    private func readSession(_ statement: SQLiteStatement) throws -> SyncSessionRecord {
        guard let sessionText = statement.columnText(0), let sessionID = UUID(uuidString: sessionText),
              let serverID = statement.columnText(1), let userID = statement.columnText(2),
              let ratingKey = statement.columnText(3), let stateRaw = statement.columnText(4),
              let state = SyncSessionState(rawValue: stateRaw),
              let snapshotData = statement.columnBlob(5) else {
            throw StoreError.decoding("malformed sync_sessions row")
        }
        let snapshot: PlaybackSyncTracker.Snapshot
        do {
            snapshot = try JSONDecoder().decode(PlaybackSyncTracker.Snapshot.self, from: snapshotData)
        } catch {
            throw StoreError.decoding("session snapshot: \(error)")
        }
        return SyncSessionRecord(sessionID: sessionID,
                                 scope: SyncScope(serverID: serverID, userID: userID),
                                 ratingKey: ratingKey, state: state, snapshot: snapshot,
                                 updatedAt: statement.columnInt(7))
    }

    private func readOutboxRow(_ statement: SQLiteStatement) throws -> OutboxRow {
        guard let rowID = statement.columnText(0),
              let serverID = statement.columnText(3), let userID = statement.columnText(4),
              let ratingKey = statement.columnText(5),
              let kindRaw = statement.columnText(6), let kind = OutboxRow.Kind(rawValue: kindRaw),
              let statusRaw = statement.columnText(7),
              let status = OutboxRow.Status(rawValue: statusRaw),
              let payloadData = statement.columnBlob(8) else {
            throw StoreError.decoding("malformed sync_outbox row")
        }
        let payload: OutboxPayload
        do {
            payload = try JSONDecoder().decode(OutboxPayload.self, from: payloadData)
        } catch {
            throw StoreError.decoding("outbox payload: \(error)")
        }
        let sessionID = statement.columnText(2).flatMap(UUID.init(uuidString:))
        let base: ServerWatchBase?
        if statement.isNull(14), statement.isNull(15), statement.isNull(16) {
            base = nil
        } else {
            base = ServerWatchBase(viewCount: statement.columnIntOpt(14),
                                   viewOffsetMs: statement.columnIntOpt(15),
                                   lastViewedAt: statement.columnIntOpt(16))
        }
        return OutboxRow(rowID: rowID,
                         seq: statement.columnInt64(1),
                         sessionID: sessionID,
                         scope: SyncScope(serverID: serverID, userID: userID),
                         ratingKey: ratingKey,
                         kind: kind,
                         status: status,
                         payload: payload,
                         mayComplete: statement.columnBool(9),
                         explicit: statement.columnBool(10),
                         offline: statement.columnBool(11),
                         eventEpoch: statement.columnIntOpt(12) ?? 0,
                         commandID: statement.columnInt(13),
                         base: base,
                         attempts: statement.columnInt(17),
                         nextAttemptAt: statement.columnIntOpt(18),
                         sentAt: statement.columnIntOpt(19),
                         settleAfter: statement.columnIntOpt(20),
                         confirmedAt: statement.columnIntOpt(21),
                         lastError: statement.columnText(22),
                         createdAt: statement.columnInt(23),
                         updatedAt: statement.columnInt(24))
    }

    private func readMirrorRow(_ statement: SQLiteStatement) throws -> WatchStateRow {
        guard let serverID = statement.columnText(0), let userID = statement.columnText(1),
              let ratingKey = statement.columnText(2), let sourceRaw = statement.columnText(18) else {
            throw StoreError.decoding("malformed watch_state row")
        }
        let source = WatchStateSource(rawValue: sourceRaw) ?? .playback
        return WatchStateRow(scope: SyncScope(serverID: serverID, userID: userID),
                             ratingKey: ratingKey,
                             metadataKey: statement.columnText(3),
                             mediaType: statement.columnText(4),
                             grandparentKey: statement.columnText(5),
                             parentKey: statement.columnText(6),
                             positionMs: statement.columnInt(7),
                             durationMs: statement.columnInt(8),
                             watched: statement.columnBool(9),
                             playCount: statement.columnInt(10),
                             lastViewedAt: statement.columnIntOpt(11),
                             serverWatched: statement.columnBoolOpt(12),
                             serverPlayCount: statement.columnIntOpt(13),
                             serverViewOffsetMs: statement.columnIntOpt(14),
                             serverLastViewedAt: statement.columnIntOpt(15),
                             serverSyncedAt: statement.columnIntOpt(16),
                             localUpdatedAt: statement.columnInt(17),
                             source: source,
                             pending: statement.columnBool(19),
                             title: statement.columnText(20),
                             seriesTitle: statement.columnText(21),
                             episodeCode: statement.columnText(22),
                             artworkKey: statement.columnText(23))
    }

    private func readHistoryEntry(_ statement: SQLiteStatement) throws -> HistoryEntry {
        guard let serverID = statement.columnText(2), let userID = statement.columnText(3),
              let ratingKey = statement.columnText(4), let eventRaw = statement.columnText(12),
              let event = HistoryEvent(rawValue: eventRaw) else {
            throw StoreError.decoding("malformed local_history row")
        }
        let sessionID = statement.columnText(1).flatMap(UUID.init(uuidString:))
        return HistoryEntry(id: statement.columnInt64(0),
                            sessionID: sessionID,
                            scope: SyncScope(serverID: serverID, userID: userID),
                            ratingKey: ratingKey,
                            mediaType: statement.columnText(5),
                            title: statement.columnText(6),
                            seriesTitle: statement.columnText(7),
                            episodeCode: statement.columnText(8),
                            artworkKey: statement.columnText(9),
                            positionMs: statement.columnIntOpt(10),
                            durationMs: statement.columnIntOpt(11),
                            event: event,
                            occurredAt: statement.columnInt(13),
                            deletedAt: statement.columnIntOpt(14))
    }
}
