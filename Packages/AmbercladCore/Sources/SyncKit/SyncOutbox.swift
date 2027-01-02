import Foundation
import PlexKit

/// One durable outbox row (PLAN.md Appendix B `sync_outbox`). Emitted by the
/// tracker / explicit intents, coalesced before insert, sent serially per
/// scope, and removed only when confirmed, discarded, or superseded.
public struct OutboxRow: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case timeline
        case scrobble
        case unscrobble
        case refetch
    }

    public enum Status: String, Codable, Sendable {
        case pending
        /// Persisted before the network call starts; an interrupted `sending`
        /// row is reconciled on recovery, never blindly resent.
        case sending
        /// 2xx received, the server effect is not yet confirmed by a refetch.
        case sentUnconfirmed
        /// Terminal-for-now: surfaced in Sync Status with Retry/Discard.
        case failed
        /// The server changed in a way that contradicts the local intent.
        case conflict
    }

    public var id: String { rowID }

    /// Client-assigned UUID string (idempotency key).
    public var rowID: String
    /// Store-assigned, monotonic per scope; clock-jump-proof ordering.
    public var seq: Int64
    /// Playback session that produced the row; nil for explicit intents.
    public var sessionID: UUID?
    public var scope: SyncScope
    public var ratingKey: String
    public var kind: Kind
    public var status: Status
    public var payload: OutboxPayload
    /// True when this timeline report is at/after the completion threshold.
    public var mayComplete: Bool
    /// True for user-initiated mark-watched / mark-unwatched intents.
    public var explicit: Bool
    /// Enqueued while connectivity was offline → send `offline=1`.
    public var offline: Bool
    /// The report's `updated` epoch (event time, not send time).
    public var eventEpoch: Int
    /// Tracker-assigned command id (ack routing).
    public var commandID: Int
    /// Server watch state captured at enqueue, for ambiguous-send reconciliation.
    public var base: ServerWatchBase?
    public var attempts: Int
    public var nextAttemptAt: Int?
    public var sentAt: Int?
    public var settleAfter: Int?
    public var confirmedAt: Int?
    /// Redacted only (`PlexRedactor`); never a token or raw credential.
    public var lastError: String?
    public var createdAt: Int
    public var updatedAt: Int

    public init(rowID: String = UUID().uuidString, seq: Int64 = 0, sessionID: UUID? = nil,
                scope: SyncScope, ratingKey: String, kind: Kind, status: Status = .pending,
                payload: OutboxPayload, mayComplete: Bool = false, explicit: Bool = false,
                offline: Bool = false, eventEpoch: Int, commandID: Int,
                base: ServerWatchBase? = nil, attempts: Int = 0, nextAttemptAt: Int? = nil,
                sentAt: Int? = nil, settleAfter: Int? = nil, confirmedAt: Int? = nil,
                lastError: String? = nil, createdAt: Int, updatedAt: Int) {
        self.rowID = rowID
        self.seq = seq
        self.sessionID = sessionID
        self.scope = scope
        self.ratingKey = ratingKey
        self.kind = kind
        self.status = status
        self.payload = payload
        self.mayComplete = mayComplete
        self.explicit = explicit
        self.offline = offline
        self.eventEpoch = eventEpoch
        self.commandID = commandID
        self.base = base
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.sentAt = sentAt
        self.settleAfter = settleAfter
        self.confirmedAt = confirmedAt
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// The wire action a row represents. Timeline rows carry the exact report
/// (query items, `updated` epoch, `offline` flag) that will be sent.
public enum OutboxPayload: Sendable, Equatable, Codable {
    case timeline(TimelineReport)
    case explicit
    case refetch
}

/// Watch state captured at enqueue time so an ambiguous outcome can be
/// reconciled: if the server still matches `base`, the effect was not applied.
public struct ServerWatchBase: Sendable, Equatable, Codable {
    public var viewCount: Int?
    public var viewOffsetMs: Int?
    public var lastViewedAt: Int?

    public init(viewCount: Int? = nil, viewOffsetMs: Int? = nil, lastViewedAt: Int? = nil) {
        self.viewCount = viewCount
        self.viewOffsetMs = viewOffsetMs
        self.lastViewedAt = lastViewedAt
    }

    public init(_ state: PlexWatchState) {
        self.viewCount = state.viewCount
        self.viewOffsetMs = state.viewOffsetMs
        self.lastViewedAt = state.lastViewedAt
    }
}

/// Result of coalescing one command into the outbox.
public struct OutboxMutation: Sendable, Equatable {
    /// Every row after the mutation — untouched rows for other keys/scopes
    /// included — sorted by `seq`.
    public var rows: [OutboxRow]
    /// Rows to insert or update in the store, sorted by `seq`.
    public var upserted: [OutboxRow]
    /// Rows superseded/obsolete and removed by the coalescing rules.
    public var deletedRowIDs: [String]
    /// The row that now represents this enqueue: created, updated in place,
    /// or the existing row a duplicate command was folded into. `nil` when the
    /// command was folded away as a no-op (e.g. an automatic completion
    /// scrobble swallowed by a live explicit intent).
    public var row: OutboxRow?

    public init(rows: [OutboxRow], upserted: [OutboxRow], deletedRowIDs: [String], row: OutboxRow?) {
        self.rows = rows
        self.upserted = upserted
        self.deletedRowIDs = deletedRowIDs
        self.row = row
    }
}

/// Pure implementation of the PLAN.md Appendix C.2 coalescing table.
///
/// Invariants:
/// - Nothing coalesces across keys or scopes; rows for other keys/scopes are
///   returned untouched in `OutboxMutation.rows`.
/// - `sending` / `sentUnconfirmed` rows are never modified: new work for the
///   key gets a fresh row ID and a higher `seq` and queues behind them.
/// - At most one pending timeline row exists per session/key.
/// - A pending/in-flight `mayComplete` timeline row is never overwritten and
///   blocks later completion rows: later timelines queue behind it as plain
///   progress reports.
public enum OutboxCoalescer {
    /// Coalesces `command` into `existing`. Pure and deterministic given its
    /// inputs (fresh UUIDs are minted only for new rows).
    ///
    /// - Parameters:
    ///   - sessionID: the producing playback session; pass nil for explicit
    ///     intents (the row carries `sessionID == nil`).
    ///   - existing: the rows currently known for the scope (other keys and
    ///     scopes may be present; they are returned untouched).
    ///   - now: wall-clock Unix epoch seconds; stamped on `updatedAt`/`eventEpoch`.
    ///   - offline: enqueue happened while connectivity was offline.
    ///   - base: server watch state captured at enqueue (explicit intents /
    ///     reconciliation); nil for passive reports.
    public static func enqueue(command: SyncCommand, sessionID: UUID?, scope: SyncScope,
                               policy: WatchPolicy, existing: [OutboxRow], now: TimeInterval,
                               offline: Bool = false, base: ServerWatchBase? = nil) -> OutboxMutation {
        let nowInt = Int(now)
        func isForKey(_ row: OutboxRow) -> Bool {
            row.scope == scope && row.ratingKey == command.ratingKey
        }
        var keyRows = existing.filter(isForKey)
        let otherRows = existing.filter { !isForKey($0) }
        // Provisional seq for new rows: monotonic within the scope. The store
        // assigns the authoritative per-scope seq at commit time.
        var nextSeq = (existing.filter { $0.scope == scope }.map(\.seq).max() ?? 0) + 1
        var upserted: [OutboxRow] = []
        var deleted: [String] = []
        var primary: OutboxRow?

        func isLive(_ row: OutboxRow) -> Bool {
            row.status == .pending || row.status == .sending || row.status == .sentUnconfirmed
        }
        func isInFlight(_ row: OutboxRow) -> Bool {
            row.status == .sending || row.status == .sentUnconfirmed
        }
        func isExplicitKind(_ kind: OutboxRow.Kind) -> Bool {
            kind == .scrobble || kind == .unscrobble
        }
        /// A live user-initiated intent row (explicit scrobble/unscrobble).
        func isLiveExplicitIntent(_ row: OutboxRow) -> Bool {
            isExplicitKind(row.kind) && row.explicit && isLive(row)
        }
        /// Any live row that owns watched-state intent: a live user intent
        /// (explicit scrobble or unscrobble) or the tracker's automatic
        /// completion scrobble.
        func isLiveWatchedIntent(_ row: OutboxRow) -> Bool {
            guard isLive(row) else { return false }
            if row.kind == .scrobble { return true }
            return row.kind == .unscrobble && row.explicit
        }
        func allocateSeq() -> Int64 {
            defer { nextSeq += 1 }
            return nextSeq
        }
        func newRow(kind: OutboxRow.Kind, payload: OutboxPayload, mayComplete: Bool, explicit: Bool,
                    eventEpoch: Int) -> OutboxRow {
            OutboxRow(rowID: UUID().uuidString, seq: allocateSeq(), sessionID: sessionID, scope: scope,
                      ratingKey: command.ratingKey, kind: kind, status: .pending, payload: payload,
                      mayComplete: mayComplete, explicit: explicit, offline: offline,
                      eventEpoch: eventEpoch, commandID: command.id, base: base, attempts: 0,
                      nextAttemptAt: nil, sentAt: nil, settleAfter: nil, confirmedAt: nil,
                      lastError: nil, createdAt: nowInt, updatedAt: nowInt)
        }

        switch command.kind {
        case .timeline(let report):
            var mayComplete = command.mayComplete
                || policy.isPastThreshold(timeMs: report.timeMs, durationMs: report.durationMs)

            // Rule: a live watched-state intent wins over automatic completion
            // — the timeline stays a plain progress report. That covers a live
            // user intent (explicit scrobble OR explicit unscrobble — an
            // unscrobble must never be followed by an automatic completion)
            // and, as before, the tracker's automatic completion scrobble.
            // This implements C.4's "cancel unsent automatic completion" at
            // row level: explicit intents are never superseded or re-queued.
            //
            // Documented residual edge: an unwatch followed by a resume that
            // lands near the threshold inside the sub-second pre-send window
            // can let PMS auto-complete from an already-sent report and then
            // apply the unscrobble — the net server state is unwatched, which
            // matches the user's explicit intent.
            if keyRows.contains(where: isLiveWatchedIntent) {
                mayComplete = false
            }

            // Rule: an unsettled may_complete timeline is confirmed/settled
            // first. Later timelines queue behind it and never trigger a
            // second completion (downgraded to a progress report).
            let mayCompleteBlocker = keyRows.contains {
                $0.kind == .timeline && $0.mayComplete && isLive($0)
            }
            if mayCompleteBlocker {
                // Keep one plain progress row queued behind the completion
                // blocker. Replacing that row bounds offline heartbeat growth
                // without dropping or overwriting the completion protection.
                if let index = keyRows.lastIndex(where: {
                    $0.kind == .timeline && $0.status == .pending && !$0.mayComplete
                        && $0.sessionID == sessionID
                }) {
                    var row = keyRows[index]
                    row.payload = .timeline(report)
                    row.mayComplete = false
                    row.offline = offline
                    row.eventEpoch = report.updated
                    row.commandID = command.id
                    row.updatedAt = nowInt
                    if let base { row.base = base }
                    keyRows[index] = row
                    upserted.append(row)
                    primary = row
                } else {
                    let row = newRow(kind: .timeline, payload: .timeline(report), mayComplete: false,
                                     explicit: false, eventEpoch: report.updated)
                    keyRows.append(row)
                    upserted.append(row)
                    primary = row
                }
            } else {
                // Rule: a new session start for the key drops the old session's
                // unsent passive progress. Completion-shaped (`mayComplete`)
                // rows are never dropped here — they are completion-affecting
                // and would have blocked above, so they settle first.
                if let sessionID {
                    let stale = keyRows.filter {
                        $0.kind == .timeline && $0.status == .pending && !$0.mayComplete
                            && $0.sessionID != sessionID
                    }
                    if !stale.isEmpty {
                        let staleIDs = Set(stale.map(\.rowID))
                        keyRows.removeAll { staleIDs.contains($0.rowID) }
                        deleted.append(contentsOf: stale.map(\.rowID))
                    }
                }

                // Rule: a newer passive timeline for the same session replaces
                // the pending row's payload in place (original seq kept) and
                // promotes mayComplete when it crosses the watched rule.
                if let index = keyRows.lastIndex(where: {
                    $0.kind == .timeline && $0.status == .pending && !$0.mayComplete
                        && $0.sessionID == sessionID
                }) {
                    var row = keyRows[index]
                    row.payload = .timeline(report)
                    row.mayComplete = mayComplete
                    row.offline = offline
                    row.eventEpoch = report.updated
                    row.commandID = command.id
                    row.updatedAt = nowInt
                    if let base { row.base = base }
                    keyRows[index] = row
                    upserted.append(row)
                    primary = row
                } else {
                    let row = newRow(kind: .timeline, payload: .timeline(report),
                                     mayComplete: mayComplete, explicit: false,
                                     eventEpoch: report.updated)
                    keyRows.append(row)
                    upserted.append(row)
                    primary = row
                }
            }

        case .scrobble, .unscrobble:
            let kind: OutboxRow.Kind = command.kind == .scrobble ? .scrobble : .unscrobble
            // `command.explicit` distinguishes user-initiated intents from the
            // tracker's automatic completion scrobble (retry budget, settle
            // window, and history recording all key off this flag).
            let explicitCommand = command.explicit

            // Rule: automatic completion commands (the tracker's confirm-first
            // scrobble, `explicit == false`) never mutate, replace, or queue
            // behind a user's explicit intent. While any live explicit intent
            // row exists for the key, the automatic command is a no-op folded
            // away here: no row is created or changed and the explicit row
            // keeps its kind, explicit flag and base snapshot.
            if !explicitCommand, keyRows.contains(where: isLiveExplicitIntent) {
                primary = nil
            } else if keyRows.contains(where: { isExplicitKind($0.kind) && isInFlight($0) }) {
                // Rule: a sending / sent_unconfirmed row is never overwritten —
                // same or opposite intent, the newer intent queues behind it;
                // the settle/confirm result decides whether the later intent
                // is a no-op or must be sent.
                let row = newRow(kind: kind, payload: .explicit, mayComplete: false, explicit: explicitCommand,
                                 eventEpoch: nowInt)
                keyRows.append(row)
                upserted.append(row)
                primary = row
            } else if let index = keyRows.lastIndex(where: {
                isExplicitKind($0.kind) && $0.status == .pending
            }) {
                // Rule: pending explicit intents collapse to the latest intent
                // in place — same kind dedupes, opposite kind replaces (and any
                // other pending explicit row is superseded).
                var row = keyRows[index]
                row.kind = kind
                row.payload = .explicit
                row.sessionID = sessionID
                row.explicit = explicitCommand
                row.mayComplete = false
                row.status = .pending
                row.offline = offline
                row.eventEpoch = nowInt
                row.commandID = command.id
                row.updatedAt = nowInt
                if let base { row.base = base }
                let superseded = keyRows.filter {
                    $0.rowID != row.rowID && isExplicitKind($0.kind) && $0.status == .pending
                }
                if !superseded.isEmpty {
                    let ids = Set(superseded.map(\.rowID))
                    keyRows.removeAll { ids.contains($0.rowID) }
                    deleted.append(contentsOf: superseded.map(\.rowID))
                }
                if let target = keyRows.firstIndex(where: { $0.rowID == row.rowID }) {
                    keyRows[target] = row
                }
                upserted.append(row)
                primary = row
            } else {
                let row = newRow(kind: kind, payload: .explicit, mayComplete: false, explicit: explicitCommand,
                                 eventEpoch: nowInt)
                keyRows.append(row)
                upserted.append(row)
                primary = row
            }

        case .refetch:
            // Rule: at most one pending/active refetch per session.
            if let existingRefetch = keyRows.first(where: {
                $0.kind == .refetch && isLive($0) && $0.sessionID == sessionID
            }) {
                primary = existingRefetch
            } else {
                let row = newRow(kind: .refetch, payload: .refetch, mayComplete: false, explicit: false,
                                 eventEpoch: nowInt)
                keyRows.append(row)
                upserted.append(row)
                primary = row
            }
        }

        let rows = (otherRows + keyRows).sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.rowID < rhs.rowID
        }
        return OutboxMutation(rows: rows, upserted: upserted.sorted { $0.seq < $1.seq },
                              deletedRowIDs: deleted, row: primary)
    }
}
