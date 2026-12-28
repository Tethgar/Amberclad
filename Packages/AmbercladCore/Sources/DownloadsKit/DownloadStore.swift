import Foundation

/// The downloads repository surface (Phase 6 PLAN §4.3). Implemented by
/// `SQLiteDownloadsStore` (AmbercladStore, schema v2) and
/// `InMemoryDownloadsStore` (tests).
///
/// Every statement binds `server_id` + `user_uuid` in its WHERE — there is
/// no unscoped path, matching `SyncStore`. The store never touches the
/// filesystem: `wipeScope` returns counts, and the coordinator deletes files
/// after user confirmation.
public protocol DownloadsStore: Sendable {
    /// One record by id within the scope, or nil.
    func record(id: String, scope: DownloadScope) async throws -> DownloadRecord?

    /// All records of the scope, ordered `updated_at` DESC.
    func records(scope: DownloadScope) async throws -> [DownloadRecord]

    /// All records of the scope for one item (all versions/parts/variants).
    func records(scope: DownloadScope, ratingKey: String) async throws -> [DownloadRecord]

    /// All records of the scope in one library section (offline Library).
    func records(scope: DownloadScope, sectionID: Int) async throws -> [DownloadRecord]

    /// Full-row write; the engine owns all transitions.
    func upsert(_ record: DownloadRecord) async throws

    /// Removes the row (the coordinator removes files separately).
    func delete(id: String, scope: DownloadScope) async throws

    /// The scope's `/downloadQueue` id, if one was created.
    func queueState(scope: DownloadScope) async throws -> DownloadQueueState?

    /// Sets or clears the scope's queue id.
    func setQueueState(_ state: DownloadQueueState?, scope: DownloadScope) async throws

    /// Deletes every row of one scope; returns the row count. Files are
    /// removed by the caller, never here.
    func wipeScope(_ scope: DownloadScope) async throws -> DownloadWipeResult
}

/// Result of a scoped wipe: the scope and how many rows it held.
public struct DownloadWipeResult: Sendable, Equatable, Hashable {
    public var scope: DownloadScope
    public var rows: Int

    public init(scope: DownloadScope, rows: Int) {
        self.scope = scope
        self.rows = rows
    }
}
