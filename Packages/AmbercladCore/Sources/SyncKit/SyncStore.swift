import Foundation

public enum SyncSessionState: String, Sendable, Equatable, Codable {
    case active
    case ended
    case frozen
}

/// Persisted playback sync session: its tracker snapshot is the durable
/// "brain" that recovery restores (PLAN.md Decision 2).
public struct SyncSessionRecord: Sendable, Equatable, Codable, Identifiable {
    public var id: UUID { sessionID }
    public var sessionID: UUID
    public var scope: SyncScope
    public var ratingKey: String
    public var state: SyncSessionState
    public var snapshot: PlaybackSyncTracker.Snapshot
    public var updatedAt: Int

    public init(sessionID: UUID, scope: SyncScope, ratingKey: String, state: SyncSessionState,
                snapshot: PlaybackSyncTracker.Snapshot, updatedAt: Int) {
        self.sessionID = sessionID
        self.scope = scope
        self.ratingKey = ratingKey
        self.state = state
        self.snapshot = snapshot
        self.updatedAt = updatedAt
    }
}

/// One atomic store transaction: every field lands together or not at all.
public struct SyncCommit: Sendable, Equatable {
    public var upsertSessions: [SyncSessionRecord]
    public var deleteSessionIDs: [UUID]
    public var upsertRows: [OutboxRow]
    public var deleteRowIDs: [String]
    public var upsertMirror: [WatchStateRow]
    public var history: [HistoryEntry]
    /// Keys whose mirror `pending` flag clears (no unconfirmed rows remain).
    public var clearMirrorPending: [WatchStateKey]

    public init(upsertSessions: [SyncSessionRecord] = [], deleteSessionIDs: [UUID] = [],
                upsertRows: [OutboxRow] = [], deleteRowIDs: [String] = [],
                upsertMirror: [WatchStateRow] = [], history: [HistoryEntry] = [],
                clearMirrorPending: [WatchStateKey] = []) {
        self.upsertSessions = upsertSessions
        self.deleteSessionIDs = deleteSessionIDs
        self.upsertRows = upsertRows
        self.deleteRowIDs = deleteRowIDs
        self.upsertMirror = upsertMirror
        self.history = history
        self.clearMirrorPending = clearMirrorPending
    }
}

public struct SyncCommitResult: Sendable, Equatable {
    /// Rows that were new to the store, carrying their store-assigned `seq`.
    public var insertedRows: [OutboxRow]

    public init(insertedRows: [OutboxRow] = []) {
        self.insertedRows = insertedRows
    }
}

/// Counts of locally stored sync data removed by `SyncStore.wipeScope(_:)`.
/// Every count is scoped to the wiped scope; other scopes are untouched.
public struct ScopeWipeResult: Sendable, Equatable, Codable {
    public var scope: SyncScope
    public var sessions: Int
    public var rows: Int
    public var mirrorRows: Int
    public var history: Int

    public init(scope: SyncScope, sessions: Int = 0, rows: Int = 0, mirrorRows: Int = 0,
                history: Int = 0) {
        self.scope = scope
        self.sessions = sessions
        self.rows = rows
        self.mirrorRows = mirrorRows
        self.history = history
    }
}

/// Durable store contract for the sync engine (sync sessions + tracker
/// snapshots, outbox rows, watch-state mirror, local history).
///
/// Every method is scoped — there is no unscoped read or write API — and
/// `commit(_:)` is a single transaction so a session snapshot, its emitted
/// outbox rows, the mirror update and history entries cannot diverge.
public protocol SyncStore: Sendable {
    func loadSessions(scope: SyncScope) async throws -> [SyncSessionRecord]
    func rows(scope: SyncScope) async throws -> [OutboxRow]
    /// Atomically applies all parts of the commit. Newly inserted rows get a
    /// store-assigned monotonic per-scope `seq` (returned in the result);
    /// existing rows keep their original `seq`.
    func commit(_ commit: SyncCommit) async throws -> SyncCommitResult
    func mirror(scope: SyncScope, ratingKey: String) async throws -> WatchStateRow?
    func mirrorRows(scope: SyncScope) async throws -> [WatchStateRow]
    func history(scope: SyncScope, includeDeleted: Bool, limit: Int?) async throws -> [HistoryEntry]
    func clearHistory(scope: SyncScope, now: Int) async throws
    func deleteHistory(scope: SyncScope, id: Int64, now: Int) async throws
    /// Deletes ALL locally stored sync data for `scope` — sessions, outbox
    /// rows, watch-state mirror rows and local history (tombstones included)
    /// — and returns the deleted counts. Never touches another scope and never
    /// touches Plex watch state. Called only after explicit user confirmation
    /// on sign-out (PLAN.md §4.2).
    func wipeScope(_ scope: SyncScope) async throws -> ScopeWipeResult
}
