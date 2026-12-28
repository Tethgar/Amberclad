import Foundation

/// In-memory `DownloadsStore` test double (Phase 6). Models the SQLite
/// store's scoping and ordering semantics: rows live per scope, `records`
/// come back `updated_at` DESC (ties broken by `createdAt` DESC then id for
/// determinism), and `wipeScope` only touches one scope.
public actor InMemoryDownloadsStore: DownloadsStore {
    private var rowsByScope: [DownloadScope: [String: DownloadRecord]] = [:]
    private var queueStates: [DownloadScope: DownloadQueueState] = [:]

    public init() {}

    private func sorted(_ records: [DownloadRecord]) -> [DownloadRecord] {
        records.sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            return a.id < b.id
        }
    }

    public func record(id: String, scope: DownloadScope) async throws -> DownloadRecord? {
        rowsByScope[scope]?[id]
    }

    private func allRecords(scope: DownloadScope) -> [DownloadRecord] {
        guard let rows = rowsByScope[scope] else { return [] }
        return Array(rows.values)
    }

    public func records(scope: DownloadScope) async throws -> [DownloadRecord] {
        sorted(allRecords(scope: scope))
    }

    public func records(scope: DownloadScope, ratingKey: String) async throws -> [DownloadRecord] {
        sorted(allRecords(scope: scope).filter { $0.ratingKey == ratingKey })
    }

    public func records(scope: DownloadScope, sectionID: Int) async throws -> [DownloadRecord] {
        sorted(allRecords(scope: scope).filter { $0.librarySectionID == sectionID })
    }

    public func upsert(_ record: DownloadRecord) async throws {
        var rows = rowsByScope[record.scope] ?? [:]
        rows[record.id] = record
        rowsByScope[record.scope] = rows
    }

    public func delete(id: String, scope: DownloadScope) async throws {
        rowsByScope[scope]?.removeValue(forKey: id)
    }

    public func queueState(scope: DownloadScope) async throws -> DownloadQueueState? {
        queueStates[scope]
    }

    public func setQueueState(_ state: DownloadQueueState?, scope: DownloadScope) async throws {
        if let state {
            queueStates[scope] = state
        } else {
            queueStates.removeValue(forKey: scope)
        }
    }

    public func wipeScope(_ scope: DownloadScope) async throws -> DownloadWipeResult {
        let removed = rowsByScope[scope]?.count ?? 0
        rowsByScope.removeValue(forKey: scope)
        queueStates.removeValue(forKey: scope)
        return DownloadWipeResult(scope: scope, rows: removed)
    }
}
