import Foundation

/// In-memory `SyncStore` test double. Models the SQLite store's ordering and
/// scoping semantics (store-assigned monotonic per-scope `seq`, one
/// `completed` history event per session, clear-as-tombstone) so the engine
/// can be exercised deterministically. `copyForRestart()` simulates a process
/// restart: the original can be discarded while the copy keeps everything
/// that was committed.
public actor SyncInMemoryStore: SyncStore {
    private struct State: Sendable {
        var sessions: [UUID: SyncSessionRecord] = [:]
        var rows: [String: OutboxRow] = [:]
        var mirror: [WatchStateKey: WatchStateRow] = [:]
        var history: [HistoryEntry] = []
        var seqByScope: [SyncScope: Int64] = [:]
        var nextHistoryID: Int64 = 1
    }

    private var state: State

    public init() {
        self.state = State()
    }

    private init(state: State) {
        self.state = state
    }

    /// Independent copy of the currently committed state (crash/restart test
    /// seam). The copy shares no storage with this actor.
    public func copyForRestart() -> SyncInMemoryStore {
        SyncInMemoryStore(state: state)
    }

    // MARK: - Queries

    public func loadSessions(scope: SyncScope) async throws -> [SyncSessionRecord] {
        state.sessions.values
            .filter { $0.scope == scope }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.sessionID.uuidString < rhs.sessionID.uuidString
            }
    }

    public func rows(scope: SyncScope) async throws -> [OutboxRow] {
        state.rows.values
            .filter { $0.scope == scope }
            .sorted { lhs, rhs in
                if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
                return lhs.rowID < rhs.rowID
            }
    }

    public func mirror(scope: SyncScope, ratingKey: String) async throws -> WatchStateRow? {
        state.mirror[WatchStateKey(scope: scope, ratingKey: ratingKey)]
    }

    public func mirrorRows(scope: SyncScope) async throws -> [WatchStateRow] {
        state.mirror.values
            .filter { $0.scope == scope }
            .sorted { lhs, rhs in
                let left = lhs.lastViewedAt ?? Int.min
                let right = rhs.lastViewedAt ?? Int.min
                if left != right { return left > right }
                return lhs.ratingKey < rhs.ratingKey
            }
    }

    public func history(scope: SyncScope, includeDeleted: Bool, limit: Int?) async throws -> [HistoryEntry] {
        var entries = state.history.filter {
            $0.scope == scope && (includeDeleted || $0.deletedAt == nil)
        }
        entries.sort { lhs, rhs in
            if lhs.occurredAt != rhs.occurredAt { return lhs.occurredAt > rhs.occurredAt }
            return lhs.id > rhs.id
        }
        if let limit, limit >= 0, entries.count > limit {
            entries = Array(entries.prefix(limit))
        }
        return entries
    }

    // MARK: - Mutations

    public func commit(_ commit: SyncCommit) async throws -> SyncCommitResult {
        for session in commit.upsertSessions {
            state.sessions[session.sessionID] = session
        }
        for sessionID in commit.deleteSessionIDs {
            state.sessions.removeValue(forKey: sessionID)
        }
        for rowID in commit.deleteRowIDs {
            state.rows.removeValue(forKey: rowID)
        }
        var inserted: [OutboxRow] = []
        for row in commit.upsertRows {
            var stored = row
            if let existing = state.rows[row.rowID] {
                // Updates keep the original store-assigned seq.
                stored.seq = existing.seq
            } else {
                let next = (state.seqByScope[row.scope] ?? 0) + 1
                state.seqByScope[row.scope] = next
                stored.seq = next
                inserted.append(stored)
            }
            state.rows[row.rowID] = stored
        }
        for row in commit.upsertMirror {
            state.mirror[row.key] = row
        }
        for key in commit.clearMirrorPending {
            guard var row = state.mirror[key] else { continue }
            row.pending = false
            state.mirror[key] = row
        }
        for entry in commit.history {
            var stored = entry
            if stored.id == 0 {
                stored.id = state.nextHistoryID
            }
            // Mirrors the unique index: at most one `completed` event per session.
            if stored.event == .completed, let sessionID = stored.sessionID,
               state.history.contains(where: {
                   $0.sessionID == sessionID && $0.event == .completed && $0.id != stored.id
               }) {
                continue
            }
            state.nextHistoryID = max(state.nextHistoryID, stored.id + 1)
            if let index = state.history.firstIndex(where: { $0.id == stored.id }) {
                state.history[index] = stored
            } else {
                state.history.append(stored)
            }
        }
        return SyncCommitResult(insertedRows: inserted)
    }

    /// Writes tombstones for every visible entry in the scope. Never touches
    /// outbox rows, the mirror, or other scopes.
    public func clearHistory(scope: SyncScope, now: Int) async throws {
        for index in state.history.indices
        where state.history[index].scope == scope && state.history[index].deletedAt == nil {
            state.history[index].deletedAt = now
        }
    }

    public func deleteHistory(scope: SyncScope, id: Int64, now: Int) async throws {
        for index in state.history.indices
        where state.history[index].scope == scope && state.history[index].id == id
            && state.history[index].deletedAt == nil {
            state.history[index].deletedAt = now
        }
    }

    /// Deletes all sessions, outbox rows, mirror rows and history entries for
    /// `scope` only; other scopes keep their rows and sequence counters.
    public func wipeScope(_ scope: SyncScope) async throws -> ScopeWipeResult {
        let sessionIDs = state.sessions.values.filter { $0.scope == scope }.map(\.sessionID)
        for id in sessionIDs { state.sessions.removeValue(forKey: id) }
        let rowIDs = state.rows.values.filter { $0.scope == scope }.map(\.rowID)
        for id in rowIDs { state.rows.removeValue(forKey: id) }
        let mirrorKeys = state.mirror.keys.filter { $0.scope == scope }
        for key in mirrorKeys { state.mirror.removeValue(forKey: key) }
        let historyCount = state.history.filter { $0.scope == scope }.count
        state.history.removeAll { $0.scope == scope }
        state.seqByScope.removeValue(forKey: scope)
        return ScopeWipeResult(scope: scope, sessions: sessionIDs.count, rows: rowIDs.count,
                               mirrorRows: mirrorKeys.count, history: historyCount)
    }
}
