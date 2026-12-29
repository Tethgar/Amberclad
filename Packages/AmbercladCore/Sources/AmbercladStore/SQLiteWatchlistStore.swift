import Foundation
import SQLite3
import PlexKit

/// Cached account watchlist row. `metadata` is the provider item (Discover
/// ratingKey/guid/artwork); the server match is a convenience refreshed on
/// every online load and valid only for `serverID`.
public struct WatchlistCachedItem: Sendable, Equatable {
    public var userID: String
    public var item: PlexMetadata
    public var serverID: String?
    public var serverRatingKey: String?
    public var position: Int
    public var updatedAt: Int

    public init(userID: String, item: PlexMetadata, serverID: String? = nil,
                serverRatingKey: String? = nil, position: Int, updatedAt: Int) {
        self.userID = userID
        self.item = item
        self.serverID = serverID
        self.serverRatingKey = serverRatingKey
        self.position = position
        self.updatedAt = updatedAt
    }
}

/// SQLite cache for the Plex account watchlist (schema v3, additive). One
/// writer actor; all queries are scoped by Plex Home `user_id`. `replace`
/// swaps a profile's full ordered list in one transaction so offline display
/// mirrors the last successful online load.
public actor SQLiteWatchlistStore {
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

    public func items(userID: String) throws -> [WatchlistCachedItem] {
        try requireOpen()
        let statement = try connection.prepare(
            "SELECT rating_key, position, metadata, server_id, server_rating_key, updated_at "
            + "FROM watchlist_cache WHERE user_id = ? ORDER BY position ASC, rating_key ASC"
        )
        defer { statement.finalize() }
        statement.bind(1, userID)
        var rows: [WatchlistCachedItem] = []
        while try statement.step() {
            let ratingKey = statement.columnText(0) ?? ""
            let position = statement.columnInt(1)
            guard let blob = statement.columnBlob(2),
                  let item = try? JSONDecoder().decode(PlexMetadata.self, from: blob) else {
                throw StoreError.decoding("watchlist cache metadata for \(ratingKey)")
            }
            rows.append(WatchlistCachedItem(
                userID: userID,
                item: item,
                serverID: statement.columnText(3),
                serverRatingKey: statement.columnText(4),
                position: position,
                updatedAt: statement.columnInt(5)))
        }
        return rows
    }

    /// Replaces one profile's cache atomically with the ordered online result.
    public func replace(userID: String, items: [WatchlistCachedItem]) throws {
        try requireOpen()
        let payloads: [(WatchlistCachedItem, Data)] = try items.map { entry in
            do {
                return (entry, try JSONEncoder().encode(entry.item))
            } catch {
                throw StoreError.encoding("watchlist metadata: \(error)")
            }
        }
        try connection.execute("BEGIN IMMEDIATE")
        do {
            let delete = try connection.prepare("DELETE FROM watchlist_cache WHERE user_id = ?")
            delete.bind(1, userID)
            _ = try delete.step()
            delete.finalize()
            let insert = try connection.prepare(
                "INSERT INTO watchlist_cache "
                + "(user_id, rating_key, position, metadata, server_id, server_rating_key, updated_at) "
                + "VALUES (?, ?, ?, ?, ?, ?, ?)"
            )
            defer { insert.finalize() }
            for (index, pair) in payloads.enumerated() {
                let (entry, data) = pair
                insert.reset()
                insert.bind(1, userID)
                insert.bind(2, entry.item.ratingKey)
                insert.bind(3, entry.position >= 0 ? entry.position : index)
                insert.bind(4, data)
                insert.bind(5, entry.serverID)
                insert.bind(6, entry.serverRatingKey)
                insert.bind(7, entry.updatedAt)
                _ = try insert.step()
            }
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            throw error
        }
    }

    public func remove(userID: String, ratingKey: String) throws {
        try requireOpen()
        let statement = try connection.prepare(
            "DELETE FROM watchlist_cache WHERE user_id = ? AND rating_key = ?"
        )
        defer { statement.finalize() }
        statement.bind(1, userID)
        statement.bind(2, ratingKey)
        _ = try statement.step()
    }

    public func wipe(userID: String) throws {
        try requireOpen()
        let statement = try connection.prepare("DELETE FROM watchlist_cache WHERE user_id = ?")
        defer { statement.finalize() }
        statement.bind(1, userID)
        _ = try statement.step()
    }
}
