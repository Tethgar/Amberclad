import Foundation
import PlexKit
import PlaybackKit

/// Result of a bounded flush (scope switch / termination).
public enum FlushOutcome: Sendable, Equatable {
    /// There was no live work to flush.
    case idle
    /// Everything that was due has been sent/confirmed.
    case flushed
    /// The bounded flush ended with live rows still durable for a later run.
    case timedOut(remaining: Int)
}

/// Durable, reconciling watch-state sync engine (PLAN.md Decision 2 /
/// Appendix C). Actor-isolated; all clocks are injected via `now:` and all
/// network I/O goes through `SyncTransport`. Every mutation is persisted
/// through `SyncStore.commit` (one transaction per change set), and a row is
/// persisted as `sending` *before* its network call so a crash mid-send is
/// always reconciled rather than blindly resent.
public actor SyncEngine {
    public typealias TransportProvider = @Sendable (SyncScope) -> (any SyncTransport)?

    private struct SendTimeout: Error {}

    private struct SessionRuntime {
        var sessionID: UUID
        var scope: SyncScope
        var ratingKey: String
        var tracker: PlaybackSyncTracker
        var historyItem: HistoryItemSnapshot?
        /// `.active` accepts events/ticks; `.ended` drains final rows;
        /// `.frozen` (scope switched away) never sends.
        var state: SyncSessionState
        var lastMirrorWriteAt: TimeInterval?
        var completedRecorded: Bool
    }

    /// The engine's coalescer policy never second-guesses the tracker's
    /// `mayComplete` (a timeline past 100 % is the only auto-promotion; real
    /// thresholds/credits come from the tracker's policy).
    private static let coalescePolicy = WatchPolicy(thresholdPercent: 100, playedAtBehaviour: 1)

    private struct RowBatch {
        var rows: [OutboxRow]
        var upserted: [String: OutboxRow] = [:]
        var deleted: Set<String> = []
        /// Keys whose mirror row must be re-examined/upserted in the commit.
        var affectedKeys: Set<String> = []

        init(rows: [OutboxRow]) {
            self.rows = rows.sorted { lhs, rhs in
                if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
                return lhs.rowID < rhs.rowID
            }
        }

        mutating func put(_ row: OutboxRow) {
            rows.removeAll { $0.rowID == row.rowID }
            rows.append(row)
            rows.sort { lhs, rhs in
                if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
                return lhs.rowID < rhs.rowID
            }
            upserted[row.rowID] = row
            deleted.remove(row.rowID)
            affectedKeys.insert(row.ratingKey)
        }

        mutating func remove(_ row: OutboxRow) {
            rows.removeAll { $0.rowID == row.rowID }
            upserted.removeValue(forKey: row.rowID)
            deleted.insert(row.rowID)
            affectedKeys.insert(row.ratingKey)
        }

        @discardableResult
        mutating func appendCommand(_ command: SyncCommand, sessionID: UUID?, scope: SyncScope,
                                    policy: WatchPolicy, now: TimeInterval, offline: Bool,
                                    base: ServerWatchBase?) -> OutboxRow? {
            let mutation = OutboxCoalescer.enqueue(command: command, sessionID: sessionID,
                                                   scope: scope, policy: policy, existing: rows,
                                                   now: now, offline: offline, base: base)
            rows = mutation.rows
            for row in mutation.upserted {
                upserted[row.rowID] = row
                deleted.remove(row.rowID)
            }
            for id in mutation.deletedRowIDs {
                upserted.removeValue(forKey: id)
                deleted.insert(id)
            }
            affectedKeys.insert(command.ratingKey)
            return mutation.row
        }
    }

    // MARK: - Dependencies

    private let store: any SyncStore
    private let transportProvider: TransportProvider
    private let timing: SyncTiming
    private let retryPolicy: RetryPolicy
    private let random: @Sendable () -> Double

    // MARK: - Runtime state (persisted state lives in `store`)

    private var activeScope: SyncScope?
    /// Monotonic per-scope generation. Wipe/deactivate/activation advances it
    /// before the first suspension so late transport completions cannot commit
    /// rows, mirrors, sessions, or history into a wiped scope.
    private var scopeEpochs: [SyncScope: Int] = [:]
    /// Deactivation retains a narrowly scoped exception for its bounded flush.
    private var deactivatingScopes: Set<SyncScope> = []
    private var parkedScopes: Set<SyncScope> = []
    private var sleepingScopes: Set<SyncScope> = []
    private var connectivity: [SyncScope: SyncConnectivity] = [:]
    private var lastConfirmedAt: [SyncScope: Int] = [:]
    private var lastError: [SyncScope: String] = [:]
    private var lastRemoteCheckAt: [SyncScope: Int] = [:]
    private var remoteMode: [SyncScope: SyncRemoteMode] = [:]
    private var monitors: [SyncScope: RemoteMonitorState] = [:]
    private var lastObservedNow: [SyncScope: TimeInterval] = [:]

    private var sessions: [UUID: SessionRuntime] = [:]
    private var rowsNeedingReconcile: Set<String> = []
    private var orphanRowIDs: Set<String> = []
    private var lastHintAt: [SyncScope: [String: TimeInterval]] = [:]
    private var lastRemoteChangeAt: [WatchStateKey: TimeInterval] = [:]
    private var explicitSnapshots: [WatchStateKey: HistoryItemSnapshot] = [:]
    /// Time (whole seconds) of the most recent explicit "mark unwatched"
    /// intent per key. While set, completion-shaped reports whose event epoch
    /// is at/after the stamp are never sent (they would re-watch the item
    /// against the user's intent).
    ///
    /// Lifecycle (M-C — the stamp is NOT a permanent kill switch):
    /// - set when an explicit unwatch intent is enqueued, and refreshed when
    ///   the explicit unscrobble row is confirmed (settle or reconcile,
    ///   including after a restart);
    /// - cleared by a new playback session (`beginSession`) for the key — a
    ///   rewatch intent — and by a local explicit "mark watched" intent;
    /// - survives `endSession`/`deactivateScope`/recovery so it still guards
    ///   the intent-time session's racing window (including its ended
    ///   completion-shaped final report);
    /// - reconstructed at `recover` from the latest visible history intent.
    private var lastExplicitUnscrobbleAt: [WatchStateKey: TimeInterval] = [:]
    private var hubInvalidationKeys: Set<String> = []
    private var engineCommandID: Int = 1_000_000
    private var onInvalidate: (@Sendable ([String]) -> Void)?

    public init(store: any SyncStore,
                transportProvider: @escaping TransportProvider,
                timing: SyncTiming = .init(),
                random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                retryPolicy: RetryPolicy = .default) {
        self.store = store
        self.transportProvider = transportProvider
        self.timing = timing
        self.random = random
        self.retryPolicy = retryPolicy
    }

    /// Optional hub-invalidation observer (Wave B wires this to Home reload).
    public func setOnInvalidate(_ handler: (@Sendable ([String]) -> Void)?) {
        onInvalidate = handler
    }

    // MARK: - Small helpers

    private static func isLive(_ status: OutboxRow.Status) -> Bool {
        status == .pending || status == .sending || status == .sentUnconfirmed
    }

    private func scopeEpoch(_ scope: SyncScope) -> Int { scopeEpochs[scope] ?? 0 }

    private func advanceScopeEpoch(_ scope: SyncScope) {
        scopeEpochs[scope] = scopeEpoch(scope) + 1
    }

    /// True only while the captured generation still owns this scope. The
    /// deactivating exception is used solely by the bounded flush inside
    /// `deactivateScope`; ordinary step/send/reconcile work never uses it.
    private func isCurrent(_ scope: SyncScope, _ epoch: Int,
                           allowDeactivatingFlush: Bool = false) -> Bool {
        guard scopeEpoch(scope) == epoch else { return false }
        if activeScope == scope && !deactivatingScopes.contains(scope) { return true }
        return allowDeactivatingFlush
            && deactivatingScopes.contains(scope)
            && (activeScope == nil || activeScope == scope)
    }

    private static let infinityNow: TimeInterval = -1_000_000_000_000

    private func loadRows(scope: SyncScope) async -> [OutboxRow] {
        let rows = (try? await store.rows(scope: scope)) ?? []
        return rows.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.rowID < rhs.rowID
        }
    }

    private func loadMirrors(scope: SyncScope) async -> [String: WatchStateRow] {
        let rows = (try? await store.mirrorRows(scope: scope)) ?? []
        var result: [String: WatchStateRow] = [:]
        for row in rows { result[row.ratingKey] = row }
        return result
    }

    private func loadStoredSessions(scope: SyncScope) async -> [SyncSessionRecord] {
        (try? await store.loadSessions(scope: scope)) ?? []
    }

    private func failureText(_ error: Error) -> String {
        let raw: String
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            raw = description
        } else {
            raw = String(describing: error)
        }
        return PlexRedactor.redact(raw)
    }

    private func applyFailureSideEffects(_ failure: SyncFailure, scope: SyncScope, message: String) {
        lastError[scope] = PlexRedactor.redact(message)
        switch failure {
        case .transport:
            connectivity[scope] = .offline
        case .auth:
            parkedScopes.insert(scope)
            connectivity[scope] = .needsAuth
        case .rateLimited, .server, .decoding:
            if connectivity[scope] == nil { connectivity[scope] = .offline }
        case .client, .notFound:
            if !parkedScopes.contains(scope) { connectivity[scope] = .online }
        }
    }

    /// A write whose outcome is ambiguous (the request may have been applied
    /// server-side despite the error) must be reconciled before any resend.
    private func isAmbiguousWriteFailure(_ failure: SyncFailure) -> Bool {
        switch failure {
        case .transport, .rateLimited, .server, .decoding:
            return true
        case .auth, .notFound, .client:
            return false
        }
    }

    /// Transport/decode failures are ambiguous for every row; 5xx/429 are
    /// ambiguous for completion-affecting rows (explicit intents and
    /// `mayComplete` timelines); plain passive progress just backs off.
    private func needsReconcileBeforeRetry(row: OutboxRow, failure: SyncFailure) -> Bool {
        guard row.kind != .refetch else { return false }
        switch failure {
        case .transport, .decoding:
            return true
        case .server, .rateLimited:
            return row.explicit || row.mayComplete
        case .auth, .notFound, .client:
            return false
        }
    }

    /// Note on engine base snapshots (`ServerWatchBase` attached to rows
    /// enqueued by this engine): they constrain `viewCount` and `viewOffset`
    /// only and deliberately leave `lastViewedAt` nil (unconstrained). The
    /// server restamps `lastViewedAt` on every timeline report we send, while
    /// the mirror only learns it from metadata reads, so a captured
    /// `lastViewedAt` would go stale after our own write and make
    /// reconciliation flag our own rows as remotely changed (false conflict).
    /// `viewCount` and `viewOffset` remain the conflict signals.
    ///
    /// True when this timeline row is completion-shaped — either the row
    /// itself is flagged `mayComplete`, or the tracker's pending report for
    /// the same command was completion-shaped (the coalescer may have
    /// downgraded a queued row behind an unsettled `mayComplete` row, but the
    /// tracker still considers that report completion-shaped).
    private func isCompletionShaped(_ row: OutboxRow,
                                    trackerPending: [Int: PlaybackSyncTracker.PendingReport]) -> Bool {
        guard row.kind == .timeline else { return false }
        return row.mayComplete || (trackerPending[row.commandID]?.mayComplete ?? false)
    }

    /// M-C symmetry: confirming an explicit unscrobble (via settle or via
    /// reconcile-before-send, including after a restart where the intent was
    /// only pending) (re)stamps the automatic-completion suppression, so a
    /// pending-at-crash unwatch behaves exactly like a confirmed one until the
    /// next playback session (`beginSession`) or explicit mark-watched.
    ///
    /// The stamp is anchored at the intent's original enqueue time
    /// (`row.createdAt`) and never moved forward: completion-shaped rows
    /// emitted while the intent was still in flight (queued behind it and
    /// downgraded by the coalescer) carry epochs at/after the intent time and
    /// are therefore suppressed once the intent confirms. With no prior stamp
    /// (e.g. recovered after a crash with the intent pending) the same anchor
    /// is used, giving the pending-at-crash and confirmed-at-enqueue cases
    /// identical semantics.
    private func stampConfirmedExplicitUnscrobble(row: OutboxRow, scope: SyncScope,
                                                  now: TimeInterval) {
        guard row.explicit, row.kind == .unscrobble else { return }
        let key = WatchStateKey(scope: scope, ratingKey: row.ratingKey)
        let intentAt = TimeInterval(row.createdAt)
        let confirmedAt = TimeInterval(Int(now))
        if let existing = lastExplicitUnscrobbleAt[key] {
            lastExplicitUnscrobbleAt[key] = min(existing, intentAt, confirmedAt)
        } else {
            lastExplicitUnscrobbleAt[key] = min(intentAt, confirmedAt)
        }
    }

    private func persistedState(for rt: SessionRuntime, rows: [OutboxRow]) -> SyncSessionState {
        switch rt.state {
        case .frozen:
            return .frozen
        case .active:
            return .active
        case .ended:
            let live = rows.contains { $0.sessionID == rt.sessionID && Self.isLive($0.status) }
            return live ? .active : .ended
        }
    }

    private func sessionRecord(for rt: SessionRuntime, rows: [OutboxRow], now: TimeInterval,
                               state: SyncSessionState? = nil) -> SyncSessionRecord {
        SyncSessionRecord(sessionID: rt.sessionID, scope: rt.scope, ratingKey: rt.ratingKey,
                          state: state ?? persistedState(for: rt, rows: rows),
                          snapshot: rt.tracker.snapshot(), updatedAt: Int(now))
    }

    private func hasActiveSession(scope: SyncScope, ratingKey: String) -> Bool {
        sessions.values.contains { $0.scope == scope && $0.ratingKey == ratingKey && $0.state == .active }
    }

    private func snapshot(from mirror: WatchStateRow?) -> HistoryItemSnapshot? {
        guard let mirror else { return nil }
        return HistoryItemSnapshot(ratingKey: mirror.ratingKey, mediaType: mirror.mediaType,
                                   title: mirror.title, seriesTitle: mirror.seriesTitle,
                                   episodeCode: mirror.episodeCode, artworkKey: mirror.artworkKey,
                                   durationMs: mirror.durationMs)
    }

    private func makeHistoryEntry(event: HistoryEvent, sessionID: UUID?, item: HistoryItemSnapshot?,
                                  ratingKey: String, scope: SyncScope, positionMs: Int?,
                                  at now: TimeInterval) -> HistoryEntry {
        HistoryEntry(sessionID: sessionID, scope: scope,
                     item: item ?? HistoryItemSnapshot(ratingKey: ratingKey),
                     positionMs: positionMs, event: event, occurredAt: Int(now))
    }

    private func explicitHistoryEntry(for row: OutboxRow, scope: SyncScope, now: TimeInterval,
                                      mirror: WatchStateRow?) -> HistoryEntry {
        let event: HistoryEvent = row.kind == .scrobble ? .markedWatched : .markedUnwatched
        let key = WatchStateKey(scope: scope, ratingKey: row.ratingKey)
        let item = snapshot(from: mirror) ?? explicitSnapshots[key]
            ?? HistoryItemSnapshot(ratingKey: row.ratingKey)
        return HistoryEntry(sessionID: nil, scope: scope, item: item, positionMs: nil,
                            event: event, occurredAt: Int(now))
    }

    private func noteHubInvalidation(_ keys: [String]) {
        let unique = Set(keys.filter { !$0.isEmpty })
        guard !unique.isEmpty else { return }
        let fresh = unique.filter { !hubInvalidationKeys.contains($0) }.sorted()
        hubInvalidationKeys.formUnion(unique)
        if !fresh.isEmpty { onInvalidate?(fresh) }
    }

    /// Transactional commit: pending flags for affected mirror rows are
    /// recomputed from the batch, then rows/mirror/sessions/history land in
    /// one `SyncStore.commit`.
    private func commit(scope: SyncScope, batch: RowBatch, mirrors: inout [String: WatchStateRow],
                        now: TimeInterval, sessions records: [SyncSessionRecord] = [],
                        deleteSessions: [UUID] = [], history: [HistoryEntry] = [],
                        epoch: Int, allowDeactivatingFlush: Bool = false) async {
        // Every caller captures the operation's generation before its first
        // suspension. A missing/stale generation must never become a new
        // generation merely because the commit happens later.
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else {
            return
        }
        var mirrorUpserts: [WatchStateRow] = []
        for key in batch.affectedKeys.sorted() {
            guard var mirror = mirrors[key] else { continue }
            let live = batch.rows.contains { $0.ratingKey == key && Self.isLive($0.status) }
            if mirror.pending != live {
                mirror.pending = live
                mirrors[key] = mirror
            }
            mirrorUpserts.append(mirror)
        }
        let upsertedRows = batch.upserted.values.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.rowID < rhs.rowID
        }
        let commit = SyncCommit(upsertSessions: records,
                                deleteSessionIDs: deleteSessions,
                                upsertRows: upsertedRows,
                                deleteRowIDs: Array(batch.deleted),
                                upsertMirror: mirrorUpserts,
                                history: history,
                                clearMirrorPending: [])
        do {
            _ = try await store.commit(commit)
        } catch {
            let key = records.first?.scope ?? scope
            lastError[key] = PlexRedactor.redact(String(describing: error))
        }
    }

    private func persistRuntimeSession(_ sid: UUID, now: TimeInterval,
                                       epoch: Int? = nil,
                                       allowDeactivatingFlush: Bool = false) async {
        guard let rt = sessions[sid] else { return }
        let epoch = epoch ?? scopeEpoch(rt.scope)
        guard isCurrent(rt.scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        let rows = await loadRows(scope: rt.scope)
        guard isCurrent(rt.scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        let record = sessionRecord(for: rt, rows: rows, now: now)
        guard isCurrent(rt.scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        _ = try? await store.commit(SyncCommit(upsertSessions: [record]))
    }

    private func runWithTimeout<T: Sendable>(_ timeout: TimeInterval?,
                                             _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let timeout, timeout > 0 else { return try await operation() }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                let nanos = UInt64(max(0, timeout) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanos)
                throw SendTimeout()
            }
            guard let result = try await group.next() else { throw SendTimeout() }
            group.cancelAll()
            return result
        }
    }

    // MARK: - Session lifecycle

    public func beginSession(scope: SyncScope, sessionID: UUID, ratingKey: String,
                             durationMs: Int, startTimeMs: Int, viewCountAtStart: Int?,
                             policy: WatchPolicy, markers: [PlaybackMarker] = [],
                             historyItem: HistoryItemSnapshot? = nil,
                             now: TimeInterval) async {
        guard activeScope == scope else { return }
        let epoch = scopeEpoch(scope)
        // M-C: a NEW playback session for the key is a rewatch intent — it
        // lifts a *past* explicit-unwatch suppression (including a stamp
        // recovered from history or set by a confirmed unscrobble), so
        // automatic completion works again for this session. Exception: while
        // an explicit unscrobble is still live (pending/sending/sentUnconfirmed)
        // the user's latest intent is still "unwatched"; its stamp stays so the
        // rows coalesced behind it remain suppressed once it confirms. The
        // stamp is intentionally NOT cleared by endSession/recover/deactivation
        // so it protects the intent-time session's racing window up to here.
        //
        // m10 (bounded, documented): the lift is in-memory only — if the
        // process crashes after this lift, `recover` re-derives the stamp from
        // history until the next new playback session lifts it again. That is
        // acceptable for this phase (it only guards automatic completion around
        // an explicit intent; any new session is a rewatch intent and lifts it,
        // so it is never a permanent kill switch). Stronger persisted
        // reconstruction is deferred.
        let existingRows = await loadRows(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let hasLiveUnscrobbleIntent = existingRows.contains {
            $0.ratingKey == ratingKey && $0.kind == .unscrobble && $0.explicit
                && Self.isLive($0.status)
        }
        let hasLiveExplicitIntent = existingRows.contains {
            $0.ratingKey == ratingKey && $0.explicit
                && ($0.kind == .scrobble || $0.kind == .unscrobble)
                && Self.isLive($0.status)
        }
        if !hasLiveUnscrobbleIntent {
            lastExplicitUnscrobbleAt.removeValue(forKey: WatchStateKey(scope: scope, ratingKey: ratingKey))
        }
        var tracker = PlaybackSyncTracker(scope: scope, sessionID: sessionID, ratingKey: ratingKey,
                                          durationMs: durationMs, startTimeMs: startTimeMs,
                                          viewCountAtStart: viewCountAtStart, policy: policy,
                                          markers: markers, heartbeatInterval: timing.heartbeat,
                                          now: now)
        let commands = tracker.handle(.started, now: now)
        var batch = RowBatch(rows: existingRows)
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let offline = connectivity[scope] == .offline
        let base = ServerWatchBase(viewCount: tracker.baselineViewCount,
                                   viewOffsetMs: mirrors[ratingKey]?.serverViewOffsetMs,
                                   lastViewedAt: nil)
        for command in commands {
            let priorRows = batch.rows
            if let appended = batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                                   policy: Self.coalescePolicy, now: now,
                                                   offline: offline, base: base),
               let prior = priorRows.first(where: {
                   $0.rowID == appended.rowID && $0.commandID != appended.commandID
               }) {
                tracker.reconcilePendingCommand(from: prior.commandID, to: appended.commandID)
            }
        }

        var mirror = mirrors[ratingKey] ?? WatchStateRow(scope: scope, ratingKey: ratingKey)
        if let historyItem {
            mirror.mediaType = mirror.mediaType ?? historyItem.mediaType
            mirror.title = historyItem.title ?? mirror.title
            mirror.seriesTitle = historyItem.seriesTitle ?? mirror.seriesTitle
            mirror.episodeCode = historyItem.episodeCode ?? mirror.episodeCode
            mirror.artworkKey = historyItem.artworkKey ?? mirror.artworkKey
            mirror.durationMs = max(mirror.durationMs, historyItem.durationMs ?? 0)
        }
        mirror.durationMs = max(mirror.durationMs, durationMs)
        let playhead = tracker.playheadMs
        if let viewCountAtStart {
            mirror.serverPlayCount = viewCountAtStart
            mirror.serverWatched = viewCountAtStart > 0
        }
        if !hasLiveExplicitIntent {
            if playhead > 0 || mirror.positionMs == 0 { mirror.positionMs = playhead }
            if let viewCountAtStart {
                mirror.watched = viewCountAtStart > 0
                mirror.playCount = viewCountAtStart
            }
            mirror.localUpdatedAt = Int(now)
            mirror.source = .playback
        }
        mirrors[ratingKey] = mirror
        batch.affectedKeys.insert(ratingKey)

        let runtime = SessionRuntime(sessionID: sessionID, scope: scope, ratingKey: ratingKey,
                                     tracker: tracker, historyItem: historyItem, state: .active,
                                     lastMirrorWriteAt: now, completedRecorded: false)
        sessions[sessionID] = runtime
        var monitorsForScope = monitors[scope]
        monitorsForScope?.setActiveKey(ratingKey, active: true)
        if let monitorsForScope { monitors[scope] = monitorsForScope }

        let started = makeHistoryEntry(event: .started, sessionID: sessionID,
                                       item: historyItem, ratingKey: ratingKey, scope: scope,
                                       positionMs: playhead, at: now)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: [sessionRecord(for: runtime, rows: batch.rows, now: now, state: .active)],
                     history: [started], epoch: epoch)
    }

    public func handle(_ event: PlaybackSyncEvent, sessionID: UUID, now: TimeInterval) async {
        guard let runtime = sessions[sessionID], runtime.state == .active else { return }
        let epoch = scopeEpoch(runtime.scope)
        await applyEvent(event, sessionID: sessionID, now: now, epoch: epoch)
    }

    private func applyEvent(_ event: PlaybackSyncEvent, sessionID: UUID, now: TimeInterval,
                            epoch: Int? = nil) async {
        guard let runtime = sessions[sessionID], runtime.state == .active else { return }
        let scope = runtime.scope
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch) else { return }
        var rt = runtime
        var commands = rt.tracker.handle(event, now: now)
        // An explicit "mark unwatched" for the key suppresses automatic
        // completion: completion-shaped reports the tracker emits at/after
        // that intent are dismissed at birth (a no-op `.unknown` ack clears
        // the tracker's pending report) and never become outbox rows; plain
        // progress reports still flow. The suppression stands until a later
        // explicit mark-watched.
        let suppressionKey = WatchStateKey(scope: scope, ratingKey: rt.ratingKey)
        if let unscrobbleAt = lastExplicitUnscrobbleAt[suppressionKey],
           TimeInterval(Int(now)) >= unscrobbleAt, !commands.isEmpty {
            let pending = rt.tracker.snapshot().pending
            var kept: [SyncCommand] = []
            for command in commands {
                let shaped: Bool
                if case .timeline = command.kind {
                    shaped = pending[command.id]?.mayComplete ?? false
                } else {
                    shaped = false
                }
                if shaped {
                    _ = rt.tracker.acknowledge(commandID: command.id,
                                               ack: .unknown("suppressed-by-explicit-unscrobble"),
                                               now: now)
                } else {
                    kept.append(command)
                }
            }
            commands = kept
        }

        let mirrorNow: Bool
        switch event {
        case .started, .paused, .resumed, .seeked, .ended, .stopped:
            mirrorNow = true
        case .progress:
            let last = rt.lastMirrorWriteAt ?? Self.infinityNow
            mirrorNow = now - last >= timing.mirrorWriteInterval
        case .tick, .buffering:
            mirrorNow = false
        }

        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let offline = connectivity[scope] == .offline
        if !commands.isEmpty {
            let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in commands {
                let priorRows = batch.rows
                if let appended = batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                                       policy: Self.coalescePolicy, now: now,
                                                       offline: offline, base: base),
                   let prior = priorRows.first(where: {
                       $0.rowID == appended.rowID && $0.commandID != appended.commandID
                   }) {
                    rt.tracker.reconcilePendingCommand(from: prior.commandID,
                                                       to: appended.commandID)
                }
            }
        }
        let hasPendingExplicit = batch.rows.contains {
            $0.ratingKey == rt.ratingKey && $0.explicit
                && ($0.kind == .scrobble || $0.kind == .unscrobble)
                && Self.isLive($0.status)
        }
        if mirrorNow && !hasPendingExplicit {
            var mirror = mirrors[rt.ratingKey] ?? WatchStateRow(scope: scope, ratingKey: rt.ratingKey)
            let playhead = rt.tracker.playheadMs
            // Never persist a zero position over a known one.
            if playhead > 0 || mirror.positionMs == 0 { mirror.positionMs = playhead }
            mirror.durationMs = max(mirror.durationMs, rt.tracker.durationMs)
            mirror.localUpdatedAt = Int(now)
            mirror.source = .playback
            mirrors[rt.ratingKey] = mirror
            batch.affectedKeys.insert(rt.ratingKey)
            rt.lastMirrorWriteAt = now
        }
        sessions[sessionID] = rt
        let record = sessionRecord(for: rt, rows: batch.rows, now: now, state: .active)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, sessions: [record],
                     epoch: epoch)
    }

    public func endSession(sessionID: UUID, timeMs: Int, now: TimeInterval) async {
        guard let runtime = sessions[sessionID], runtime.state == .active else { return }
        let scope = runtime.scope
        let epoch = scopeEpoch(scope)
        guard isCurrent(scope, epoch) else { return }
        var rt = runtime
        let commands = rt.tracker.handle(.stopped(timeMs: timeMs), now: now)
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let offline = connectivity[scope] == .offline
        let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                   viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                   lastViewedAt: nil)
        for command in commands {
            batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                policy: Self.coalescePolicy, now: now, offline: offline, base: base)
        }
        rt.state = .ended
        var monitor = monitors[scope]
        monitor?.setActiveKey(rt.ratingKey, active: false)
        if let monitor { monitors[scope] = monitor }

        var mirror = mirrors[rt.ratingKey] ?? WatchStateRow(scope: scope, ratingKey: rt.ratingKey)
        let playhead = rt.tracker.playheadMs
        let hasPendingExplicit = batch.rows.contains {
            $0.ratingKey == rt.ratingKey && $0.explicit
                && ($0.kind == .scrobble || $0.kind == .unscrobble)
                && Self.isLive($0.status)
        }
        if !hasPendingExplicit {
            if playhead > 0 || mirror.positionMs == 0 { mirror.positionMs = playhead }
            mirror.localUpdatedAt = Int(now)
        }
        mirror.durationMs = max(mirror.durationMs, rt.tracker.durationMs)
        mirrors[rt.ratingKey] = mirror
        batch.affectedKeys.insert(rt.ratingKey)

        let live = batch.rows.contains { $0.sessionID == sessionID && Self.isLive($0.status) }
        if live {
            sessions[sessionID] = rt
        } else {
            sessions.removeValue(forKey: sessionID)
        }
        let stopped = makeHistoryEntry(event: .stopped, sessionID: sessionID, item: rt.historyItem,
                                       ratingKey: rt.ratingKey, scope: scope,
                                       positionMs: playhead > 0 ? playhead : nil, at: now)
        let recordState: SyncSessionState = live ? .active : .ended
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: [sessionRecord(for: rt, rows: batch.rows, now: now, state: recordState)],
                     history: [stopped], epoch: epoch)
    }

    /// Legacy engine-level progress mirror write (throttled ~5 s). The tracker
    /// still receives position updates through `handle(_:sessionID:now:)`.
    public func recordProgress(scope: SyncScope, ratingKey: String, positionMs: Int,
                               durationMs: Int, now: TimeInterval) async {
        guard activeScope == scope else { return }
        let epoch = scopeEpoch(scope)
        let key = WatchStateKey(scope: scope, ratingKey: ratingKey)
        if let rt = sessions.values.first(where: { $0.scope == scope && $0.ratingKey == ratingKey && $0.state == .active }),
           let last = rt.lastMirrorWriteAt, now - last < timing.mirrorWriteInterval {
            return
        }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        guard isCurrent(scope, epoch) else { return }
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        var mirror = mirrors[ratingKey] ?? WatchStateRow(scope: scope, ratingKey: ratingKey)
        if positionMs > 0 || mirror.positionMs == 0 {
            mirror.positionMs = max(0, positionMs)
        }
        mirror.durationMs = max(mirror.durationMs, durationMs)
        mirror.localUpdatedAt = Int(now)
        mirror.source = .playback
        mirrors[ratingKey] = mirror
        batch.affectedKeys.insert(ratingKey)
        if let sid = sessions.values.first(where: { $0.scope == scope && $0.ratingKey == ratingKey && $0.state == .active })?.sessionID,
           var rt = sessions[sid] {
            rt.lastMirrorWriteAt = now
            sessions[sid] = rt
        }
        _ = key
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, epoch: epoch)
    }

    // MARK: - Explicit intents

    public func enqueueExplicit(_ intents: [WatchIntent], scope: SyncScope, now: TimeInterval) async {
        guard activeScope == scope else { return }
        let epoch = scopeEpoch(scope)
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let offline = connectivity[scope] == .offline
        for intent in intents {
            let key = intent.ratingKey
            let mirror = mirrors[key]
            let liveExplicit = batch.rows.first {
                $0.ratingKey == key && ($0.kind == .scrobble || $0.kind == .unscrobble)
                    && Self.isLive($0.status)
            }
            let context = ExplicitIntentContext(serverViewCount: mirror?.serverPlayCount ?? mirror?.playCount,
                                                pendingKind: liveExplicit?.kind,
                                                pendingBaseViewCount: liveExplicit?.base?.viewCount)
            guard ExplicitIntentRules.decide(watched: intent.watched, context: context) == .enqueue else {
                continue
            }
            // An explicit intent cancels any unsent automatic completion for the key.
            for row in batch.rows where row.ratingKey == key && row.kind == .timeline
                && row.mayComplete && row.status == .pending {
                batch.remove(row)
            }
            var base = ExplicitIntentRules.captureBase(from: mirror)
            // Engine base snapshots leave lastViewedAt unconstrained (see the
            // note above `isCompletionShaped`): our own timeline writes restamp
            // it server-side while the mirror only learns it from metadata reads.
            base.lastViewedAt = nil
            let command = SyncCommand(id: engineCommandID, ratingKey: key, scope: scope,
                                      kind: intent.watched ? .scrobble : .unscrobble,
                                      sessionID: UUID(), explicit: true)
            engineCommandID += 1
            batch.appendCommand(command, sessionID: nil, scope: scope, policy: Self.coalescePolicy,
                                now: now, offline: offline, base: base)
            mirrors[key] = ExplicitIntentRules.optimisticMirror(watched: intent.watched, base: base,
                                                                now: Int(now), existing: mirror,
                                                                snapshot: intent.snapshot, scope: scope,
                                                                ratingKey: key)
            batch.affectedKeys.insert(key)
            if let snapshot = intent.snapshot {
                explicitSnapshots[WatchStateKey(scope: scope, ratingKey: key)] = snapshot
            }
            // An explicit unwatch suppresses automatic completion for this key
            // until a later explicit watch intent; an explicit watch clears it.
            let intentKey = WatchStateKey(scope: scope, ratingKey: key)
            if intent.watched {
                lastExplicitUnscrobbleAt.removeValue(forKey: intentKey)
            } else {
                // Whole seconds, matching the persisted event epoch (`updated`)
                // carried by each report.
                lastExplicitUnscrobbleAt[intentKey] = TimeInterval(Int(now))
            }
        }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, epoch: epoch)
    }

    public func retry(rowID: String, now: TimeInterval) async {
        guard let scope = activeScope else { return }
        let epoch = scopeEpoch(scope)
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        guard let row = batch.rows.first(where: { $0.rowID == rowID }),
              row.status == .failed || row.status == .conflict else { return }
        var updated = row
        updated.status = .pending
        updated.attempts = 0
        updated.nextAttemptAt = nil
        updated.settleAfter = nil
        updated.lastError = nil
        updated.updatedAt = Int(now)
        if row.kind != .refetch { rowsNeedingReconcile.insert(rowID) }
        // A user Retry re-admits a row that recovery had parked as an orphan
        // (reconcile-only): it reconciles first, then may be sent.
        orphanRowIDs.remove(rowID)
        batch.put(updated)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, epoch: epoch)
    }

    public func discard(rowID: String, now: TimeInterval) async {
        guard let scope = activeScope else { return }
        let epoch = scopeEpoch(scope)
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        guard let row = batch.rows.first(where: { $0.rowID == rowID }),
              row.status == .failed || row.status == .conflict else { return }
        batch.remove(row)
        rowsNeedingReconcile.remove(rowID)
        orphanRowIDs.remove(rowID)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, epoch: epoch)
    }

    // MARK: - Scope lifecycle

    public func activateScope(_ scope: SyncScope, now: TimeInterval) async {
        // Activation starts a new generation, invalidating any old-scope work
        // still suspended in a transport when switching back.
        advanceScopeEpoch(scope)
        let epoch = scopeEpoch(scope)
        deactivatingScopes.remove(scope)
        activeScope = scope
        parkedScopes.remove(scope)
        if connectivity[scope] == nil || connectivity[scope] == .needsAuth {
            connectivity[scope] = .unknown
        }
        // A freshly activated scope always starts in polling mode; `.push`
        // is set only while a push hint stream is connected (Step 14).
        remoteMode[scope] = .polling
        sleepingScopes.remove(scope)
        lastObservedNow[scope] = now

        var monitor = monitors[scope] ?? RemoteMonitorState(pollInterval: timing.pollInterval,
                                                             debounceInterval: timing.remoteDebounce)
        monitor.setActive(true, now: now)
        // The first periodic poll is one interval after activation; explicit
        // triggers (reconcile(.activation/.reconnect/...)) poll immediately.
        monitor.notePoll(now: now)
        monitor.activeRatingKeys = Set(sessions.values.filter { $0.scope == scope && $0.state == .active }
            .map(\.ratingKey))
        monitors[scope] = monitor

        // Sessions frozen by an earlier deactivation become flushable again.
        let frozen = await loadStoredSessions(scope: scope).filter { $0.state == .frozen }
        guard isCurrent(scope, epoch) else { return }
        if !frozen.isEmpty {
            let updated = frozen.map { record -> SyncSessionRecord in
                var copy = record
                copy.state = .ended
                copy.updatedAt = Int(now)
                return copy
            }
            _ = try? await store.commit(SyncCommit(upsertSessions: updated))
        }
    }

    /// Deactivates the active scope: freezes its sessions (final `stopped`
    /// report persisted), performs a bounded flush with the old transport,
    /// then blocks the scope so no old-scope row is ever sent from `step`.
    public func deactivateScope(flushTimeout: TimeInterval, now: TimeInterval) async -> FlushOutcome {
        guard let scope = activeScope else { return .idle }
        advanceScopeEpoch(scope)
        deactivatingScopes.insert(scope)
        let epoch = scopeEpoch(scope)
        defer { deactivatingScopes.remove(scope) }
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch,
                                 allowDeactivatingFlush: true)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: true) else { return .idle }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: true) else { return .idle }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        let offline = connectivity[scope] == .offline
        let scopeSessions = sessions.values.filter { $0.scope == scope }
            .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        for var rt in scopeSessions {
            if rt.state == .active {
                let commands = rt.tracker.handle(.stopped(timeMs: rt.tracker.playheadMs), now: now)
                let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                           viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                           lastViewedAt: nil)
                for command in commands {
                    batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                        policy: Self.coalescePolicy, now: now, offline: offline, base: base)
                }
                history.append(makeHistoryEntry(event: .stopped, sessionID: rt.sessionID,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope,
                                                positionMs: rt.tracker.playheadMs > 0 ? rt.tracker.playheadMs : nil,
                                                at: now))
            }
            rt.tracker.scopeChanged()
            rt.state = .frozen
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now, state: .frozen))
            sessions.removeValue(forKey: rt.sessionID)
        }
        let hadLiveWork = batch.rows.contains { Self.isLive($0.status) }
        if !records.isEmpty || !batch.upserted.isEmpty || !batch.deleted.isEmpty {
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         sessions: records, history: history,
                         epoch: epoch, allowDeactivatingFlush: true)
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: true) else { return .idle }
        // Block the old scope before/after the bounded flush attempt.
        activeScope = nil
        remoteMode[scope] = .polling
        sleepingScopes.remove(scope)
        if var monitor = monitors[scope] {
            monitor.setActive(false, now: now)
            monitor.activeRatingKeys.removeAll()
            monitors[scope] = monitor
        }
        let rowsAfterFreeze = await loadRows(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: true) else { return .idle }
        let liveAfterFreeze = rowsAfterFreeze.filter { Self.isLive($0.status) }
        guard !liveAfterFreeze.isEmpty else { return hadLiveWork ? .flushed : .idle }
        if let transport = transportProvider(scope), !parkedScopes.contains(scope) {
            await executeDueWork(scope: scope, now: now, transport: transport,
                                 maxIterations: 32, callTimeout: flushTimeout,
                                 epoch: epoch, allowDeactivatingFlush: true)
        }
        let remaining = (await loadRows(scope: scope)).filter { Self.isLive($0.status) }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: true) else { return .idle }
        if remaining.isEmpty { return .flushed }
        return .timedOut(remaining: remaining.count)
    }

    /// Clears the parked (needs-auth) state after the app re-authenticated;
    /// the existing pending rows flush on the next pump.
    public func markReauthenticated(_ scope: SyncScope, now: TimeInterval) async {
        parkedScopes.remove(scope)
        if connectivity[scope] == .needsAuth { connectivity[scope] = .unknown }
        _ = now
    }

    // MARK: - Recovery

    /// Restores the scope's persisted sessions/trackers and maps persisted row
    /// statuses onto existing tracker entry points (`RecoveryPlan`). Never
    /// reimplements completion: an ambiguous scrobble goes through
    /// `scrobbleDeliveryFailed`, an ambiguous `mayComplete` through the
    /// refetch-only ack path, passive rows through reconcile-before-resend.
    public func recover(scope: SyncScope, now: TimeInterval) async {
        guard activeScope == scope else { return }
        let epoch = scopeEpoch(scope)
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        let storedSessions = await loadStoredSessions(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        let storedRows = await loadRows(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        var batch = RowBatch(rows: storedRows)
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        var records: [SyncSessionRecord] = []
        let history: [HistoryEntry] = []

        var completedHistorySessions: Set<UUID> = []
        let historyEntries = try? await store.history(scope: scope, includeDeleted: true, limit: nil)
        guard isCurrent(scope, epoch) else { return }
        if let entries = historyEntries {
            completedHistorySessions = Set(entries.filter { $0.event == .completed }
                .compactMap(\.sessionID))
            // Reconstruct "the latest explicit intent was mark-unwatched" so the
            // automatic-completion suppression survives a restart (it only has
            // to cover the racing window of the intent-time session; any new
            // playback session lifts it in `beginSession`).
            // m5 note: "Clear local history" writes tombstones, so cleared
            // entries are ignored here — after Clear local history + restart
            // the stamp is not reconstructed. That is acceptable: the stamp
            // only guards automatic completion around an explicit intent, a
            // new session lifts it anyway, and clearing local history never
            // touches Plex watch state.
            // m10 note: reconstruction runs on every `recover`; the rewatch
            // lift in `beginSession` is in-memory, so a crash after that lift
            // re-derives the stamp here from history until the next new
            // session lifts it (bounded, not a kill switch; stronger
            // persisted reconstruction deferred).
            var lastUnwatched: [String: Int] = [:]
            var lastWatchedOrCompleted: [String: Int] = [:]
            for entry in entries {
                guard entry.deletedAt == nil else { continue }
                switch entry.event {
                case .markedUnwatched:
                    lastUnwatched[entry.ratingKey] = max(lastUnwatched[entry.ratingKey] ?? Int.min,
                                                         entry.occurredAt)
                case .markedWatched, .completed:
                    lastWatchedOrCompleted[entry.ratingKey] = max(
                        lastWatchedOrCompleted[entry.ratingKey] ?? Int.min, entry.occurredAt)
                case .started, .stopped:
                    break
                }
            }
            for (ratingKey, at) in lastUnwatched where at >= (lastWatchedOrCompleted[ratingKey] ?? Int.min) {
                let key = WatchStateKey(scope: scope, ratingKey: ratingKey)
                lastExplicitUnscrobbleAt[key] = max(lastExplicitUnscrobbleAt[key] ?? -Double.infinity,
                                                    TimeInterval(at))
            }
        }

        let knownSessionIDs = Set(storedSessions.map(\.sessionID))
        // Orphans are ONLY rows tagged with a playback session whose session
        // record is missing: reconcile-only, never sent. Explicit intents are
        // designed with `sessionID == nil` and are NOT orphans.
        for row in storedRows where row.sessionID != nil && !knownSessionIDs.contains(row.sessionID!) {
            orphanRowIDs.insert(row.rowID)
        }
        // Explicit-intent rows (sessionID == nil) enter the reconcile-before-send
        // pipeline across restarts: pending rows reconcile first; an interrupted
        // `sending` write is ambiguous, so it returns to pending and reconciles
        // first; `sentUnconfirmed` rows await their settle refetch; failed and
        // conflict rows stay visible for Retry/Discard.
        for var row in storedRows where row.sessionID == nil {
            switch row.status {
            case .pending:
                rowsNeedingReconcile.insert(row.rowID)
            case .sending:
                row.status = .pending
                row.nextAttemptAt = nil
                row.settleAfter = nil
                row.updatedAt = Int(now)
                batch.put(row)
                rowsNeedingReconcile.insert(row.rowID)
            case .sentUnconfirmed, .failed, .conflict:
                break
            }
        }

        // Rebuild session runtimes for sessions already in memory (e.g. a
        // repeat recover call in the same process) before applying actions.
        for record in storedSessions {
            let sessionRows = storedRows.filter { $0.sessionID == record.sessionID }
            let actions = RecoveryPlan.for(session: record, rows: sessionRows)
            if record.state == .frozen {
                sessions.removeValue(forKey: record.sessionID)
                continue
            }
            let restoredRuntime: SessionRuntime
            if let existing = sessions[record.sessionID] {
                restoredRuntime = existing
            } else {
                guard let tracker = PlaybackSyncTracker(restoring: record.snapshot) else {
                    lastError[scope] = "Unsupported session snapshot version \(record.snapshot.version)"
                    continue
                }
                let mode = record.snapshot.mode
                let runtimeState: SyncSessionState = (mode == .stopped || mode == .ended) ? .ended : .active
                restoredRuntime = SessionRuntime(sessionID: record.sessionID, scope: record.scope,
                                                 ratingKey: record.ratingKey, tracker: tracker,
                                                 historyItem: nil, state: runtimeState,
                                                 lastMirrorWriteAt: nil,
                                                 completedRecorded: completedHistorySessions.contains(record.sessionID))
                sessions[record.sessionID] = restoredRuntime
            }
            var rt = restoredRuntime

            for action in actions {
                switch action {
                case .confirmScrobbleFirst(let rowID, _):
                    // M4: route through the existing confirm-first entry point.
                    let commands = rt.tracker.scrobbleDeliveryFailed(now: now)
                    let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                               viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                               lastViewedAt: nil)
                    for command in commands {
                        batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                            policy: Self.coalescePolicy, now: now,
                                            offline: connectivity[scope] == .offline, base: base)
                    }
                    // The ambiguous scrobble row is superseded: the confirmation
                    // refetch (and the tracker's follow-up) decides the outcome.
                    if let row = batch.rows.first(where: { $0.rowID == rowID }) {
                        batch.remove(row)
                    }
                    for row in batch.rows where row.sessionID == record.sessionID && row.kind == .scrobble
                        && (row.status == .sending || row.status == .sentUnconfirmed) {
                        batch.remove(row)
                    }
                    rt.state = .active
                    sessions[record.sessionID] = rt
                case .refetchForMayComplete(let rowID, let commandID):
                    // Route through the tracker's ack → refetch-only path.
                    var commands = rt.tracker.acknowledge(commandID: commandID,
                                                          ack: .progress(viewCount: nil, viewOffset: nil),
                                                          now: now)
                    if commands.isEmpty, rt.tracker.awaitingRefetchReason != nil {
                        // The ack had already been persisted before the crash:
                        // re-issue the read-only refetch command.
                        let refetch = SyncCommand(id: engineCommandID, ratingKey: record.ratingKey,
                                                  scope: scope, kind: .refetch,
                                                  sessionID: record.sessionID)
                        engineCommandID += 1
                        commands = [refetch]
                    }
                    let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                               viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                               lastViewedAt: nil)
                    for command in commands {
                        batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                            policy: Self.coalescePolicy, now: now,
                                            offline: connectivity[scope] == .offline, base: base)
                    }
                    if let row = batch.rows.first(where: { $0.rowID == rowID }) {
                        batch.remove(row)
                    }
                    rt.state = .active
                    sessions[record.sessionID] = rt
                case .reconcile(let rowID):
                    guard let row = batch.rows.first(where: { $0.rowID == rowID }) else { break }
                    if row.status == .sending || row.status == .sentUnconfirmed {
                        var pendingRow = row
                        pendingRow.status = .pending
                        pendingRow.nextAttemptAt = nil
                        pendingRow.settleAfter = nil
                        pendingRow.updatedAt = Int(now)
                        batch.put(pendingRow)
                        if row.kind != .refetch { rowsNeedingReconcile.insert(row.rowID) }
                        if rt.state != .ended { rt.state = .active }
                        sessions[record.sessionID] = rt
                    } else if row.status == .pending {
                        rowsNeedingReconcile.insert(row.rowID)
                        if rt.state != .ended { rt.state = .active }
                        sessions[record.sessionID] = rt
                    }
                case .reconcileOrphan(let rowID):
                    orphanRowIDs.insert(rowID)
                case .finalizeSession(let ratingKey, let playheadMs):
                    let commands = rt.tracker.handle(.stopped(timeMs: playheadMs), now: now)
                    let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                               viewOffsetMs: mirrors[ratingKey]?.serverViewOffsetMs,
                                               lastViewedAt: nil)
                    for command in commands {
                        batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                            policy: Self.coalescePolicy, now: now,
                                            offline: connectivity[scope] == .offline, base: base)
                    }
                    rt.state = .ended
                    // Keep the runtime until the final row drains so the stopped
                    // tracker snapshot is persisted and acks can still route.
                    sessions[record.sessionID] = rt
                }
            }

            // Decide whether the restored session needs an in-memory runtime.
            let liveForSession = batch.rows.contains { $0.sessionID == record.sessionID && Self.isLive($0.status) }
            if liveForSession, let runtime = sessions[record.sessionID] {
                sessions[record.sessionID] = runtime
                records.append(sessionRecord(for: runtime, rows: batch.rows, now: now, state: .active))
            } else {
                let runtime = sessions.removeValue(forKey: record.sessionID)
                let snapshot = runtime?.tracker.snapshot() ?? record.snapshot
                let state: SyncSessionState = liveForSession ? .active : .ended
                records.append(SyncSessionRecord(sessionID: record.sessionID, scope: record.scope,
                                                 ratingKey: record.ratingKey, state: state,
                                                 snapshot: snapshot, updatedAt: Int(now)))
            }
        }

        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch)
    }

    // MARK: - Termination / sleep / wake

    /// Synchronously records the latest playhead and enqueues the final
    /// `stopped` report for every active session. Returns true when there is
    /// durable work to flush before quitting.
    public func prepareForTermination(now: TimeInterval) async -> Bool {
        guard let scope = activeScope else { return false }
        let epoch = scopeEpoch(scope)
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return false }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        guard isCurrent(scope, epoch) else { return false }
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return false }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        let offline = connectivity[scope] == .offline
        for var rt in sessions.values.filter({ $0.scope == scope && $0.state == .active }) {
            let commands = rt.tracker.handle(.stopped(timeMs: rt.tracker.playheadMs), now: now)
            let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in commands {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now, offline: offline, base: base)
            }
            rt.state = .ended
            if var mirror = mirrors[rt.ratingKey] {
                if rt.tracker.playheadMs > 0 { mirror.positionMs = rt.tracker.playheadMs }
                mirror.localUpdatedAt = Int(now)
                mirrors[rt.ratingKey] = mirror
                batch.affectedKeys.insert(rt.ratingKey)
            }
            sessions[rt.sessionID] = rt
            history.append(makeHistoryEntry(event: .stopped, sessionID: rt.sessionID,
                                            item: rt.historyItem, ratingKey: rt.ratingKey,
                                            scope: scope,
                                            positionMs: rt.tracker.playheadMs > 0 ? rt.tracker.playheadMs : nil,
                                            at: now))
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now,
                                         state: batch.rows.contains { $0.sessionID == rt.sessionID && Self.isLive($0.status) } ? .active : .ended))
        }
        if !records.isEmpty || !batch.upserted.isEmpty || !batch.deleted.isEmpty {
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         sessions: records, history: history, epoch: epoch)
        }
        guard isCurrent(scope, epoch) else { return false }
        let live = batch.rows.filter { Self.isLive($0.status) }
        return !live.isEmpty
    }

    /// Bounded flush before quitting. Returns true when everything was flushed.
    public func flushForTermination(timeout: TimeInterval, now: TimeInterval) async -> Bool {
        guard let scope = activeScope else { return true }
        let epoch = scopeEpoch(scope)
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return false }
        let liveBefore = (await loadRows(scope: scope)).filter { Self.isLive($0.status) }
        guard isCurrent(scope, epoch) else { return false }
        guard !liveBefore.isEmpty else { return true }
        if let transport = transportProvider(scope), !parkedScopes.contains(scope) {
            await executeDueWork(scope: scope, now: now, transport: transport,
                                 maxIterations: 32, callTimeout: timeout, epoch: epoch)
        }
        guard isCurrent(scope, epoch) else { return false }
        let remaining = (await loadRows(scope: scope)).filter { Self.isLive($0.status) }
        guard isCurrent(scope, epoch) else { return false }
        return remaining.isEmpty
    }

    /// Persists the paused playhead for every active session and stops all
    /// ticking (no phantom progress while asleep). No network is attempted.
    public func sleep(now: TimeInterval) async {
        guard let scope = activeScope else { return }
        let epoch = scopeEpoch(scope)
        sleepingScopes.insert(scope)
        var batch = RowBatch(rows: await loadRows(scope: scope))
        guard isCurrent(scope, epoch) else { return }
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch) else { return }
        var records: [SyncSessionRecord] = []
        let offline = connectivity[scope] == .offline
        for var rt in sessions.values.filter({ $0.scope == scope && $0.state == .active }) {
            let commands = rt.tracker.handle(.paused(timeMs: rt.tracker.playheadMs), now: now)
            let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[rt.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in commands {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now, offline: offline, base: base)
            }
            if var mirror = mirrors[rt.ratingKey] {
                if rt.tracker.playheadMs > 0 { mirror.positionMs = rt.tracker.playheadMs }
                mirror.localUpdatedAt = Int(now)
                mirrors[rt.ratingKey] = mirror
                batch.affectedKeys.insert(rt.ratingKey)
            }
            sessions[rt.sessionID] = rt
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now, state: .active))
        }
        if !records.isEmpty || !batch.upserted.isEmpty || !batch.deleted.isEmpty {
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         sessions: records, epoch: epoch)
        }
    }

    public func wake(now: TimeInterval) async {
        guard let scope = activeScope else { return }
        sleepingScopes.remove(scope)
        monitors[scope]?.requestImmediatePoll()
        _ = now
    }

    // MARK: - Reconciliation / remote hints

    public func reconcile(reason: ReconcileReason, now: TimeInterval) async {
        guard let scope = activeScope, let transport = transportProvider(scope),
              !parkedScopes.contains(scope) else { return }
        let epoch = scopeEpoch(scope)
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        switch reason {
        case .launch, .wake, .activation, .reconnect, .manualRefresh:
            monitors[scope]?.requestImmediatePoll()
        case .timer, .afterAmbiguousSend:
            break
        }
        if reason == .timer {
            guard monitors[scope]?.pollDue(now: now) ?? false else { return }
        }
        await reconcileScope(scope: scope, keys: nil, transport: transport, now: now,
                             epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        monitors[scope]?.notePoll(now: now)
    }

    /// Updates the active scope's remote-change detection mode (Step 14 push
    /// hint stream lifecycle): `.push` only while the hint stream is
    /// connected; any failure/teardown returns it to `.polling`. Polling is
    /// the mandatory backstop and is never paused by this call.
    public func setRemoteMode(_ mode: SyncRemoteMode) async {
        guard let scope = activeScope else { return }
        remoteMode[scope] = mode
    }

    public func handleRemoteHint(_ hint: RemoteHint, now: TimeInterval) async {
        guard let scope = activeScope else { return }
        var monitor = monitors[scope] ?? RemoteMonitorState(pollInterval: timing.pollInterval,
                                                             debounceInterval: timing.remoteDebounce)
        monitor.noteHint(hint, now: now)
        monitors[scope] = monitor
        var hints = lastHintAt[scope] ?? [:]
        for key in hint.ratingKeys where !key.isEmpty {
            hints[key] = now
        }
        lastHintAt[scope] = hints
    }

    /// Keys for which the hub list should be reloaded since the last call.
    public func consumeHubInvalidation() -> [String] {
        let keys = hubInvalidationKeys.sorted()
        hubInvalidationKeys.removeAll()
        return keys
    }

    private func processDueHints(scope: SyncScope, now: TimeInterval, epoch: Int? = nil) async {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch), var monitor = monitors[scope],
              let keys = monitor.dueHintKeys(now: now), !keys.isEmpty else { return }
        _ = monitor.consumeHintKeys()
        monitors[scope] = monitor
        guard let transport = transportProvider(scope), !parkedScopes.contains(scope) else { return }
        await reconcileScope(scope: scope, keys: keys, transport: transport, now: now,
                             epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        noteHubInvalidation(keys)
    }

    private func reconcileScope(scope: SyncScope, keys: [String]?, transport: any SyncTransport,
                                now: TimeInterval, callTimeout: TimeInterval? = nil,
                                epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        var keysToCheck: [String]
        if let keys {
            keysToCheck = keys
        } else {
            var set = Set<String>()
            for rt in sessions.values where rt.scope == scope && rt.state == .active {
                set.insert(rt.ratingKey)
            }
            for row in batch.rows where Self.isLive(row.status) { set.insert(row.ratingKey) }
            for mirror in mirrors.values where mirror.pending { set.insert(mirror.ratingKey) }
            keysToCheck = set.sorted()
        }
        var invalidated: [String] = []
        var checked = 0
        for key in keysToCheck.prefix(128) {
            let state: PlexWatchState
            do {
                state = try await runWithTimeout(callTimeout) { [transport] in
                    try await transport.fetchWatchState(ratingKey: key)
                }
            } catch {
                guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
                let failure = SyncFailureClassifier.classify(error)
                applyFailureSideEffects(failure, scope: scope, message: failureText(error))
                if failure == .auth { break }
                continue
            }
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
            checked += 1
            applyServerState(state, ratingKey: key, scope: scope, mirrors: &mirrors,
                             rows: batch.rows, now: now)
            batch.affectedKeys.insert(key)
            var changed = false

            // Feed live session trackers for this key.
            let matching = sessions.values.filter { $0.scope == scope && $0.ratingKey == key }
                .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
            for var rt in matching {
                var tracker = rt.tracker
                let wasHandled = tracker.isCompletionHandled
                if let count = state.viewCount, count > tracker.baselineViewCount {
                    _ = tracker.noteExternalViewCount(count)
                }
                var followUps: [SyncCommand] = []
                if tracker.awaitingRefetchReason != nil {
                    followUps = tracker.refetchResult(viewCount: state.viewCount)
                }
                rt.tracker = tracker
                if !wasHandled && tracker.isCompletionHandled && !rt.completedRecorded {
                    rt.completedRecorded = true
                    history.append(makeHistoryEntry(event: .completed, sessionID: rt.sessionID,
                                                    item: rt.historyItem, ratingKey: rt.ratingKey,
                                                    scope: scope, positionMs: tracker.playheadMs, at: now))
                    changed = true
                }
                sessions[rt.sessionID] = rt
                let base = ServerWatchBase(viewCount: tracker.baselineViewCount,
                                           viewOffsetMs: mirrors[key]?.serverViewOffsetMs,
                                           lastViewedAt: nil)
                for command in followUps {
                    batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                        policy: Self.coalescePolicy, now: now,
                                        offline: connectivity[scope] == .offline, base: base)
                    changed = true
                }
                if tracker.isCompletionHandled {
                    let pending = tracker.snapshot().pending
                    for row in batch.rows where row.sessionID == rt.sessionID
                        && isCompletionShaped(row, trackerPending: pending)
                        && (row.status == .sentUnconfirmed || row.status == .pending) {
                        batch.remove(row)
                        changed = true
                    }
                }
                records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
            }

            let rowChanged = reconcileRowsForKey(key, server: state, scope: scope, now: now,
                                                 batch: &batch, mirrors: &mirrors, history: &history)
            reconcileMirrorLocal(server: state, key: key, mirrors: &mirrors, rows: batch.rows, now: now)
            if rowChanged || changed { invalidated.append(key) }
        }
        if checked > 0 { lastRemoteCheckAt[scope] = Int(now) }
        if !parkedScopes.contains(scope) { connectivity[scope] = .online }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch,
                     allowDeactivatingFlush: allowDeactivatingFlush)
        await closeEndedSessionsIfDrained(scope: scope, now: now, epoch: epoch,
                                          allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        if !invalidated.isEmpty { noteHubInvalidation(invalidated) }
    }

    /// Applies `OutboxReconciler` to every live non-refetch row for `key`.
    @discardableResult
    private func reconcileRowsForKey(_ key: String, server: PlexWatchState, scope: SyncScope,
                                     now: TimeInterval, batch: inout RowBatch,
                                     mirrors: inout [String: WatchStateRow],
                                     history: inout [HistoryEntry],
                                     excludingRowIDs: Set<String> = [],
                                     onlyRowID: String? = nil) -> Bool {
        var changed = false
        let candidates = batch.rows.filter { row in
            guard row.ratingKey == key, Self.isLive(row.status), !excludingRowIDs.contains(row.rowID) else {
                return false
            }
            if let onlyRowID, row.rowID != onlyRowID { return false }
            return true
        }
        for row in candidates {
            // An explicit mark-unwatched suppresses automatic completion: a
            // completion-shaped row whose event epoch is at/after that intent
            // is superseded and dropped during reconciliation too (it must
            // never resend, settle, or become a conflict).
            if let unscrobbleAt = lastExplicitUnscrobbleAt[WatchStateKey(scope: scope, ratingKey: key)],
               TimeInterval(row.eventEpoch) >= unscrobbleAt {
                let trackerPending = row.sessionID.flatMap {
                    sessions[$0]?.tracker.snapshot().pending
                } ?? [:]
                if isCompletionShaped(row, trackerPending: trackerPending) {
                    batch.remove(row)
                    changed = true
                    continue
                }
            }
            let context = reconcileContext(scope: scope, key: key, rows: batch.rows, row: row)
            let decision = OutboxReconciler.decide(row: row, server: server, context: context, now: now)
            switch decision {
            case .confirm:
                batch.remove(row)
                if row.explicit {
                    stampConfirmedExplicitUnscrobble(row: row, scope: scope, now: now)
                    history.append(explicitHistoryEntry(for: row, scope: scope, now: now,
                                                        mirror: mirrors[key]))
                }
                lastConfirmedAt[scope] = Int(now)
                changed = true
            case .dropStalePassive, .dropSuperseded:
                batch.remove(row)
                changed = true
            case .conflict:
                var updated = row
                updated.status = .conflict
                updated.lastError = "Server state changed remotely"
                updated.settleAfter = nil
                updated.nextAttemptAt = nil
                updated.updatedAt = Int(now)
                batch.put(updated)
                lastError[scope] = updated.lastError
                changed = true
            case .resend:
                // A `.pending` row (passive progress or an explicit intent the
                // server has not applied yet) stays pending as-is and is sent
                // by the caller; only in-flight / settled rows need a state
                // change here.
                if row.status == .sending {
                    var updated = row
                    updated.status = .pending
                    updated.nextAttemptAt = nil
                    updated.updatedAt = Int(now)
                    batch.put(updated)
                    changed = true
                } else if row.status == .sentUnconfirmed {
                    // A settled row that still matches base goes back to pending for a bounded retry.
                    var updated = row
                    updated.attempts = row.attempts + 1
                    updated.settleAfter = nil
                    updated.updatedAt = Int(now)
                    if retryPolicy.givesUp(attempts: updated.attempts, explicit: row.explicit) {
                        updated.status = .failed
                        updated.nextAttemptAt = nil
                        updated.lastError = "Server did not apply the change after \(updated.attempts) attempts"
                        lastError[scope] = updated.lastError
                    } else {
                        updated.status = .pending
                        updated.nextAttemptAt = Int(now) + Int(ceil(retryPolicy.delay(attempt: updated.attempts, random: random())))
                    }
                    batch.put(updated)
                    changed = true
                }
            case .keep, .keepActivePassive, .acceptServer:
                break
            }
        }
        return changed
    }

    private func reconcileContext(scope: SyncScope, key: String, rows: [OutboxRow],
                                  row: OutboxRow, excluding: String? = nil) -> ReconcileContext {
        let hintAt = lastHintAt[scope]?[key] ?? Self.infinityNow
        let remoteAt = lastRemoteChangeAt[WatchStateKey(scope: scope, ratingKey: key)]
        let hintAfterEnqueue = hintAt > TimeInterval(row.createdAt)
        let observedRemoteAfterEnqueue = hintAfterEnqueue
            || (remoteAt.map { $0 > TimeInterval(row.createdAt) } ?? false)
        let createdAfterObservedRemote = remoteAt.map { TimeInterval(row.createdAt) >= $0 } ?? false
        let hasScrobble = rows.contains {
            $0.rowID != (excluding ?? row.rowID) && $0.ratingKey == key && $0.kind == .scrobble
                && Self.isLive($0.status)
        }
        return ReconcileContext(
            hasActiveSession: hasActiveSession(scope: scope, ratingKey: key),
            remoteChangeObserved: observedRemoteAfterEnqueue,
            localIntentCreatedAfterRemoteChange: createdAfterObservedRemote && !hintAfterEnqueue,
            hasScrobbleEnqueued: hasScrobble
        )
    }

    /// Updates the mirror's server cache from a fresh server read, detecting
    /// external changes (used for conflict attribution), and updates the local
    /// optimistic fields only when no pending local mutation/active session owns them.
    private func applyServerState(_ state: PlexWatchState, ratingKey: String, scope: SyncScope,
                                  mirrors: inout [String: WatchStateRow], rows: [OutboxRow],
                                  now: TimeInterval) {
        var mirror = mirrors[ratingKey] ?? WatchStateRow(scope: scope, ratingKey: ratingKey)
        let newCount = state.viewCount ?? 0
        let newOffset = state.viewOffsetMs
        let hadCache = mirror.serverSyncedAt != nil || mirror.serverPlayCount != nil
        if hadCache {
            let changed = (mirror.serverPlayCount ?? 0) != newCount
                || (mirror.serverViewOffsetMs ?? 0) != (newOffset ?? 0)
            if changed {
                lastRemoteChangeAt[mirror.key] = now
            }
        }
        mirror.serverWatched = newCount > 0
        mirror.serverPlayCount = newCount
        mirror.serverViewOffsetMs = newOffset
        mirror.serverLastViewedAt = state.lastViewedAt
        mirror.serverSyncedAt = Int(now)
        if mirror.durationMs == 0, let duration = state.durationMs { mirror.durationMs = duration }
        if mirror.mediaType == nil { mirror.mediaType = state.mediaType }

        let live = rows.filter { $0.ratingKey == ratingKey && Self.isLive($0.status) }
        let hasPendingExplicit = live.contains { $0.kind == .scrobble || $0.kind == .unscrobble }
        let active = hasActiveSession(scope: scope, ratingKey: ratingKey)
        if hasPendingExplicit {
            // Keep optimistic explicit values; server cache is refreshed above.
        } else if active {
            if live.isEmpty {
                mirror.watched = newCount > 0
                mirror.playCount = newCount
                mirror.lastViewedAt = state.lastViewedAt ?? mirror.lastViewedAt
            }
            // The active playhead owns positionMs — never overwrite it here.
        } else if !live.isEmpty {
            // Pending local passive progress owns the local position.
            mirror.watched = newCount > 0
            mirror.playCount = newCount
        } else {
            mirror.watched = newCount > 0
            mirror.playCount = newCount
            mirror.lastViewedAt = state.lastViewedAt
            mirror.positionMs = max(0, newOffset ?? 0)
            mirror.source = .server
            mirror.localUpdatedAt = Int(now)
        }
        mirrors[ratingKey] = mirror
    }

    /// After reconciliation settles a key, aligns the mirror's local values
    /// with the server when nothing local is pending and no session is active.
    private func reconcileMirrorLocal(server: PlexWatchState, key: String,
                                      mirrors: inout [String: WatchStateRow], rows: [OutboxRow],
                                      now: TimeInterval) {
        guard var mirror = mirrors[key] else { return }
        let live = rows.filter { $0.ratingKey == key && Self.isLive($0.status) }
        let hasPendingExplicit = live.contains { $0.kind == .scrobble || $0.kind == .unscrobble }
        let active = hasActiveSession(scope: mirror.scope, ratingKey: key)
        if hasPendingExplicit { return }
        if live.isEmpty && !active {
            mirror.watched = server.isWatched
            mirror.playCount = server.viewCount ?? 0
            mirror.positionMs = max(0, server.viewOffsetMs ?? 0)
            mirror.lastViewedAt = server.lastViewedAt
            mirror.source = .server
            mirror.localUpdatedAt = Int(now)
            mirrors[key] = mirror
        } else if live.isEmpty && active {
            mirror.watched = server.isWatched
            mirror.playCount = server.viewCount ?? 0
            mirror.lastViewedAt = server.lastViewedAt ?? mirror.lastViewedAt
            if let rt = sessions.values.first(where: {
                $0.scope == mirror.scope && $0.ratingKey == key && $0.state == .active
            }), rt.tracker.playheadMs > 0 {
                mirror.positionMs = rt.tracker.playheadMs
            }
            mirrors[key] = mirror
        }
    }

    // MARK: - Pump

    /// One deterministic pump tick: heartbeat active sessions, process due
    /// hints, poll when due, then send/settle/reconcile due rows (bounded).
    public func step(now: TimeInterval) async {
        guard let scope = activeScope, !deactivatingScopes.contains(scope) else { return }
        let epoch = scopeEpoch(scope)
        await rebaseClockIfNeeded(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        if !sleepingScopes.contains(scope) {
            let active = sessions.values.filter { $0.scope == scope && $0.state == .active }
                .sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
            for rt in active {
                await applyEvent(.tick(timeMs: rt.tracker.playheadMs), sessionID: rt.sessionID, now: now,
                                 epoch: epoch)
                guard isCurrent(scope, epoch) else { return }
            }
        }
        await processDueHints(scope: scope, now: now, epoch: epoch)
        guard isCurrent(scope, epoch) else { return }
        if !parkedScopes.contains(scope), monitors[scope]?.pollDue(now: now) == true,
           let transport = transportProvider(scope) {
            await reconcileScope(scope: scope, keys: nil, transport: transport, now: now,
                                 epoch: epoch)
            guard isCurrent(scope, epoch) else { return }
            monitors[scope]?.notePoll(now: now)
        }
        guard let transport = transportProvider(scope), !parkedScopes.contains(scope) else {
            await closeEndedSessionsIfDrained(scope: scope, now: now, epoch: epoch)
            return
        }
        await executeDueWork(scope: scope, now: now, transport: transport, maxIterations: 64,
                             epoch: epoch)
    }

    /// Shifts pending schedule timestamps when the wall clock jumps backward so
    /// backoff/settle never stalls; ordering itself is `seq`-based.
    private func rebaseClockIfNeeded(scope: SyncScope, now: TimeInterval,
                                     epoch: Int? = nil,
                                     allowDeactivatingFlush: Bool = false) async {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        if let last = lastObservedNow[scope], now < last {
            let shift = Int(ceil(last - now))
            if shift > 0 {
                let rows = await loadRows(scope: scope)
                guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
                var changed: [OutboxRow] = []
                for var row in rows {
                    var didChange = false
                    if let next = row.nextAttemptAt {
                        row.nextAttemptAt = max(Int(now), next - shift)
                        didChange = true
                    }
                    if let settle = row.settleAfter {
                        row.settleAfter = max(Int(now), settle - shift)
                        didChange = true
                    }
                    if didChange {
                        row.updatedAt = Int(now)
                        changed.append(row)
                    }
                }
                if !changed.isEmpty {
                    guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
                    _ = try? await store.commit(SyncCommit(upsertRows: changed))
                }
            }
            lastObservedNow[scope] = now
        } else {
            lastObservedNow[scope] = max(lastObservedNow[scope] ?? now, now)
        }
    }

    private func executeDueWork(scope: SyncScope, now: TimeInterval, transport: any SyncTransport,
                                maxIterations: Int, callTimeout: TimeInterval? = nil,
                                epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async {
        let epoch = epoch ?? scopeEpoch(scope)
        for _ in 0..<maxIterations {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
                  !parkedScopes.contains(scope) else { break }
            let rows = await loadRows(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
                  let candidate = nextDueRow(in: rows, now: now) else { break }
            let progressed = await process(row: candidate, scope: scope, now: now,
                                           transport: transport, callTimeout: callTimeout,
                                           epoch: epoch,
                                           allowDeactivatingFlush: allowDeactivatingFlush)
            if !progressed || !isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) {
                break
            }
        }
        await closeEndedSessionsIfDrained(scope: scope, now: now, epoch: epoch,
                                          allowDeactivatingFlush: allowDeactivatingFlush)
    }

    /// Selection rules: due reads (`refetch`) first; otherwise the lowest-`seq`
    /// eligible row. A row is blocked when an earlier (lower `seq`) live
    /// non-refetch row for the same key is pending/sending/sentUnconfirmed —
    /// so a stale retry can never overtake newer work or vice versa.
    private func nextDueRow(in rows: [OutboxRow], now: TimeInterval) -> OutboxRow? {
        let nowInt = Int(now)
        for row in rows where row.kind == .refetch {
            guard row.status == .pending, !orphanRowIDs.contains(row.rowID) else { continue }
            if let next = row.nextAttemptAt, next > nowInt { continue }
            return row
        }
        for row in rows {
            if orphanRowIDs.contains(row.rowID) { continue }
            let blocked = rows.contains { other in
                other.rowID != row.rowID && other.scope == row.scope && other.ratingKey == row.ratingKey
                    && other.seq < row.seq && other.kind != .refetch
                    && !orphanRowIDs.contains(other.rowID)
                    && (other.status == .pending || other.status == .sending || other.status == .sentUnconfirmed)
            }
            if blocked { continue }
            switch row.status {
            case .pending:
                if let next = row.nextAttemptAt, next > nowInt { continue }
                return row
            case .sentUnconfirmed:
                if let settle = row.settleAfter, settle <= nowInt { return row }
                continue
            case .sending, .failed, .conflict:
                continue
            }
        }
        return nil
    }

    private func process(row initial: OutboxRow, scope: SyncScope, now: TimeInterval,
                         transport: any SyncTransport, callTimeout: TimeInterval?,
                         epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        if initial.kind != .refetch, initial.status == .pending,
           rowsNeedingReconcile.contains(initial.rowID) {
            rowsNeedingReconcile.remove(initial.rowID)
            let proceed = await reconcileBeforeSend(row: initial, scope: scope, now: now,
                                                    transport: transport, callTimeout: callTimeout,
                                                    epoch: epoch,
                                                    allowDeactivatingFlush: allowDeactivatingFlush)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            if !proceed { return true }
        }
        switch initial.kind {
        case .timeline:
            if initial.status == .sentUnconfirmed {
                return await settleRow(initial, scope: scope, now: now, transport: transport,
                                       callTimeout: callTimeout, epoch: epoch,
                                       allowDeactivatingFlush: allowDeactivatingFlush)
            }
            return await sendTimeline(initial, scope: scope, now: now, transport: transport,
                                      callTimeout: callTimeout, epoch: epoch,
                                      allowDeactivatingFlush: allowDeactivatingFlush)
        case .scrobble, .unscrobble:
            if initial.status == .sentUnconfirmed {
                return await settleRow(initial, scope: scope, now: now, transport: transport,
                                       callTimeout: callTimeout, epoch: epoch,
                                       allowDeactivatingFlush: allowDeactivatingFlush)
            }
            return await sendExplicit(initial, scope: scope, now: now, transport: transport,
                                      callTimeout: callTimeout, epoch: epoch,
                                      allowDeactivatingFlush: allowDeactivatingFlush)
        case .refetch:
            return await executeRefetch(initial, scope: scope, now: now, transport: transport,
                                        callTimeout: callTimeout, epoch: epoch,
                                        allowDeactivatingFlush: allowDeactivatingFlush)
        }
    }

    // MARK: - Row execution

    private func sendTimeline(_ row: OutboxRow, scope: SyncScope, now: TimeInterval,
                              transport: any SyncTransport, callTimeout: TimeInterval?,
                              epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        guard case .timeline(let originalReport) = row.payload else {
            await dropRow(row, scope: scope, now: now, epoch: epoch,
                              allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }
        // Completion-shaped reports are governed by the tracker's pending map
        // (the coalescer may have downgraded the row flag behind an explicit
        // intent, but the tracker still considers the report completion-shaped).
        var trackerPending: [Int: PlaybackSyncTracker.PendingReport] = [:]
        if let sid = row.sessionID, let rt = sessions[sid] {
            trackerPending = rt.tracker.snapshot().pending
        }
        let completionShaped = isCompletionShaped(row, trackerPending: trackerPending)

        // A pending completion-shaped report for a session whose completion is
        // already handled (e.g. another session or remote device completed it)
        // is superseded: never send a second completion-shaped report.
        if completionShaped, let sid = row.sessionID, let rt = sessions[sid],
           rt.tracker.isCompletionHandled {
            await dropRow(row, scope: scope, now: now, epoch: epoch,
                              allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }

        // An explicit "mark unwatched" for this key suppresses automatic
        // completion: a completion-shaped report whose event epoch is at/after
        // that intent is never sent (sending it would let PMS re-complete the
        // item against the user's intent). The tracker's pending report is
        // dismissed with a no-op `.unknown` ack so the session keeps its state
        // machine clean; plain (non-completion) progress reports still flow.
        // The suppression stands until a later explicit mark-watched.
        if completionShaped,
           let unscrobbleAt = lastExplicitUnscrobbleAt[WatchStateKey(scope: scope,
                                                                     ratingKey: row.ratingKey)],
           TimeInterval(row.eventEpoch) >= unscrobbleAt {
            var batch = RowBatch(rows: await loadRows(scope: scope))
            var mirrors = await loadMirrors(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            var records: [SyncSessionRecord] = []
            if let sid = row.sessionID, var rt = sessions[sid] {
                var tracker = rt.tracker
                _ = tracker.acknowledge(commandID: row.commandID,
                                        ack: .unknown("suppressed-by-explicit-unscrobble"), now: now)
                rt.tracker = tracker
                sessions[sid] = rt
                records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
            }
            if let current = batch.rows.first(where: { $0.rowID == row.rowID }) {
                batch.remove(current)
            }
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, sessions: records,
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }

        // 1) Persist `sending` BEFORE the network call.
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              batch.rows.contains(where: { $0.rowID == row.rowID && $0.status == .pending }) else { return false }
        var sending = row
        sending.status = .sending
        sending.updatedAt = Int(now)
        batch.put(sending)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        // Offline-queued reports carry offline=1 and the ORIGINAL updated epoch.
        var report = originalReport
        report.offline = row.offline
        let sessionID = row.sessionID ?? UUID()
        do {
            let ack = try await runWithTimeout(callTimeout) { [transport, report, sessionID] in
                try await transport.sendTimeline(report, sessionID: sessionID)
            }
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            return await handleTimelineAck(row, ack: ack, report: report, scope: scope, now: now,
                                           epoch: epoch,
                                           allowDeactivatingFlush: allowDeactivatingFlush)
        } catch {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            return await handleRowFailure(row, error: error, scope: scope, now: now,
                                          epoch: epoch,
                                          allowDeactivatingFlush: allowDeactivatingFlush)
        }
    }

    private func handleTimelineAck(_ row: OutboxRow, ack: TimelineAck, report: TimelineReport,
                                   scope: SyncScope, now: TimeInterval,
                                   epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        let nowInt = Int(now)
        let rows = await loadRows(scope: scope)
        var batch = RowBatch(rows: rows)
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []

        // Feed the ack into the session tracker.
        if let sid = row.sessionID, var rt = sessions[sid] {
            var tracker = rt.tracker
            let wasHandled = tracker.isCompletionHandled
            let commands = tracker.acknowledge(commandID: row.commandID, ack: ack, now: now)
            let nowHandled = tracker.isCompletionHandled
            rt.tracker = tracker
            if !wasHandled && nowHandled && !rt.completedRecorded {
                rt.completedRecorded = true
                history.append(makeHistoryEntry(event: .completed, sessionID: sid,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope, positionMs: tracker.playheadMs, at: now))
            }
            sessions[sid] = rt
            let base = ServerWatchBase(viewCount: tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[row.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in commands {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now,
                                    offline: connectivity[scope] == .offline, base: base)
            }
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now, state: .active))
        }

        // Row transition. Only touch the row when it still exists in the fresh
        // row set AND is still `sending`: a concurrent reconcile/poll may have
        // confirmed and removed it (or flagged it conflict) while this send was
        // in flight — never resurrect a zombie row.
        if let current = batch.rows.first(where: { $0.rowID == row.rowID }),
           current.status == .sending {
            if row.mayComplete {
                var unconfirmed = current
                unconfirmed.status = .sentUnconfirmed
                unconfirmed.sentAt = nowInt
                unconfirmed.settleAfter = Int(ceil(now + timing.settleDelay))
                unconfirmed.updatedAt = nowInt
                unconfirmed.lastError = nil
                batch.put(unconfirmed)
            } else {
                batch.remove(current)
            }
        }

        // Mirror: server cache from the ack; local position stays local.
        var mirror = mirrors[row.ratingKey] ?? WatchStateRow(scope: scope, ratingKey: row.ratingKey)
        switch ack {
        case .progress(let viewCount, let viewOffset):
            if let viewCount {
                mirror.serverPlayCount = viewCount
                mirror.serverWatched = viewCount > 0
                mirror.serverSyncedAt = nowInt
            }
            if let viewOffset {
                mirror.serverViewOffsetMs = viewOffset > 0 ? viewOffset : nil
                mirror.serverSyncedAt = nowInt
            }
        case .complete(let viewCount):
            mirror.serverWatched = true
            if let viewCount { mirror.serverPlayCount = max(viewCount, mirror.serverPlayCount ?? 0) }
            mirror.serverViewOffsetMs = nil
            mirror.serverSyncedAt = nowInt
        case .ignore, .unknown:
            break
        }
        if mirror.durationMs == 0 { mirror.durationMs = report.durationMs }
        mirrors[row.ratingKey] = mirror
        batch.affectedKeys.insert(row.ratingKey)

        // A `complete` ack means the server's watched rule applied: tell other
        // active sessions for the key so a racing session never re-completes.
        if case .complete(let viewCount) = ack, let count = viewCount, count > 0 {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            await noteExternalCountForOtherSessions(scope: scope, ratingKey: row.ratingKey,
                                                    excluding: row.sessionID, viewCount: count,
                                                    now: now, batch: &batch, history: &history,
                                                    records: &records)
            if var mirror = mirrors[row.ratingKey] {
                mirror.serverPlayCount = max(count, mirror.serverPlayCount ?? 0)
                mirror.serverWatched = true
                mirror.serverViewOffsetMs = nil
                mirror.serverSyncedAt = nowInt
                mirrors[row.ratingKey] = mirror
            }
        }

        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch,
                     allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        lastConfirmedAt[scope] = nowInt
        lastError[scope] = nil
        connectivity[scope] = .online
        return true
    }

    private func sendExplicit(_ row: OutboxRow, scope: SyncScope, now: TimeInterval,
                              transport: any SyncTransport, callTimeout: TimeInterval?,
                              epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        let watched = row.kind == .scrobble
        // 1) Persist `sending` before the network call.
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              batch.rows.contains(where: { $0.rowID == row.rowID && $0.status == .pending }) else { return false }
        var sending = row
        sending.status = .sending
        sending.updatedAt = Int(now)
        batch.put(sending)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        do {
            try await runWithTimeout(callTimeout) { [transport, ratingKey = row.ratingKey, watched] in
                try await transport.setWatched(ratingKey: ratingKey, watched: watched)
            }
            batch = RowBatch(rows: await loadRows(scope: scope))
            mirrors = await loadMirrors(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
                  let current = batch.rows.first(where: { $0.rowID == row.rowID }),
                  current.status == .sending else { return false }
            // Use the fresh row, never the pre-await snapshot: reconcile may
            // have changed its status or removed it while the send was suspended.
            var unconfirmed = current
            unconfirmed.status = .sentUnconfirmed
            unconfirmed.sentAt = Int(now)
            let settle = current.explicit ? timing.explicitSettleDelay : timing.settleDelay
            unconfirmed.settleAfter = Int(ceil(now + settle))
            unconfirmed.updatedAt = Int(now)
            unconfirmed.lastError = nil
            batch.put(unconfirmed)
            if var mirror = mirrors[row.ratingKey], !current.explicit {
                // Automatic completion scrobble: reflect it optimistically.
                mirror.watched = true
                mirror.playCount = max((mirror.serverPlayCount ?? 0) + 1, mirror.playCount)
                mirror.lastViewedAt = Int(now)
                mirror.positionMs = 0
                mirrors[row.ratingKey] = mirror
            }
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            lastError[scope] = nil
            connectivity[scope] = .online
            return true
        } catch {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            return await handleRowFailure(row, error: error, scope: scope, now: now,
                                          epoch: epoch,
                                          allowDeactivatingFlush: allowDeactivatingFlush)
        }
    }

    /// Confirms a `sent_unconfirmed` row by reading server state after the
    /// settle window, then confirms/resends/conflicts it.
    private func settleRow(_ initialRow: OutboxRow, scope: SyncScope, now: TimeInterval,
                           transport: any SyncTransport, callTimeout: TimeInterval?,
                           epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        var row = initialRow
        let state: PlexWatchState
        do {
            state = try await runWithTimeout(callTimeout) { [transport, key = row.ratingKey] in
                try await transport.fetchWatchState(ratingKey: key)
            }
        } catch {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            // Confirmation read failed: keep the row unconfirmed, retry the settle.
            if let sid = row.sessionID, var rt = sessions[sid] {
                rt.tracker.refetchFailed()
                sessions[sid] = rt
            }
            let failure = SyncFailureClassifier.classify(error)
            applyFailureSideEffects(failure, scope: scope, message: failureText(error))
            var batch = RowBatch(rows: await loadRows(scope: scope))
            var mirrors = await loadMirrors(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
                  let current = batch.rows.first(where: { $0.rowID == row.rowID }),
                  current.status == .sentUnconfirmed else { return false }
            row = current
            var updated = row
            let attempt = max(1, row.attempts)
            updated.settleAfter = Int(ceil(now + retryPolicy.delay(attempt: attempt, random: random())))
            updated.lastError = failureText(error)
            updated.updatedAt = Int(now)
            batch.put(updated)
            var records: [SyncSessionRecord] = []
            if let sid = row.sessionID, let rt = sessions[sid] {
                records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
            }
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, sessions: records,
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              let current = batch.rows.first(where: { $0.rowID == row.rowID }),
              current.status == .sentUnconfirmed else { return false }
        row = current
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        batch.affectedKeys.insert(row.ratingKey)
        applyServerState(state, ratingKey: row.ratingKey, scope: scope, mirrors: &mirrors,
                         rows: batch.rows, now: now)

        // Resolve the owning session tracker (external count first, then refetch).
        if let sid = row.sessionID, var rt = sessions[sid] {
            var tracker = rt.tracker
            let wasHandled = tracker.isCompletionHandled
            if let count = state.viewCount, count > tracker.baselineViewCount {
                _ = tracker.noteExternalViewCount(count)
            }
            var followUps: [SyncCommand] = []
            if tracker.awaitingRefetchReason != nil {
                followUps = tracker.refetchResult(viewCount: state.viewCount)
            }
            rt.tracker = tracker
            if !wasHandled && tracker.isCompletionHandled && !rt.completedRecorded {
                rt.completedRecorded = true
                history.append(makeHistoryEntry(event: .completed, sessionID: sid,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope, positionMs: tracker.playheadMs, at: now))
            }
            sessions[sid] = rt
            let base = ServerWatchBase(viewCount: tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[row.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in followUps {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now,
                                    offline: connectivity[scope] == .offline, base: base)
            }
            if tracker.isCompletionHandled {
                let pending = tracker.snapshot().pending
                for other in batch.rows where other.rowID != row.rowID
                    && other.sessionID == sid
                    && isCompletionShaped(other, trackerPending: pending)
                    && other.status == .sentUnconfirmed {
                    batch.remove(other)
                }
            }
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
        }
        if let count = state.viewCount, count > 0 {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            await noteExternalCountForOtherSessions(scope: scope, ratingKey: row.ratingKey,
                                                    excluding: row.sessionID, viewCount: count,
                                                    now: now, batch: &batch, history: &history,
                                                    records: &records)
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        let context = reconcileContext(scope: scope, key: row.ratingKey, rows: batch.rows, row: row)
        let decision = OutboxReconciler.decide(row: row, server: state, context: context, now: now)
        switch decision {
        case .confirm:
            batch.remove(row)
            if row.explicit {
                stampConfirmedExplicitUnscrobble(row: row, scope: scope, now: now)
                history.append(explicitHistoryEntry(for: row, scope: scope, now: now,
                                                    mirror: mirrors[row.ratingKey]))
            }
            lastConfirmedAt[scope] = Int(now)
        case .dropSuperseded, .dropStalePassive:
            batch.remove(row)
        case .resend:
            var updated = row
            updated.attempts = row.attempts + 1
            updated.settleAfter = nil
            updated.updatedAt = Int(now)
            if retryPolicy.givesUp(attempts: updated.attempts, explicit: row.explicit) {
                updated.status = .failed
                updated.nextAttemptAt = nil
                updated.lastError = "Server did not apply the change after \(updated.attempts) attempts"
            } else {
                updated.status = .pending
                updated.nextAttemptAt = Int(now) + Int(ceil(retryPolicy.delay(attempt: updated.attempts, random: random())))
                updated.lastError = "Change not yet visible on the server; retrying"
            }
            lastError[scope] = updated.lastError
            batch.put(updated)
        case .conflict:
            var updated = row
            updated.status = .conflict
            updated.settleAfter = nil
            updated.nextAttemptAt = nil
            updated.lastError = "Server state changed remotely"
            updated.updatedAt = Int(now)
            batch.put(updated)
            lastError[scope] = updated.lastError
        case .keep, .keepActivePassive, .acceptServer:
            break
        }
        reconcileMirrorLocal(server: state, key: row.ratingKey, mirrors: &mirrors,
                             rows: batch.rows, now: now)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch,
                     allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        lastRemoteCheckAt[scope] = Int(now)
        if !parkedScopes.contains(scope) { connectivity[scope] = .online }
        return true
    }

    /// Reconciles one pending row against the server before it is (re)sent.
    /// Returns true when the row should proceed to be sent.
    private func reconcileBeforeSend(row: OutboxRow, scope: SyncScope, now: TimeInterval,
                                     transport: any SyncTransport,
                                     callTimeout: TimeInterval?,
                                     epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        let state: PlexWatchState
        do {
            state = try await runWithTimeout(callTimeout) { [transport, key = row.ratingKey] in
                try await transport.fetchWatchState(ratingKey: key)
            }
        } catch {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            rowsNeedingReconcile.insert(row.rowID)
            _ = await handleRowFailure(row, error: error, scope: scope, now: now,
                                      epoch: epoch,
                                      allowDeactivatingFlush: allowDeactivatingFlush)
            return false
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              batch.rows.contains(where: { $0.rowID == row.rowID && $0.status == .pending }) else { return false }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        batch.affectedKeys.insert(row.ratingKey)
        applyServerState(state, ratingKey: row.ratingKey, scope: scope, mirrors: &mirrors,
                         rows: batch.rows, now: now)

        if let sid = row.sessionID, var rt = sessions[sid] {
            var tracker = rt.tracker
            let wasHandled = tracker.isCompletionHandled
            if let count = state.viewCount, count > tracker.baselineViewCount {
                _ = tracker.noteExternalViewCount(count)
            }
            rt.tracker = tracker
            if !wasHandled && tracker.isCompletionHandled && !rt.completedRecorded {
                rt.completedRecorded = true
                history.append(makeHistoryEntry(event: .completed, sessionID: sid,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope, positionMs: tracker.playheadMs, at: now))
            }
            sessions[sid] = rt
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
        }
        // Re-evaluate just this row.
        let changed = reconcileRowsForKey(row.ratingKey, server: state, scope: scope, now: now,
                                          batch: &batch, mirrors: &mirrors, history: &history,
                                          onlyRowID: row.rowID)
        reconcileMirrorLocal(server: state, key: row.ratingKey, mirrors: &mirrors,
                             rows: batch.rows, now: now)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch,
                     allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        lastRemoteCheckAt[scope] = Int(now)
        if !parkedScopes.contains(scope) { connectivity[scope] = .online }
        guard changed else { return true }
        // Changed rows may only have had their mirror updated (e.g. keepActivePassive);
        // proceed to send only when the row is still a due pending row.
        return batch.rows.contains { $0.rowID == row.rowID && $0.status == .pending }
    }

    private func executeRefetch(_ row: OutboxRow, scope: SyncScope, now: TimeInterval,
                                transport: any SyncTransport, callTimeout: TimeInterval?,
                                epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        // 1) Persist `sending` before the read (a crash re-issues a read-only refetch).
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              batch.rows.contains(where: { $0.rowID == row.rowID && $0.status == .pending }) else { return false }
        var sending = row
        sending.status = .sending
        sending.updatedAt = Int(now)
        batch.put(sending)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        let state: PlexWatchState
        do {
            state = try await runWithTimeout(callTimeout) { [transport, key = row.ratingKey] in
                try await transport.fetchWatchState(ratingKey: key)
            }
        } catch {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            return await handleRefetchFailure(row, error: error, scope: scope, now: now,
                                              epoch: epoch,
                                              allowDeactivatingFlush: allowDeactivatingFlush)
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        batch = RowBatch(rows: await loadRows(scope: scope))
        mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              batch.rows.contains(where: { $0.rowID == row.rowID && $0.status == .sending }) else { return false }
        var history: [HistoryEntry] = []
        var records: [SyncSessionRecord] = []
        batch.affectedKeys.insert(row.ratingKey)
        applyServerState(state, ratingKey: row.ratingKey, scope: scope, mirrors: &mirrors,
                         rows: batch.rows, now: now)

        // Resolve the owning session tracker.
        if let sid = row.sessionID, var rt = sessions[sid] {
            var tracker = rt.tracker
            let wasHandled = tracker.isCompletionHandled
            if let count = state.viewCount, count > tracker.baselineViewCount {
                _ = tracker.noteExternalViewCount(count)
            }
            var followUps: [SyncCommand] = []
            if tracker.awaitingRefetchReason != nil {
                followUps = tracker.refetchResult(viewCount: state.viewCount)
            }
            rt.tracker = tracker
            if !wasHandled && tracker.isCompletionHandled && !rt.completedRecorded {
                rt.completedRecorded = true
                history.append(makeHistoryEntry(event: .completed, sessionID: sid,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope, positionMs: tracker.playheadMs, at: now))
            }
            sessions[sid] = rt
            let base = ServerWatchBase(viewCount: tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[row.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in followUps {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now,
                                    offline: connectivity[scope] == .offline, base: base)
            }
            // The refetch settles any unconfirmed completion-shaped rows of this session.
            if tracker.isCompletionHandled {
                let pending = tracker.snapshot().pending
                for other in batch.rows where other.sessionID == sid
                    && isCompletionShaped(other, trackerPending: pending)
                    && (other.status == .sentUnconfirmed || other.status == .pending) {
                    batch.remove(other)
                }
            }
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
        }
        if let count = state.viewCount, count > 0 {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            await noteExternalCountForOtherSessions(scope: scope, ratingKey: row.ratingKey,
                                                    excluding: row.sessionID, viewCount: count,
                                                    now: now, batch: &batch, history: &history,
                                                    records: &records)
        }
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }

        // The read-only refetch row is done; reconcile any other live rows for the key.
        batch.remove(row)
        _ = reconcileRowsForKey(row.ratingKey, server: state, scope: scope, now: now,
                                batch: &batch, mirrors: &mirrors, history: &history)
        reconcileMirrorLocal(server: state, key: row.ratingKey, mirrors: &mirrors,
                             rows: batch.rows, now: now)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     sessions: records, history: history, epoch: epoch,
                     allowDeactivatingFlush: allowDeactivatingFlush)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        lastConfirmedAt[scope] = Int(now)
        lastRemoteCheckAt[scope] = Int(now)
        lastError[scope] = nil
        if !parkedScopes.contains(scope) { connectivity[scope] = .online }
        return true
    }

    private func handleRefetchFailure(_ row: OutboxRow, error: Error, scope: SyncScope,
                                      now: TimeInterval, epoch: Int? = nil,
                                      allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        let failure = SyncFailureClassifier.classify(error)
        var reason: RefetchReason?
        if let sid = row.sessionID, var rt = sessions[sid] {
            reason = rt.tracker.awaitingRefetchReason
            rt.tracker.refetchFailed()
            sessions[sid] = rt
        }
        // M4/M5: an `.afterScrobbleFailure` confirmation keeps its slot; the
        // refetch row backs off and the heartbeat re-issues the confirmation.
        if reason == .afterScrobbleFailure {
            await persistRuntimeSessionIfPresent(row.sessionID, now: now, epoch: epoch,
                                                 allowDeactivatingFlush: allowDeactivatingFlush)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            return await handleRowFailure(row, error: error, scope: scope, now: now,
                                          epoch: epoch,
                                          allowDeactivatingFlush: allowDeactivatingFlush)
        }
        if let sid = row.sessionID, let reason {
            // The tracker cleared its awaiting slot: the next heartbeat re-arms
            // completion. Drop the now-meaningless refetch row so the fresh
            // report is not queued behind stale rows.
            var batch = RowBatch(rows: await loadRows(scope: scope))
            var mirrors = await loadMirrors(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            batch.remove(row)
            if reason != .confirmComplete {
                for other in batch.rows where other.sessionID == sid && other.kind == .timeline
                    && other.mayComplete && other.status == .sentUnconfirmed {
                    batch.remove(other)
                }
            }
            applyFailureSideEffects(failure, scope: scope, message: failureText(error))
            var records: [SyncSessionRecord] = []
            if let rt = sessions[sid] {
                records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
            }
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now, sessions: records,
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }
        return await handleRowFailure(row, error: error, scope: scope, now: now,
                                      epoch: epoch,
                                      allowDeactivatingFlush: allowDeactivatingFlush)
    }

    private func persistRuntimeSessionIfPresent(_ sid: UUID?, now: TimeInterval,
                                                epoch: Int? = nil,
                                                allowDeactivatingFlush: Bool = false) async {
        if let sid {
            await persistRuntimeSession(sid, now: now, epoch: epoch,
                                        allowDeactivatingFlush: allowDeactivatingFlush)
        }
    }

    /// Applies the failure policy to a row whose network call failed.
    private func handleRowFailure(_ row: OutboxRow, error: Error, scope: SyncScope,
                                  now: TimeInterval, epoch: Int? = nil,
                                  allowDeactivatingFlush: Bool = false) async -> Bool {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        let failure = SyncFailureClassifier.classify(error)
        let message = failureText(error)
        let nowInt = Int(now)

        // M4: an ambiguous automatic scrobble failure routes through the
        // tracker's confirm-first entry point (refetch decides), never a blind resend.
        if isAmbiguousWriteFailure(failure), row.kind == .scrobble, !row.explicit,
           let sid = row.sessionID, var rt = sessions[sid] {
            let commands = rt.tracker.scrobbleDeliveryFailed(now: now)
            sessions[sid] = rt
            var batch = RowBatch(rows: await loadRows(scope: scope))
            var mirrors = await loadMirrors(scope: scope)
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
            if let current = batch.rows.first(where: { $0.rowID == row.rowID }) {
                batch.remove(current)
            }
            let base = ServerWatchBase(viewCount: rt.tracker.baselineViewCount,
                                       viewOffsetMs: mirrors[row.ratingKey]?.serverViewOffsetMs,
                                       lastViewedAt: nil)
            for command in commands {
                batch.appendCommand(command, sessionID: command.sessionID, scope: scope,
                                    policy: Self.coalescePolicy, now: now,
                                    offline: connectivity[scope] == .offline, base: base)
            }
            applyFailureSideEffects(failure, scope: scope, message: message)
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         sessions: [sessionRecord(for: rt, rows: batch.rows, now: now)],
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        }

        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return false }
        guard let current = batch.rows.first(where: { $0.rowID == row.rowID }) else {
            // Row was removed concurrently; nothing to persist.
            applyFailureSideEffects(failure, scope: scope, message: message)
            return true
        }
        batch.affectedKeys.insert(current.ratingKey)
        var updated = current
        updated.updatedAt = nowInt

        switch failure {
        case .transport, .rateLimited, .server, .decoding:
            updated.attempts = current.attempts + 1
            if retryPolicy.givesUp(attempts: updated.attempts, explicit: current.explicit) {
                updated.status = .failed
                updated.nextAttemptAt = nil
                updated.lastError = message
            } else {
                updated.status = .pending
                updated.nextAttemptAt = nowInt + Int(ceil(retryPolicy.delay(attempt: updated.attempts, random: random())))
                updated.lastError = message
                if needsReconcileBeforeRetry(row: current, failure: failure) {
                    // The request may have applied: reconcile before resending.
                    rowsNeedingReconcile.insert(current.rowID)
                }
            }
        case .auth:
            // Park the scope; rows are kept untouched (no attempt penalty).
            updated.status = .pending
            updated.nextAttemptAt = nil
            updated.lastError = message
        case .notFound:
            // Item gone from the server: drop the row and surface the reason.
            batch.remove(current)
            lastError[scope] = "Item \(current.ratingKey) no longer exists on this server"
            applyFailureSideEffects(failure, scope: scope, message: message)
            lastError[scope] = "Item \(current.ratingKey) no longer exists on this server"
            await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                         epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
            return true
        case .client:
            updated.attempts = current.attempts + 1
            updated.status = .failed
            updated.nextAttemptAt = nil
            updated.lastError = message
        }
        batch.put(updated)
        applyFailureSideEffects(failure, scope: scope, message: message)
        if updated.status == .failed { lastError[scope] = updated.lastError }
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
        return true
    }

    private func dropRow(_ row: OutboxRow, scope: SyncScope, now: TimeInterval,
                         epoch: Int? = nil, allowDeactivatingFlush: Bool = false) async {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        var batch = RowBatch(rows: await loadRows(scope: scope))
        var mirrors = await loadMirrors(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush),
              let current = batch.rows.first(where: { $0.rowID == row.rowID }) else { return }
        batch.remove(current)
        await commit(scope: scope, batch: batch, mirrors: &mirrors, now: now,
                     epoch: epoch, allowDeactivatingFlush: allowDeactivatingFlush)
    }

    /// Propagates a server-confirmed completion count to every other active
    /// session on the same key (never mutates the excluded session).
    private func noteExternalCountForOtherSessions(scope: SyncScope, ratingKey: String,
                                                   excluding: UUID?, viewCount: Int,
                                                   now: TimeInterval, batch: inout RowBatch,
                                                   history: inout [HistoryEntry],
                                                   records: inout [SyncSessionRecord]) async {
        let matching = sessions.values.filter {
            $0.scope == scope && $0.ratingKey == ratingKey && $0.sessionID != excluding
                && $0.state != .frozen
        }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        for var rt in matching {
            guard viewCount > rt.tracker.baselineViewCount else { continue }
            let wasHandled = rt.tracker.isCompletionHandled
            _ = rt.tracker.noteExternalViewCount(viewCount)
            if !wasHandled && rt.tracker.isCompletionHandled && !rt.completedRecorded {
                rt.completedRecorded = true
                history.append(makeHistoryEntry(event: .completed, sessionID: rt.sessionID,
                                                item: rt.historyItem, ratingKey: rt.ratingKey,
                                                scope: scope, positionMs: rt.tracker.playheadMs, at: now))
            }
            sessions[rt.sessionID] = rt
            records.append(sessionRecord(for: rt, rows: batch.rows, now: now))
        }
    }

    // MARK: - End-of-session bookkeeping

    private func closeEndedSessionsIfDrained(scope: SyncScope, now: TimeInterval,
                                             epoch: Int? = nil,
                                             allowDeactivatingFlush: Bool = false) async {
        let epoch = epoch ?? scopeEpoch(scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        let rows = await loadRows(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        var records: [SyncSessionRecord] = []
        let ended = sessions.values.filter { $0.scope == scope && $0.state == .ended }
        var removed = Set<UUID>()
        for rt in ended {
            let live = rows.contains { $0.sessionID == rt.sessionID && Self.isLive($0.status) }
            if !live {
                records.append(sessionRecord(for: rt, rows: rows, now: now, state: .ended))
                removed.insert(rt.sessionID)
            }
        }
        // Persisted sessions finalized elsewhere (e.g. by recovery) whose
        // tracker is already stopped/ended and whose rows have drained.
        let storedSessions = await loadStoredSessions(scope: scope)
        guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
        for sid in removed { sessions.removeValue(forKey: sid) }
        for record in storedSessions where record.state == .active {
            guard sessions[record.sessionID] == nil else { continue }
            let live = rows.contains { $0.sessionID == record.sessionID && Self.isLive($0.status) }
            guard !live else { continue }
            let mode = record.snapshot.mode
            guard mode == .stopped || mode == .ended else { continue }
            var copy = record
            copy.state = .ended
            copy.updatedAt = Int(now)
            records.append(copy)
        }
        if !records.isEmpty {
            guard isCurrent(scope, epoch, allowDeactivatingFlush: allowDeactivatingFlush) else { return }
            _ = try? await store.commit(SyncCommit(upsertSessions: records))
        }
    }

    // MARK: - Queries

    public func rows(scope: SyncScope) async -> [OutboxRow] {
        await loadRows(scope: scope)
    }

    public func history(scope: SyncScope) async -> [HistoryEntry] {
        (try? await store.history(scope: scope, includeDeleted: false, limit: nil)) ?? []
    }

    public func mirrorOverrides(scope: SyncScope) async -> [String: WatchStateRow] {
        await loadMirrors(scope: scope)
    }

    /// Clears local history (tombstones only — never touches Plex watch state
    /// and never creates an outbox row).
    public func clearHistory(scope: SyncScope, now: TimeInterval) async {
        try? await store.clearHistory(scope: scope, now: Int(now))
    }

    public func deleteHistory(scope: SyncScope, id: Int64, now: TimeInterval) async {
        try? await store.deleteHistory(scope: scope, id: id, now: Int(now))
    }

    /// Explicit sign-out wipe (PLAN.md §4.2): deletes ALL locally stored data
    /// for `scope` — sync sessions, outbox rows, mirror rows and local history
    /// — and drops every in-memory cache for it. Never touches another scope
    /// and never touches Plex watch state. Called only after explicit user
    /// confirmation; clears the active-scope marker too so no wiped row can be
    /// sent afterwards (the app deactivates with a bounded flush first).
    public func wipeScope(_ scope: SyncScope) async -> ScopeWipeResult {
        // Advance before the first await so every older in-flight operation is
        // stale as soon as this wipe begins.
        advanceScopeEpoch(scope)
        let epoch = scopeEpoch(scope)
        deactivatingScopes.remove(scope)
        let scopeRows = await loadRows(scope: scope)
        guard scopeEpoch(scope) == epoch else { return ScopeWipeResult(scope: scope) }
        for row in scopeRows {
            rowsNeedingReconcile.remove(row.rowID)
            orphanRowIDs.remove(row.rowID)
        }
        for (sid, runtime) in sessions where runtime.scope == scope {
            sessions.removeValue(forKey: sid)
        }
        lastHintAt[scope] = nil
        monitors[scope] = nil
        lastObservedNow[scope] = nil
        connectivity[scope] = nil
        lastConfirmedAt[scope] = nil
        lastError[scope] = nil
        lastRemoteCheckAt[scope] = nil
        remoteMode[scope] = nil
        parkedScopes.remove(scope)
        sleepingScopes.remove(scope)
        lastExplicitUnscrobbleAt = lastExplicitUnscrobbleAt.filter { $0.key.scope != scope }
        explicitSnapshots = explicitSnapshots.filter { $0.key.scope != scope }
        lastRemoteChangeAt = lastRemoteChangeAt.filter { $0.key.scope != scope }
        hubInvalidationKeys.removeAll()
        if activeScope == scope { activeScope = nil }
        guard scopeEpoch(scope) == epoch else { return ScopeWipeResult(scope: scope) }
        do {
            return try await store.wipeScope(scope)
        } catch {
            lastError[scope] = PlexRedactor.redact(String(describing: error))
            return ScopeWipeResult(scope: scope)
        }
    }

    public func status(scope: SyncScope) async -> SyncStatusSnapshot {
        let rows = await loadRows(scope: scope)
        var pending = 0, sending = 0, unconfirmed = 0, failed = 0, conflict = 0
        var summaries: [SyncRowSummary] = []
        for row in rows {
            switch row.status {
            case .pending: pending += 1
            case .sending: sending += 1
            case .sentUnconfirmed: unconfirmed += 1
            case .failed: failed += 1
            case .conflict: conflict += 1
            }
            summaries.append(SyncRowSummary(row))
        }
        return SyncStatusSnapshot(
            scope: scope,
            pending: pending,
            sending: sending,
            unconfirmed: unconfirmed,
            failed: failed,
            conflict: conflict,
            lastConfirmedAt: lastConfirmedAt[scope],
            lastError: lastError[scope].map { PlexRedactor.redact($0) },
            connectivity: connectivity[scope] ?? .unknown,
            remoteMode: remoteMode[scope] ?? .polling,
            lastRemoteCheckAt: lastRemoteCheckAt[scope],
            rows: summaries
        )
    }
}
