import Foundation
import Observation
import PlexKit
import PlaybackKit
import SyncKit
import AmbercladStore

/// App-facing projection of the durable sync engine for Playback Diagnostics
/// (never contains URLs, headers, or tokens).
struct SyncDiagnostics: Sendable, Equatable {
    var storeError: String?
    var status: SyncStatusSnapshot?
    var sessionActive = false
    var completionHandled = false
    var scrobbleSent = false
    var lastAck: String?
}

/// Thread-safe registry of the transport installed for each scope. The
/// engine's `transportProvider` closure runs off the main actor, so this is
/// the narrow Sendable bridge to the transport `AppState` built for the
/// active connection.
private final class SyncTransportRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [SyncScope: PlexSyncTransport] = [:]

    func set(_ transport: PlexSyncTransport?, for scope: SyncScope) {
        lock.lock()
        defer { lock.unlock() }
        if let transport {
            transports[scope] = transport
        } else {
            transports.removeValue(forKey: scope)
        }
    }

    func transport(for scope: SyncScope) -> (any SyncTransport)? {
        lock.lock()
        defer { lock.unlock() }
        return transports[scope]
    }

    func plexTransport(for scope: SyncScope) -> PlexSyncTransport? {
        lock.lock()
        defer { lock.unlock() }
        return transports[scope]
    }

    func lastAck(for scope: SyncScope?) -> String? {
        guard let scope else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return transports[scope]?.telemetry.lastAck
    }
}

/// Owns the durable sync stack for the running app: one `SQLiteSyncStore`
/// (per-install database in the sandbox container), the `SyncEngine` actor,
/// a 1 s `step(now:)` pump, and the per-scope transport registry.
///
/// Wave B Step 6/7: this replaces the Phase-2 in-memory `WatchSyncService`
/// brain with the verified Wave A engine. Playback sessions route through
/// `WatchSyncService` (thin adapter); lifecycle/timer triggers call in here.
/// If the database cannot be opened/migrated (`.corrupt` / `.futureSchema`),
/// the subsystem disables itself and the app stays usable — nothing is moved
/// or deleted automatically (Q14; the Settings reset action lands in Step 13).
@MainActor
@Observable
final class SyncCoordinator {
    /// Compact per-session facts derived from the persisted tracker snapshot
    /// (diagnostics only; the engine owns the tracker).
    struct SessionDiagnostics: Sendable, Equatable {
        var sessionID: UUID?
        var ratingKey: String?
        var completionHandled = false
        var scrobbleSent = false
    }

    // MARK: - Observable state

    /// Latest engine status snapshot for the active scope.
    private(set) var status: SyncStatusSnapshot?
    /// Minimal projection for future Sync Status UI (Step 13).
    let statusModel = SyncStatusModel()
    /// Redacted store failure when the sync subsystem is disabled.
    private(set) var storeError: String?
    /// Scope the engine is currently active for, if any.
    private(set) var activeScope: SyncScope?
    private(set) var sessionDiagnostics = SessionDiagnostics()

    // MARK: - Callbacks (set by AppState)

    /// Fired when engine reconciliation changed watch state for some keys.
    @ObservationIgnored var onWatchStateChanged: (@MainActor () -> Void)?
    /// Fired when the local history log gained/changed entries.
    @ObservationIgnored var onHistoryChanged: (@MainActor () -> Void)?

    // MARK: - Private state

    @ObservationIgnored private let clientIdentifier: String
    @ObservationIgnored private var store: SQLiteSyncStore?
    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private let registry = SyncTransportRegistry()
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var activeSessionID: UUID?
    @ObservationIgnored private var lastSessionID: UUID?
    @ObservationIgnored private var lastHistoryMarker: Int64?
    @ObservationIgnored private var lastActivationReconcileAt: TimeInterval?
    @ObservationIgnored private var lastRequestedScope: SyncScope?
    @ObservationIgnored private var lastStatusSignature: String?
    @ObservationIgnored private var lastLiveExplicitRowIDs: Set<String> = []
    @ObservationIgnored private var hintConnection: RemoteHintConnection?
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    @ObservationIgnored private var hintGeneration = 0

    // MARK: - Init

