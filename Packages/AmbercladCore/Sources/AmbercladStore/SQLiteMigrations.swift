import Foundation

/// Versioned schema migrations driven by `PRAGMA user_version`.
/// - Fresh database → migrates to the current version in one transaction.
/// - Reopen at the current version → no-op.
/// - Database with a newer version → `.futureSchema` (writes refused; the
///   database is left untouched, never crashed on).
///
/// v2 (Phase 6 downloads), v3 (watchlist cache) and v4 (persisted server
/// GUID index) are purely additive: `downloads` + `download_queue_state`;
/// `watchlist_cache`; `server_guid_index`. A v4 database opened by a pre-v4
/// build yields `.futureSchema` (writes refused by design); rollback =
/// restore a backup or `PRAGMA user_version=3; DROP TABLE server_guid_index;`
/// (older versions drop their tables the same way and lower `user_version`).
enum SQLiteMigrations {
    static let currentVersion = 4

    static func migrate(_ connection: SQLiteConnection) throws {
        let version: Int
        do {
            version = try connection.userVersion()
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.migrate(String(describing: error))
        }
        if version > currentVersion {
            // Newer schema: refuse to touch it — no pragma, no write of any kind.
            throw StoreError.futureSchema(version)
        }
        // Only now that the schema version is known to be supported: WAL
        // writes the database header, so it must not run before this check.
        try connection.enableWriteAheadLog()
        if version == currentVersion { return }

        try connection.execute("BEGIN IMMEDIATE")
        do {
            var next = version
            if next < 1 {
                for statement in version1Statements {
                    try connection.execute(statement)
                }
                next = 1
            }
            if next < 2 {
                for statement in version2Statements {
                    try connection.execute(statement)
                }
                next = 2
            }
            if next < 3 {
                for statement in version3Statements {
                    try connection.execute(statement)
                }
                next = 3
            }
            if next < 4 {
                for statement in version4Statements {
                    try connection.execute(statement)
                }
                next = 4
            }
            try connection.setUserVersion(next)
            try connection.execute("COMMIT")
        } catch {
            try? connection.execute("ROLLBACK")
            if let storeError = error as? StoreError { throw storeError }
            throw StoreError.migrate(String(describing: error))
        }
    }

