import Foundation

/// Current connectivity/auth state of the active scope for sync.
public enum SyncConnectivity: String, Sendable, Equatable, Codable {
    /// Unknown until the first send/read outcome.
    case unknown
    case online
    /// Transport failures: rows back off and retry; nothing is dropped.
    case offline
    /// 401/403/498 or an expired token: the sender is parked, rows are kept.
    case needsAuth
}

/// How remote watch-state changes are currently detected.
public enum SyncRemoteMode: String, Sendable, Equatable, Codable {
    /// Periodic + trigger-driven metadata polling (the required default).
    case polling
    /// A push hint source (SSE) is connected; polling stays as a backstop.
    case push
    /// Inactive/occluded: polling paused.
    case paused
}

/// Compact projection of one outbox row for Sync Status UI.
public struct SyncRowSummary: Sendable, Equatable, Codable, Identifiable {
    public var id: String { rowID }
    public var rowID: String
    public var ratingKey: String
    public var kind: OutboxRow.Kind
    public var status: OutboxRow.Status
    public var attempts: Int
    /// Redacted error text only; never credentials or URLs with tokens.
    public var lastError: String?
    public var updatedAt: Int

    public init(rowID: String, ratingKey: String, kind: OutboxRow.Kind, status: OutboxRow.Status,
                attempts: Int, lastError: String? = nil, updatedAt: Int) {
        self.rowID = rowID
        self.ratingKey = ratingKey
        self.kind = kind
        self.status = status
        self.attempts = attempts
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    public init(_ row: OutboxRow) {
        self.init(rowID: row.rowID, ratingKey: row.ratingKey, kind: row.kind, status: row.status,
                  attempts: row.attempts, lastError: row.lastError, updatedAt: row.updatedAt)
    }
}

/// Scoped snapshot of the sync subsystem's state for Sync Status/diagnostics.
/// Counts are always scoped to `scope`; rows never cross scopes.
public struct SyncStatusSnapshot: Sendable, Equatable, Codable {
    public var scope: SyncScope
    public var pending: Int
    public var sending: Int
    public var unconfirmed: Int
    public var failed: Int
    public var conflict: Int
    public var lastConfirmedAt: Int?
    public var lastError: String?
    public var connectivity: SyncConnectivity
    public var remoteMode: SyncRemoteMode
    public var lastRemoteCheckAt: Int?
    public var rows: [SyncRowSummary]

    public init(scope: SyncScope, pending: Int = 0, sending: Int = 0, unconfirmed: Int = 0,
                failed: Int = 0, conflict: Int = 0, lastConfirmedAt: Int? = nil,
                lastError: String? = nil, connectivity: SyncConnectivity = .unknown,
                remoteMode: SyncRemoteMode = .polling, lastRemoteCheckAt: Int? = nil,
                rows: [SyncRowSummary] = []) {
        self.scope = scope
        self.pending = pending
        self.sending = sending
        self.unconfirmed = unconfirmed
        self.failed = failed
        self.conflict = conflict
        self.lastConfirmedAt = lastConfirmedAt
        self.lastError = lastError
        self.connectivity = connectivity
        self.remoteMode = remoteMode
        self.lastRemoteCheckAt = lastRemoteCheckAt
        self.rows = rows
    }
}