    init(clientIdentifier: String) {
        self.clientIdentifier = clientIdentifier
        do {
            let url = try StoreLocation.defaultDatabaseURL()
            let store = try SQLiteSyncStore(path: url.path)
            self.store = store
            let registry = self.registry
            let engine = SyncEngine(store: store, transportProvider: { scope in
                registry.transport(for: scope)
            })
            self.engine = engine
            self.setupTask = Task { [weak self] in
                await engine.setOnInvalidate { [weak self] keys in
                    Task { @MainActor [weak self] in
                        self?.handleInvalidation(keys)
                    }
                }
            }
            Log.note("sync: store ready — \(url.lastPathComponent)")
            startPump()
        } catch {
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            self.storeError = message
            statusModel.update(snapshot: nil, storeError: message)
            Log.note("sync: store unavailable — sync disabled (\(message))")
        }
    }

    // MARK: - Lifecycle / triggers

    /// Launch/crash recovery for the active scope, followed by a launch-time
    /// reconcile (immediate poll). Safe to call after every activation.
    func recover() async {
        guard let engine = await ensureReady(), let scope = activeScope else { return }
        let now = Self.now()
        await engine.recover(scope: scope, now: now)
        await engine.reconcile(reason: .launch, now: now)
        await refresh()
        Log.note("sync: recovered scope")
    }

    /// Installs the transport for `scope` and activates it. Re-activating the
    /// same scope with a fresh transport is the reconnect trigger (fresh
    /// immediate reconcile); a new scope gets its first `activateScope`.
    func activate(scope: SyncScope, transport: PlexSyncTransport) async {
        await stopHintStream()
        registry.set(transport, for: scope)
        lastRequestedScope = scope
        guard let engine = await ensureReady() else { return }
        let now = Self.now()
        if let previous = activeScope, previous != scope {
            // Defensive: the caller deactivates first; never leave an old
            // scope live alongside a new one.
            _ = await engine.deactivateScope(flushTimeout: SyncTiming.default.scopeSwitchFlushTimeout,
                                             now: now)
            registry.set(nil, for: previous)
        }
        let sameScope = (activeScope == scope)
        activeScope = scope
        await engine.activateScope(scope, now: now)
        if sameScope {
            await engine.reconcile(reason: .reconnect, now: now)
        }
        // Start the probe-gated SSE hint stream after activation; polling is
        // already the correctness backstop and stays untouched if it fails.
        startHintStream(scope: scope, transport: transport, engine: engine)
        await refresh()
        Log.note("sync: scope activated\(sameScope ? " (reconnect)" : "")")
    }

    /// Freezes the scope's sessions, performs the bounded flush with its
    /// transport, then blocks the scope so no old-scope row is sent later.
    @discardableResult
    func deactivate(scope: SyncScope, timeout: TimeInterval) async -> FlushOutcome {
        guard let engine = await ensureReady() else { return .idle }
        guard let live = activeScope else { return .idle }
        if live != scope {
            Log.note("sync: deactivate scope mismatch — deactivating active scope")
        }
        await stopHintStream()
        let outcome = await engine.deactivateScope(flushTimeout: timeout, now: Self.now())
        registry.set(nil, for: live)
        activeScope = nil
        activeSessionID = nil
        lastRequestedScope = nil
        lastStatusSignature = nil
        lastLiveExplicitRowIDs = []
        await refresh()
        Log.note("sync: scope deactivated — \(Self.describe(outcome))")
        return outcome
    }