    /// Schema v1 (PLAN.md Appendix B). Executed in order inside the migration
    /// transaction; `IF NOT EXISTS` keeps a retried migration harmless.
    static let version1Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS sync_sessions (
          session_id TEXT PRIMARY KEY, server_id TEXT NOT NULL, user_uuid TEXT NOT NULL,
          rating_key TEXT NOT NULL, state TEXT NOT NULL,
          snapshot BLOB NOT NULL,
          created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, ended_at INTEGER);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_sessions_scope ON sync_sessions(server_id, user_uuid, state);
        """,
        """
        CREATE TABLE IF NOT EXISTS sync_outbox (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          row_id TEXT NOT NULL UNIQUE, session_id TEXT,
          server_id TEXT NOT NULL, user_uuid TEXT NOT NULL, rating_key TEXT NOT NULL, metadata_key TEXT,
          kind TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          payload BLOB NOT NULL, may_complete INTEGER NOT NULL DEFAULT 0, explicit INTEGER NOT NULL DEFAULT 0,
          offline INTEGER NOT NULL DEFAULT 0, event_epoch INTEGER, command_id INTEGER NOT NULL,
          base_view_count INTEGER, base_view_offset_ms INTEGER, base_last_viewed_at INTEGER,
          attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER, sent_at INTEGER,
          settle_after INTEGER, confirmed_at INTEGER, last_error TEXT,
          created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_outbox_scope ON sync_outbox(server_id, user_uuid, status, seq);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_outbox_key ON sync_outbox(server_id, user_uuid, rating_key, seq);
        """,
        """
        CREATE TABLE IF NOT EXISTS watch_state (
          server_id TEXT NOT NULL, user_uuid TEXT NOT NULL, rating_key TEXT NOT NULL,
          metadata_key TEXT, media_type TEXT, grandparent_key TEXT, parent_key TEXT,
          position_ms INTEGER NOT NULL DEFAULT 0, duration_ms INTEGER NOT NULL DEFAULT 0,
          watched INTEGER NOT NULL DEFAULT 0, play_count INTEGER NOT NULL DEFAULT 0, last_viewed_at INTEGER,
          server_watched INTEGER, server_play_count INTEGER, server_view_offset_ms INTEGER,
          server_last_viewed_at INTEGER, server_synced_at INTEGER,
          local_updated_at INTEGER NOT NULL, source TEXT NOT NULL, pending INTEGER NOT NULL DEFAULT 0,
          title TEXT, series_title TEXT, episode_code TEXT, artwork_key TEXT,
          PRIMARY KEY (server_id, user_uuid, rating_key));
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_watch_recent ON watch_state(server_id, user_uuid, last_viewed_at DESC);
        """,
        """
        CREATE TABLE IF NOT EXISTS local_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT,
          server_id TEXT NOT NULL, user_uuid TEXT NOT NULL, rating_key TEXT NOT NULL,
          media_type TEXT, title TEXT, series_title TEXT, episode_code TEXT, artwork_key TEXT,
          position_ms INTEGER, duration_ms INTEGER, event TEXT NOT NULL,
          occurred_at INTEGER NOT NULL, deleted_at INTEGER);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_history_scope ON local_history(server_id, user_uuid, occurred_at DESC);
        """,
        """
        CREATE UNIQUE INDEX IF NOT EXISTS idx_history_completed_once
          ON local_history(session_id, event) WHERE event = 'completed' AND session_id IS NOT NULL;
        """,
    ]

    /// Schema v2 (Phase 6 offline downloads, plan §4.1): additive
    /// `downloads` + `download_queue_state`. One row per item version /
    /// part / variant; the `.part` file length on disk — never a column —
    /// is the resume truth. Executed in order inside the migration
    /// transaction; `IF NOT EXISTS` keeps a retried migration harmless.
    static let version2Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS downloads (
          id TEXT PRIMARY KEY,
          server_id TEXT NOT NULL, user_uuid TEXT NOT NULL,
          rating_key TEXT NOT NULL, media_type TEXT,
          parent_rating_key TEXT, grandparent_rating_key TEXT,
          library_section_id INTEGER,
          title TEXT, series_title TEXT, episode_code TEXT, year INTEGER, duration_ms INTEGER,
          variant TEXT NOT NULL DEFAULT 'original',
          media_index INTEGER NOT NULL DEFAULT 0, part_index INTEGER NOT NULL DEFAULT 0,
          part_count INTEGER NOT NULL DEFAULT 1,
          part_key TEXT,
          part_size INTEGER,
          observed_total INTEGER,
          container TEXT, profile_label TEXT,
          root_kind TEXT NOT NULL DEFAULT 'container',
          relative_path TEXT, temp_relative_path TEXT,
          artwork_poster_path TEXT, artwork_backdrop_path TEXT,
          byte_count INTEGER, sha256 TEXT, etag TEXT, last_modified TEXT,
          status TEXT NOT NULL,
          availability TEXT NOT NULL DEFAULT 'unknown',
          failure_kind TEXT, error_message TEXT,
          attempts INTEGER NOT NULL DEFAULT 0, next_attempt_at INTEGER,
          queue_item_id TEXT, queue_status TEXT, queue_poll_after INTEGER, server_error_text TEXT,
          snapshot BLOB NOT NULL,
          created_at INTEGER NOT NULL, started_at INTEGER, completed_at INTEGER, updated_at INTEGER NOT NULL
        );
        """,
        """
        CREATE UNIQUE INDEX IF NOT EXISTS idx_downloads_unique
          ON downloads(server_id, user_uuid, rating_key, media_index, part_index, variant);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_downloads_status ON downloads(server_id, user_uuid, status, updated_at);
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_downloads_section ON downloads(server_id, user_uuid, library_section_id, media_type);
        """,
        """
        CREATE TABLE IF NOT EXISTS download_queue_state (
          server_id TEXT NOT NULL, user_uuid TEXT NOT NULL,
          queue_id TEXT NOT NULL, updated_at INTEGER NOT NULL,
          PRIMARY KEY (server_id, user_uuid));
        """,
    ]

    /// Schema v3 (watchlist tab): additive per-profile account watchlist
    /// cache. `metadata` is the JSON-encoded provider metadata item; the
    /// server match columns are refreshed on every online load and remain
    /// advisory while offline.
    static let version3Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS watchlist_cache (
          user_id TEXT NOT NULL,
          rating_key TEXT NOT NULL,
          position INTEGER NOT NULL,
          metadata BLOB NOT NULL,
          server_id TEXT,
          server_rating_key TEXT,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (user_id, rating_key));
        """,
        """
        CREATE INDEX IF NOT EXISTS idx_watchlist_position
          ON watchlist_cache(user_id, position);
        """,
    ]

    /// Schema v4 (2026-12-30 perf option 2): additive persisted server
    /// GUID→ratingKey index for watchlist availability matching — one scan
    /// per server per TTL window instead of a rescan on every launch. Rows
    /// carry no tokens or personal data (GUIDs and ratingKeys only) and are
    /// server-scoped, so profile switches and sign-outs keep them.
    static let version4Statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS server_guid_index (
          server_id TEXT NOT NULL,
          guid TEXT NOT NULL,
          rating_key TEXT NOT NULL,
          fetched_at INTEGER NOT NULL,
          PRIMARY KEY (server_id, guid));
        """,
    ]
}
