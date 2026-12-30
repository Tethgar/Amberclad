import Foundation
import SQLite3

/// Persisted server GUID → ratingKey index (schema v4, additive) that lets
/// watchlist availability resolve without rescanning the library on every
/// launch (2026-12-30 perf option 2). One writer actor; rows are scoped by
/// `server_id` and carry no tokens or personal data.
///
/// `index` returns nil when the server has no fresh scan (missing rows or
/// older than `maxAgeSeconds`). An empty-but-fresh scan stores zero rows and
/// therefore also reads back as nil — an empty library rescans cheaply (one
/// request per section).
public actor SQLiteServerIndexStore {
    private let connection: SQLiteConnection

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

    public func close() {
        connection.close()
    }

    public var isClosed: Bool { connection.isClosed }

    private func requireOpen() throws {
        if connection.isClosed {
            throw StoreError.sqlite(code: SQLITE_MISUSE, message: "database is closed")
        }
    }

    /// Fresh entries for one server, or nil when no scan within
    /// `maxAgeSeconds` (Unix seconds) exists.
    public func index(serverID: String, maxAgeSeconds: Int) throws -> [String: String]? {
        try requireOpen()
        let oldest = Int(Date().timeIntervalSince1970) - max(0, maxAgeSeconds)
        let statement = try connection.prepare(
            "SELECT guid, rating_key FROM server_guid_index "
            + "WHERE server_id = ? AND fetched_at >= ?"
        )
        defer { statement.finalize() }
        statement.bind(1, serverID)
        statement.bind(2, oldest)
        var index: [String: String]?
        while try statement.step() {
            guard let guid = statement.columnText(0) else { continue }
            if index == nil { index = [:] }
            index?[guid] = statement.columnText(1) ?? ""
        }
        return index
    }

    /// Atomically replaces one server's index with a fresh scan.
    public func replace(serverID: String, index: [String: String], fetchedAt: Int) throws {
        try requireOpen()
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let delete = try connection.prepare("DELETE FROM server_guid_index WHERE server_id = ?")
            delete.bind(1, serverID)
            _ = try delete.step()
            delete.finalize()
            let insert = try connection.prepare(
                "INSERT INTO server_guid_index (server_id, guid, rating_key, fetched_at) "
                + "VALUES (?, ?, ?, ?)"
            )
            defer { insert.finalize() }
            for (guid, ratingKey) in index {
                insert.reset()
                insert.bind(1, serverID)
                insert.bind(2, guid)
                insert.bind(3, ratingKey)
                insert.bind(4, fetchedAt)
                _ = try insert.step()
            }
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }
}