    /// App activation trigger: reconcile remote changes, throttled to at
    /// most once per 2 s so focus changes cannot storm the server.
    func handleAppActivation() async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        let now = Self.now()
        if let last = lastActivationReconcileAt, now - last < 2 { return }
        lastActivationReconcileAt = now
        await engine.reconcile(reason: .activation, now: now)
        await refresh()
    }

    /// Engine-driver reconcile entry (activation/reconnect/manual/timer...).
    func reconcile(_ reason: ReconcileReason) async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        await engine.reconcile(reason: reason, now: Self.now())
        await refresh()
    }

    /// Manual refresh trigger (Settings button lands in Step 13).
    func manualRefresh() async {
        await reconcile(.manualRefresh)
    }

    // MARK: - Session routing (called by WatchSyncService)

    func beginSession(scope: SyncScope, sessionID: UUID, ratingKey: String, durationMs: Int,
                      startTimeMs: Int, viewCountAtStart: Int?, policy: WatchPolicy,
                      markers: [PlaybackMarker], historyItem: HistoryItemSnapshot?) async {
        guard let engine = await ensureReady() else { return }
        activeSessionID = sessionID
        lastSessionID = sessionID
        await engine.beginSession(scope: scope, sessionID: sessionID, ratingKey: ratingKey,
                                  durationMs: durationMs, startTimeMs: startTimeMs,
                                  viewCountAtStart: viewCountAtStart, policy: policy,
                                  markers: markers, historyItem: historyItem, now: Self.now())
        await refresh()
    }

    func handle(_ event: PlaybackSyncEvent, sessionID: UUID) async {
        guard let engine = await ensureReady() else { return }
        await engine.handle(event, sessionID: sessionID, now: Self.now())
    }

    func endSession(sessionID: UUID, timeMs: Int) async {
        guard let engine = await ensureReady() else { return }
        await engine.endSession(sessionID: sessionID, timeMs: max(0, timeMs), now: Self.now())
        if activeSessionID == sessionID { activeSessionID = nil }
        await refresh()
    }

    // MARK: - Explicit intents / history

    /// Explicit mark-watched intent through the durable outbox. Returns
    /// false when sync is unavailable (store disabled or no active scope).
    @discardableResult
    func markWatched(ratingKey: String, snapshot: HistoryItemSnapshot? = nil,
                     scope: SyncScope? = nil) async -> Bool {
        await enqueueExplicit([.markWatched(ratingKey, snapshot: snapshot)], scope: scope)
    }

    /// Explicit mark-unwatched intent through the durable outbox.
    @discardableResult
    func markUnWatched(ratingKey: String, snapshot: HistoryItemSnapshot? = nil,
                       scope: SyncScope? = nil) async -> Bool {
        await enqueueExplicit([.markUnwatched(ratingKey, snapshot: snapshot)], scope: scope)
    }

    /// Enqueues one or more explicit intents (single or bulk leaf expansion)
    /// in one engine call. Each leaf becomes its own explicit outbox row.
    @discardableResult
    func enqueueExplicit(_ intents: [WatchIntent], scope requestedScope: SyncScope? = nil) async -> Bool {
        guard let engine = await ensureReady(), !intents.isEmpty,
              let scope = requestedScope ?? activeScope, activeScope == scope else { return false }
        await engine.enqueueExplicit(intents, scope: scope, now: Self.now())
        // The engine also fences this call by scope epoch. Do not report a
        // successful enqueue if the active scope changed while it was suspended.
        guard activeScope == scope else { return false }
        await refresh()
        return true
    }

    /// Local-only history rows (newest first), merged with server-confirmed
    /// completions synthesized from the mirror's last-viewed stamp. Clearing
    /// writes tombstones and never touches Plex watch state.
    func historyItems() async -> [HistoryEntry] {
        guard let engine = await ensureReady(), let scope = activeScope else { return [] }
        let local = await engine.history(scope: scope)
        let mirrors = await engine.mirrorOverrides(scope: scope)
        let server: [HistoryEntry] = mirrors.values.compactMap { mirror in
            guard (mirror.serverPlayCount ?? 0) > 0 || mirror.serverWatched == true,
                  let at = mirror.serverLastViewedAt else { return nil }
            return HistoryEntry(scope: scope, ratingKey: mirror.ratingKey,
                                mediaType: mirror.mediaType, title: mirror.title,
                                seriesTitle: mirror.seriesTitle, episodeCode: mirror.episodeCode,
                                artworkKey: mirror.artworkKey, positionMs: nil,
                                durationMs: mirror.durationMs > 0 ? mirror.durationMs : nil,
                                event: .completed, occurredAt: at)
        }
        return HistoryMerger.merge(local: local, server: server)
    }

    func clearLocalHistory() async {
        guard let engine = await ensureReady(), let scope = activeScope else { return }
        await engine.clearHistory(scope: scope, now: Self.now())
        onHistoryChanged?()
        await refresh()
    }

    /// Tombstones one local history row (`local_history.id`). Never touches
    /// Plex watch state and never creates an outbox row.
    func deleteHistoryEntry(id: Int64) async {
        guard let engine = await ensureReady(), let scope = activeScope, id > 0 else { return }
        await engine.deleteHistory(scope: scope, id: id, now: Self.now())
        onHistoryChanged?()
        await refresh()
    }

    // MARK: - Row retry / discard (Sync Status card)

    /// Re-admits one failed/conflict row and reconciles it before resend.
    func retry(rowID: String) async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        await engine.retry(rowID: rowID, now: Self.now())
        await refresh()
    }

    /// Discards one failed/conflict row (never touches Plex watch state).
    func discard(rowID: String) async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        await engine.discard(rowID: rowID, now: Self.now())
        await refresh()
    }

    /// Retries every currently failed/conflict row in the active scope.
    func retryAllFailedRows() async {
        guard let engine = await ensureReady(), let scope = activeScope else { return }
        let rows = await engine.rows(scope: scope)
            .filter { $0.status == .failed || $0.status == .conflict }
        for row in rows {
            await engine.retry(rowID: row.rowID, now: Self.now())
        }
        await refresh()
    }

    /// Mirror overrides for the active scope (read-path consumer is Wave B
    /// Step 8; AppState already caches them at watch-state refresh points).
    func mirrorOverrides() async -> [String: WatchStateRow] {
        guard let engine = await ensureReady(), let scope = activeScope else { return [:] }
        return await engine.mirrorOverrides(scope: scope)
    }

    // MARK: - Termination / power

    /// Persists the playhead and final `stopped` row for active engine
    /// sessions. Returns true when durable work remains to flush.
    @discardableResult
    func prepareForTermination() async -> Bool {
        guard let engine = await ensureReady(), activeScope != nil else { return false }
        let hasWork = await engine.prepareForTermination(now: Self.now())
        await refresh()
        return hasWork
    }

    /// Bounded pre-quit flush; true when everything due was flushed.
    func flushForTermination(timeout: TimeInterval) async -> Bool {
        guard let engine = await ensureReady(), activeScope != nil else { return true }
        let flushed = await engine.flushForTermination(timeout: timeout, now: Self.now())
        await refresh()
        return flushed
    }

    /// Thin power passthroughs (the sleep/wake lifecycle hooks land in
    /// Step 9; engine-side behavior is already implemented and tested).
    func sleep() async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        // Tear down the hint stream while asleep; reconnect on wake.
        await stopHintStream()
        await engine.sleep(now: Self.now())
        await refresh()
    }

    /// Clears the engine's sleeping state and reconciles remote changes
    /// before the app resumes sending (`.wake` trigger, Step 9).
    func wake() async {
        guard let engine = await ensureReady(), let scope = activeScope else { return }
        let now = Self.now()
        await engine.wake(now: now)
        await engine.reconcile(reason: .wake, now: now)
        // Wake: reconcile first, then reconnect the push hint stream.
        if let transport = registry.plexTransport(for: scope) {
            startHintStream(scope: scope, transport: transport, engine: engine)
        }
        await refresh()
    }

    /// Cheap cached check for the quit delegate's `.terminateNow` fast path:
    /// no active playback session and no live outbox rows to flush.
    var hasLiveWorkForTermination: Bool {
        if activeSessionID != nil { return true }
        guard let status else { return false }
        return status.pending + status.sending + status.unconfirmed > 0
    }

    // MARK: - Sign-out wipe

    /// Deletes ALL locally stored data for `scope` after explicit user
    /// confirmation (PLAN.md §4.2): sessions, outbox rows, mirror rows and
    /// local history. Never touches another scope or Plex watch state.
    @discardableResult
    func wipeScope(_ scope: SyncScope) async -> ScopeWipeResult {
        guard let engine = await ensureReady() else { return ScopeWipeResult(scope: scope) }
        if activeScope == scope {
            await stopHintStream()
        }
        let result = await engine.wipeScope(scope)
        if activeScope == scope {
            registry.set(nil, for: scope)
            activeScope = nil
            activeSessionID = nil
            lastSessionID = nil
            lastHistoryMarker = nil
            lastActivationReconcileAt = nil
            lastRequestedScope = nil
            lastStatusSignature = nil
            lastLiveExplicitRowIDs = []
        }
        Log.note("sync: wiped scope — sessions \(result.sessions), rows \(result.rows), mirror \(result.mirrorRows), history \(result.history)")
        onHistoryChanged?()
        await refresh()
        return result
    }

    // MARK: - Store reset (Q14: user-tapped only, never automatic)

    /// Recreates the SQLite database after the subsystem self-disabled on a
    /// `.corrupt`/`.futureSchema` error: closes the failed handle, DELETES the
    /// database file (and its SQLite sidecars — never moved/renamed), re-runs
    /// v1 migrations, and re-activates + recovers the last requested scope.
    /// Only reachable when the store is actually disabled; ordinary sync data
    /// is never reset by this path without that error state. Plex watch state
    /// on the server is never touched.
    @discardableResult
    func resetStore() async -> Bool {
        guard storeError != nil || engine == nil else { return false }
        await stopHintStream()
        if let old = store { await old.close() }
        store = nil
        engine = nil
        setupTask = nil
        status = nil
        statusModel.update(snapshot: nil, storeError: nil)
        sessionDiagnostics = SessionDiagnostics()
        activeSessionID = nil
        lastSessionID = nil
        lastHistoryMarker = nil
        lastActivationReconcileAt = nil
        lastStatusSignature = nil
        lastLiveExplicitRowIDs = []
        activeScope = nil

        let url: URL
        do {
            url = try StoreLocation.defaultDatabaseURL()
        } catch {
            let message = PlexRedactor.redact(error.localizedDescription)
            storeError = message
            statusModel.update(snapshot: nil, storeError: message)
            return false
        }
        let fileManager = FileManager.default
        // Explicit user-tapped reset: delete the DB file + SQLite sidecars.
        for path in [url.path, url.path + "-wal", url.path + "-shm"] where fileManager.fileExists(atPath: path) {
            do {
                try fileManager.removeItem(atPath: path)
            } catch {
                let message = PlexRedactor.redact("Could not delete the sync database: \(error.localizedDescription)")
                storeError = message
                statusModel.update(snapshot: nil, storeError: message)
                Log.note("sync: database reset failed — \(message)")
                return false
            }
        }
        do {
            let newStore = try SQLiteSyncStore(path: url.path)
            self.store = newStore
            let registry = self.registry
            let newEngine = SyncEngine(store: newStore, transportProvider: { scope in
                registry.transport(for: scope)
            })
            self.engine = newEngine
            self.setupTask = Task { [weak self] in
                await newEngine.setOnInvalidate { [weak self] keys in
                    Task { @MainActor [weak self] in
                        self?.handleInvalidation(keys)
                    }
                }
            }
            self.storeError = nil
            self.statusModel.update(snapshot: nil, storeError: nil)
            Log.note("sync: database reset — recreated v1 database")
            startPump()
            if let scope = lastRequestedScope {
                await setupTask?.value
                let now = Self.now()
                activeScope = scope
                await newEngine.activateScope(scope, now: now)
                await newEngine.recover(scope: scope, now: now)
                await newEngine.reconcile(reason: .launch, now: now)
                Log.note("sync: recovered scope after database reset")
                if let transport = registry.plexTransport(for: scope) {
                    startHintStream(scope: scope, transport: transport, engine: newEngine)
                }
            }
            await refresh()
            return true
        } catch {
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            storeError = message
            statusModel.update(snapshot: nil, storeError: message)
            Log.note("sync: database reset failed — \(message)")
            return false
        }
    }

    // MARK: - Push hint stream (Step 14)

    /// Starts the SSE hint stream for the active scope (probe-gated; SSE
    /// carries session-state hints only — scrobbles/unscrobbles are invisible,
    /// so polling remains the correctness backstop).
    private func startHintStream(scope: SyncScope, transport: PlexSyncTransport, engine: SyncEngine) {
        hintTask?.cancel()
        hintConnection = nil
        hintGeneration &+= 1
        let generation = hintGeneration
        let source = SSEHintSource(client: transport.client, filters: ["playing", "timeline"])
        let connection = RemoteHintConnection(
            source: source,
            configuration: .init(filters: ["playing", "timeline"],
                                 ownClientIdentifier: transport.clientIdentifier),
            onMode: { [weak self] mode in
                await self?.applyRemoteMode(mode, scope: scope, generation: generation)
            },
            onHint: { [weak self] hint in
                await self?.applyRemoteHint(hint, scope: scope, generation: generation)
            }
        )
        hintConnection = connection
        hintTask = Task { await connection.run() }
        Log.note("sync: hint stream starting (filters: playing,timeline)")
    }

    /// Cancels the hint stream and returns the engine to polling mode. Bumps
    /// the generation so a late mode/hint callback from the torn-down stream
    /// is ignored. Polling itself is never paused.
    private func stopHintStream() async {
        hintGeneration &+= 1
        hintTask?.cancel()
        hintTask = nil
        hintConnection = nil
        if let engine, activeScope != nil {
            await engine.setRemoteMode(.polling)
        }
    }

    private func applyRemoteMode(_ mode: SyncRemoteMode, scope: SyncScope, generation: Int) async {
        guard generation == hintGeneration, activeScope == scope, let engine else { return }
        await engine.setRemoteMode(mode)
        await refresh()
    }

    private func applyRemoteHint(_ hint: RemoteHint, scope: SyncScope, generation: Int) async {
        guard generation == hintGeneration, activeScope == scope, let engine else { return }
        await engine.handleRemoteHint(hint, now: Self.now())
    }

    // MARK: - Diagnostics

    func currentDiagnostics() -> SyncDiagnostics {
        SyncDiagnostics(storeError: storeError,
                        status: status,
                        sessionActive: activeSessionID != nil,
                        completionHandled: sessionDiagnostics.completionHandled,
                        scrobbleSent: sessionDiagnostics.scrobbleSent,
                        lastAck: registry.lastAck(for: activeScope))
    }

    // MARK: - Pump / refresh

    private func startPump() {
        pumpTask?.cancel()
        pumpTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pump(now: Self.now())
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func pump(now: TimeInterval) async {
        guard let engine = await ensureReady(), activeScope != nil else { return }
        await engine.step(now: now)
        await refresh()
    }

    private func handleInvalidation(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        Log.note("sync: watch state changed — \(keys.count) key(s) invalidated")
        onWatchStateChanged?()
    }

    private func ensureReady() async -> SyncEngine? {
        await setupTask?.value
        return engine
    }

    private func refresh() async {
        guard let engine = await ensureReady(), let scope = activeScope else {
            status = nil
            statusModel.update(snapshot: nil, storeError: storeError)
            sessionDiagnostics = SessionDiagnostics()
            return
        }
        let snapshot = await engine.status(scope: scope)
        status = snapshot
        statusModel.update(snapshot: snapshot, storeError: storeError)
        logStatusTransition(scope: scope, status: snapshot)

        // An explicit intent leaving the live set (confirmed, conflicted,
        // failed or discarded) can change watch state without a remote
        // invalidation — notify the app to reload mirror overrides/Home.
        let liveExplicit = Set(snapshot.rows.filter { row in
            (row.kind == .scrobble || row.kind == .unscrobble)
                && (row.status == .pending || row.status == .sending
                    || row.status == .sentUnconfirmed)
        }.map(\.rowID))
        if !lastLiveExplicitRowIDs.subtracting(liveExplicit).isEmpty {
            onWatchStateChanged?()
        }
        lastLiveExplicitRowIDs = liveExplicit

        // Session facts from the persisted tracker snapshot (diagnostics).
        let records: [SyncSessionRecord]
        if let store {
            records = (try? await store.loadSessions(scope: scope)) ?? []
        } else {
            records = []
        }
        let record: SyncSessionRecord?
        if let sid = lastSessionID {
            record = records.first { $0.sessionID == sid }
        } else {
            record = records.first { $0.state == .active }
        }
        sessionDiagnostics = SessionDiagnostics(
            sessionID: record?.sessionID,
            ratingKey: record?.ratingKey,
            completionHandled: record?.snapshot.completionHandled ?? false,
            scrobbleSent: record?.snapshot.scrobbleSent ?? false)

        // History change detection for the future History UI.
        let history = await engine.history(scope: scope)
        let marker: Int64 = history.map(\.id).max() ?? 0
        if let last = lastHistoryMarker, marker != last {
            onHistoryChanged?()
        }
        lastHistoryMarker = marker
    }

    /// Logs engine status transitions once (redacted; no URLs/tokens), so
    /// diagnostics record connectivity/issue changes without per-second spam.
    private func logStatusTransition(scope: SyncScope, status: SyncStatusSnapshot) {
        let error = status.lastError.map { PlexRedactor.redact($0) } ?? ""
        let signature = "\(scope.serverID)|\(scope.userID)|\(status.connectivity.rawValue)|\(status.remoteMode.rawValue)|\(status.pending)|\(status.sending)|\(status.unconfirmed)|\(status.failed)|\(status.conflict)|\(error)"
        guard signature != lastStatusSignature else { return }
        lastStatusSignature = signature
        var line = "sync: status \(status.connectivity.rawValue) remote=\(status.remoteMode.rawValue) pending=\(status.pending) sending=\(status.sending) unconfirmed=\(status.unconfirmed) failed=\(status.failed) conflict=\(status.conflict)"
        if let last = status.lastConfirmedAt { line += " lastConfirmedAt=\(last)" }
        if !error.isEmpty { line += " error=\(error)" }
        Log.note(line)
    }

    // MARK: - Helpers

    private static func now() -> TimeInterval { Date().timeIntervalSince1970 }

    private static func describe(_ outcome: FlushOutcome) -> String {
        switch outcome {
        case .idle: return "idle"
        case .flushed: return "flushed"
        case .timedOut(let remaining): return "timed out with \(remaining) row(s) durable"
        }
    }
}
