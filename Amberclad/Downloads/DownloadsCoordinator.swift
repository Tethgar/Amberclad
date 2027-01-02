import AppKit
import Foundation
import Observation
import PlexKit
import DownloadsKit
import AmbercladStore

/// Storage accounting for the Settings downloads card (presentation only).
struct DownloadsStorageSummary: Sendable, Equatable {
    /// Bytes occupied by this scope's records (final files when completed,
    /// `.part` otherwise).
    var usedBytes: Int64
    /// Free capacity of the primary downloads root, when it resolves.
    var availableBytes: Int64?

    init(usedBytes: Int64, availableBytes: Int64?) {
        self.usedBytes = usedBytes
        self.availableBytes = availableBytes
    }

    static let empty = DownloadsStorageSummary(usedBytes: 0, availableBytes: nil)
}

/// Narrow Sendable bridge from the engine's off-main `resolve`/`artwork`
/// closures to the main-actor app session — the same idiom as
/// `SyncTransportRegistry`. The weak read under the lock produces a strong
/// local copy, and the caller immediately hops to the main actor where the
/// session is used. Also shared with the `/downloadQueue` adapter
/// (`DownloadQueueAdapter.swift`), whose calls hop the same way.
final class DownloadSessionBridge: @unchecked Sendable {
    private let lock = NSLock()
    private weak var app: AppState?

    func set(_ app: AppState?) {
        lock.lock()
        defer { lock.unlock() }
        self.app = app
    }

    func session() -> AppState? {
        lock.lock()
        defer { lock.unlock() }
        return app
    }
}

/// Owns the downloads stack (Phase 6 PLAN §7 Step 6): one `SQLiteDownloadsStore`
/// (the same database as sync — schema v2 carries the `downloads` and
/// `download_queue_state` tables; WAL + busy timeout make the second
/// connection safe), the `DownloadEngine` actor, the location store
/// (container default or a security-scoped custom folder), and the
/// user-facing preferences.
///
/// The UI feed (`records`, counts, storage summary) is refreshed after every
/// action and activation. If the store cannot be opened/migrated, the
/// subsystem disables itself (`storeError`, redacted) and every method is a
/// safe no-op — the same contract as `SyncCoordinator` (Q14).
@MainActor
@Observable
final class DownloadsCoordinator {
    // MARK: - Observable state (UI feed)

    /// The active scope's records, `updated_at` DESC (store order).
    private(set) var records: [DownloadRecord] = []

    /// Memoized playable-download keys (perf option 4, 2026-12-30): every
    /// grid card and episode row asks `isDownloaded` per item, and the
    /// linear scan was O(cards × records). Invalidated on every `records`
    /// write in `refresh()` (the sole writer).
    @ObservationIgnored private var downloadedKeysCache: Set<String>?
    /// Rows the engine is actively pumping (`.downloading` + `.queued`).
    private(set) var activeCount = 0
    private(set) var failedCount = 0
    /// Bytes occupied by this scope's records + free capacity of the
    /// primary root (Settings storage card).
    private(set) var storageSummary = DownloadsStorageSummary.empty
    /// Redacted store failure when the subsystem self-disabled.
    private(set) var storeError: String?
    /// The scope the UI feed reads (set by `activate` and by the offline-launch
    /// feed; the engine may or may not be active for it).
    private(set) var activeScope: DownloadScope?
    /// The scope the engine is currently activated for, if any — nil while
    /// offline (part resolution needs the server; the feed then reads the
    /// store directly so rows and badges still render).
    @ObservationIgnored private var engineActiveScope: DownloadScope?
    /// Invalidates older activation/sleep/wake/termination transitions when a
    /// newer one starts, including while an engine call is suspended.
    @ObservationIgnored private var transitionGeneration = 0
    @ObservationIgnored private var databaseResetGeneration: Int?

    private func beginTransition() -> Int {
        transitionGeneration &+= 1
        return transitionGeneration
    }

    private func transitionIsCurrent(_ generation: Int, scope: DownloadScope? = nil) -> Bool {
        generation == transitionGeneration && (scope == nil || activeScope == scope)
    }

    /// Where downloads live right now (Settings card reads this).
    var locationState: DownloadLocationStore.LocationState { location.state }

    /// User-facing preferences (persisted; the Settings card writes them).
    var preferences: DownloadPreferences {
        didSet { persistPreferences() }
    }

    // MARK: - Owned subsystems

    @ObservationIgnored let location: DownloadLocationStore
    @ObservationIgnored private weak var app: AppState?
    @ObservationIgnored private var store: SQLiteDownloadsStore?
    @ObservationIgnored private var engine: DownloadEngine?
    @ObservationIgnored private let fileSystem: DownloadFileSystem
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let sessionBridge = DownloadSessionBridge()
    /// The `/downloadQueue` adapter for Compatible-variant downloads
    /// (Phase 6 Step 11), installed into the engine before every activation
    /// (the engine is created after the adapter, and activation can await
    /// store work, so the install rides with `activate`).
    @ObservationIgnored private let queueClient: PlexDownloadQueueClientAdapter
    /// Rows `.downloading` at sleep time — the wake resumes exactly these
    /// (a user-paused row must never be auto-started).
    @ObservationIgnored private var interruptedAtSleep: Set<String> = []

    private static let preferencesKey = "amberclad.downloads.preferences"

    // MARK: - Init

    init(app: AppState) {
        self.app = app
        let locationStore = DownloadLocationStore(defaults: defaults)
        self.location = locationStore
        self.fileSystem = DefaultDownloadFileSystem()
        self.preferences = Self.decodePreferences(
            from: defaults.data(forKey: Self.preferencesKey) ?? Data())
        sessionBridge.set(app)
        // The Compatible-variant queue adapter is created once and installed
        // into the engine before each activation (see `activate`/`systemDidWake`).
        queueClient = PlexDownloadQueueClientAdapter(bridge: sessionBridge)
        do {
            let databaseURL = try StoreLocation.defaultDatabaseURL()
            let downloadsStore = try SQLiteDownloadsStore(path: databaseURL.path)
            self.store = downloadsStore
            self.engine = makeEngine(store: downloadsStore)
            Log.note("downloads: store ready — \(databaseURL.lastPathComponent)")
        } catch {
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            storeError = message
            Log.note("downloads: subsystem disabled — \(message)")
        }
    }

    private func makeEngine(store: SQLiteDownloadsStore) -> DownloadEngine {
        let locationStore = location
        return DownloadEngine(
            store: store,
            transport: URLSessionDownloadTransport(),
            fileSystem: fileSystem,
            rootProvider: { kind in locationStore.resolveRoot(kind: kind) },
            resolve: Self.makeResolveClosure(bridge: sessionBridge),
            artwork: Self.makeArtworkClosure(bridge: sessionBridge))
    }

    /// Closes every downloads connection before a shared-database reset. The
    /// engine is deactivated first so no transfer can write through a closed
    /// store after the file has been deleted.
    func closeForDatabaseReset() async {
        let generation = beginTransition()
        databaseResetGeneration = generation
        let oldEngine = engine
        let oldStore = store
        // Invalidate and detach synchronously before the first await. A newer
        // transition can then install its own stack without this close clearing it.
        engine = nil
        store = nil
        engineActiveScope = nil
        activeScope = nil
        records = []
        downloadedKeysCache = nil
        activeCount = 0
        failedCount = 0
        storageSummary = .empty
        interruptedAtSleep = []
        await oldEngine?.deactivate()
        await oldStore?.close()
    }

    /// Reopens the downloads store/engine after the shared file has been
    /// recreated. Returns false and leaves a redacted error if rewiring fails.
    func reopenStoreAfterReset() async -> Bool {
        guard databaseResetGeneration != nil else { return false }
        // A newer transition may have installed a live stack while the reset
        // awaited file I/O. Never clobber it; only recreate missing handles.
        if store != nil && engine != nil {
            databaseResetGeneration = nil
            return true
        }
        await engine?.deactivate()
        await store?.close()
        engine = nil
        store = nil
        engineActiveScope = nil
        do {
            let databaseURL = try StoreLocation.defaultDatabaseURL()
            let downloadsStore = try SQLiteDownloadsStore(path: databaseURL.path)
            store = downloadsStore
            engine = makeEngine(store: downloadsStore)
            databaseResetGeneration = nil
            storeError = nil
            return true
        } catch {
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            storeError = message
            Log.note("downloads: store reopen after reset failed — \(message)")
            return false
        }
    }

    /// The engine's resolve closure: re-resolves the part from live metadata
    /// through the app session on every start/resume (the stored part key is
    /// diagnostics only; the bearer rides in headers, never the URL).
    private static func makeResolveClosure(bridge: DownloadSessionBridge)
        -> @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource {
        { request in
            guard let session = bridge.session() else {
                throw DownloadError.storeFailure("downloads: no active app session")
            }
            return try await session.resolveDownloadSource(for: request)
        }
    }

    /// The engine's artwork closure: captured poster/backdrop bytes come
    /// through the app's token-header image loader (memory cache only).
    private static func makeArtworkClosure(bridge: DownloadSessionBridge)
        -> @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? {
        { request in
            guard let session = bridge.session(),
                  let path = request.sourceKey, !path.isEmpty else { return nil }
            return await session.artworkData(path: path).map { ArtworkBytes(data: $0) }
        }
    }

    private func persistPreferences() {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: Self.preferencesKey)
    }

    private static func decodePreferences(from data: Data) -> DownloadPreferences {
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(DownloadPreferences.self, from: data) else {
            return DownloadPreferences()
        }
        return decoded
    }

    // MARK: - Refresh (UI feed)

    /// Re-reads the download records and recomputes the derived UI state.
    /// Feed source: the engine when it is active for the scope (it owns
    /// transitions); the store directly otherwise — an offline launch keeps
    /// the engine inactive but the rows must still render. Views poll this
    /// while the Downloads page is visible (the engine has no progress
    /// stream yet).
    func refresh(generation: Int? = nil) async {
        guard generation == nil || generation == transitionGeneration else { return }
        guard let scope = activeScope else {
            records = []
            downloadedKeysCache = nil
            activeCount = 0
            failedCount = 0
            storageSummary = .empty
            return
        }
        let fetched: [DownloadRecord]
        if engineActiveScope == scope, let engine {
            fetched = (try? await engine.records()) ?? []
        } else if let store {
            fetched = (try? await store.records(scope: scope)) ?? []
        } else {
            fetched = []
        }
        guard generation == nil || generation == transitionGeneration,
              activeScope == scope else { return }
        records = fetched
        downloadedKeysCache = nil
        activeCount = fetched.count { $0.status == .downloading || $0.status == .queued }
        failedCount = fetched.count { $0.status == .failed }
        storageSummary = computeStorageSummary(for: fetched)
    }

    /// Store-direct record lookup for playback resolution (Phase 6 Step 8):
    /// works with the engine inactive (offline launch), where the live feed
    /// would be empty. Falls back to the refreshed cache.
    func storeRecord(id: String) async -> DownloadRecord? {
        guard let store, let scope = activeScope else { return record(id: id) }
        return (try? await store.record(id: id, scope: scope)) ?? record(id: id)
    }

    private func computeStorageSummary(for records: [DownloadRecord]) -> DownloadsStorageSummary {
        // Primary root: the most recent record's root (one number for "where
        // downloads live"); the container default when the scope is empty.
        let kind = records.first?.rootKind ?? .container
        guard let root = location.resolveRoot(kind: kind) else { return .empty }
        var used: Int64 = 0
        for record in records {
            let recordRoot = location.resolveRoot(kind: record.rootKind) ?? root
            if record.status == .completed, let relative = record.relativePath {
                used += fileSystem.size(at: DownloadPaths.resolve(recordRoot, relativePath: relative)) ?? 0
            } else if let temp = record.tempRelativePath {
                used += fileSystem.size(at: DownloadPaths.resolve(recordRoot, relativePath: temp)) ?? 0
            }
        }
        return DownloadsStorageSummary(usedBytes: used, availableBytes: fileSystem.freeCapacity(at: root))
    }

    // MARK: - User actions

    /// Queues one item version/part/variant. The engine builds the immutable
    /// snapshot, rejects duplicates and pre-checks disk space.
    func enqueue(item: PlexMetadata, variant: DownloadVariant, mediaIndex: Int = 0,
                 partIndex: Int = 0,
                 policy: DownloadWatchPolicy = DownloadWatchPolicy()) async throws -> DownloadRecord {
        guard let engine else {
            throw DownloadError.storeFailure("downloads subsystem unavailable")
        }
        // `.compatible` has its own engine entry point (queue-client
        // dependent, DV P5 pre-block); `.original` uses the plain Range
        // path. The UI only offers Compatible when the preference is ON
        // (default OFF, live-probe gated) — the engine itself never
        // downgrades a compatible request to original bytes.
        let record = variant == .compatible
            ? try await engine.enqueueCompatible(item: item, mediaIndex: mediaIndex,
                                                 partIndex: partIndex,
                                                 serverName: app?.activeServer?.name,
                                                 policy: policy)
            : try await engine.enqueue(item: item, mediaIndex: mediaIndex,
                                       partIndex: partIndex, variant: variant,
                                       serverName: app?.activeServer?.name,
                                       policy: policy)
        await refresh()
        return record
    }

    /// Removes every download of one library item (item-surface "Remove
    /// Download"): completed rows delete file + row, in-flight rows cancel
    /// (partial file removed, queue item DELETEd). Reads the observable
    /// feed, so it only ever touches the active scope's rows.
    func removeDownloaded(ratingKey: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        let rows = records.filter { $0.ratingKey == ratingKey }
        for record in rows {
            if record.status == .completed {
                try await engine.delete(id: record.id)
            } else {
                try await engine.cancel(id: record.id)
            }
        }
        await refresh()
    }

    func pause(id: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.pause(id: id)
        await refresh()
    }

    func resume(id: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.resume(id: id)
        await refresh()
    }

    func retry(id: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.retry(id: id)
        await refresh()
    }

    func cancel(id: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.cancel(id: id)
        await refresh()
    }

    func delete(id: String) async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.delete(id: id)
        await refresh()
    }

    /// Removes every completed download in the active scope (files + rows).
    func clearFinished() async throws {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        try await engine.clearFinished()
        await refresh()
    }

    /// Re-points the engine's default root after a Settings folder change or
    /// reset. Existing rows keep their recorded `rootKind`; only new
    /// enqueues follow the new default.
    func updateLocation() async {
        guard let engine else { return }
        await engine.setDefaultRootKind(location.hasCustomBookmark ? .custom : .container)
        await refresh()
    }

    /// On-demand integrity check of a completed download.
    func verify(id: String) async throws -> DownloadVerification {
        guard let engine else { throw DownloadError.storeFailure("downloads subsystem unavailable") }
        let result = try await engine.verify(id: id)
        await refresh()
        return result
    }

    /// Reveals a completed download's folder in Finder.
    func reveal(id: String) {
        guard let record = record(id: id), let url = playableURL(for: record) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Queries (synchronous UI feed)

    /// One record by id within the refreshed cache.
    func record(id: String) -> DownloadRecord? {
        records.first { $0.id == id }
    }

    /// The record's current state, for action-menu gating.
    func state(for id: String) -> DownloadStatus? {
        record(id: id)?.status
    }

    /// Live transfer progress for one row: the `.part` length on disk (the
    /// resume truth) against the expected total. Nil when the file is gone
    /// or the root does not resolve.
    func progress(for record: DownloadRecord) -> DownloadProgress? {
        guard let temp = record.tempRelativePath,
              let root = location.resolveRoot(kind: record.rootKind) else { return nil }
        let url = DownloadPaths.resolve(root, relativePath: temp)
        guard fileSystem.exists(at: url) else { return nil }
        return DownloadProgress(receivedBytes: fileSystem.size(at: url) ?? 0,
                                totalBytes: record.partSize)
    }

    /// True when this item has a completed, playable download right now.
    /// Set-backed via the memoized key set (perf option 4) — O(1) per card.
    func isDownloaded(ratingKey: String) -> Bool {
        downloadedRatingKeys().contains(ratingKey)
    }

    /// Rating keys with at least one playable download (badge feed),
    /// memoized until the next `refresh()`.
    func downloadedRatingKeys() -> Set<String> {
        // Touching the observable `records` on every call keeps SwiftUI's
        // Observation dependency alive when the memo hits (verifier Major,
        // 2026-12-30): a warm-cache body evaluation that never read
        // `records` would leave badge/filter views unsubscribed from later
        // refreshes. The read is a copy-on-write retain — no scan.
        _ = records
        if let downloadedKeysCache { return downloadedKeysCache }
        let keys = Set(records.filter { $0.isPlayable }.map(\.ratingKey))
        downloadedKeysCache = keys
        return keys
    }

    /// All records of one library section (offline Library feed).
    func sectionItems(sectionID: Int) -> [DownloadRecord] {
        records.filter { $0.librarySectionID == sectionID }
    }

    /// The snapshot item of the most recent playable record for a key
    /// (offline Detail fallback; nil when nothing is downloaded).
    func snapshotItem(ratingKey: String) -> PlexMetadata? {
        records.first { $0.ratingKey == ratingKey && $0.isPlayable }?.snapshot.item
    }

    /// The on-disk file for a playable record, or nil (missing file /
    /// unresolvable root / not playable).
    func playableURL(for record: DownloadRecord) -> URL? {
        guard record.isPlayable, let relative = record.relativePath,
              let root = location.resolveRoot(kind: record.rootKind) else { return nil }
        let url = DownloadPaths.resolve(root, relativePath: relative)
        guard fileSystem.exists(at: url) else { return nil }
        return url
    }

    /// Captured poster artwork for a record (offline Detail/Library badges).
    func artworkData(for record: DownloadRecord) -> Data? {
        guard let poster = record.artworkPosterPath,
              let root = location.resolveRoot(kind: record.rootKind) else { return nil }
        let url = DownloadPaths.resolve(root, relativePath: poster)
        guard fileSystem.exists(at: url) else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: - Location (Settings card)

    /// Settings: choose a custom downloads folder (security-scoped
    /// bookmark). Returns the chosen URL, or nil when cancelled.
    func chooseLocation() async -> URL? {
        let url = location.pickFolder()
        if let engine { await engine.setDefaultRootKind(location.hasCustomBookmark ? .custom : .container) }
        return url
    }

    /// Settings: reset to the app container default. Existing records keep
    /// their recorded root; only new downloads move.
    func resetLocation() async {
        location.reset()
        if let engine { await engine.setDefaultRootKind(.container) }
    }

    // MARK: - Lifecycle

    /// Activates the engine for a scope, deactivating any previous scope
    /// first (in-flight transfers normalize to `paused`; `.part` offsets
    /// survive for the next activation). Re-activating the *same* scope with
    /// the engine already active is a refresh only — engine activation would
    /// run crash recovery over rows whose transfers are still in flight.
    func activate(scope: DownloadScope) async {
        let generation = beginTransition()
        activeScope = scope
        guard let engine else {
            // Store failure: the feed still reads whatever the store gives.
            await refresh(generation: generation)
            return
        }
        if engineActiveScope == scope {
            await refresh(generation: generation)
            return
        }
        if engineActiveScope != nil {
            // Clear the old ownership before the await. If a newer transition
            // wins while deactivate is suspended, the stale scope must not
            // remain marked as live on the old engine.
            engineActiveScope = nil
            await engine.deactivate()
            guard transitionIsCurrent(generation, scope: scope) else { return }
        }
        guard transitionIsCurrent(generation, scope: scope) else { return }
        await engine.setDefaultRootKind(location.hasCustomBookmark ? .custom : .container)
        guard transitionIsCurrent(generation, scope: scope) else { return }
        // Install the /downloadQueue adapter before the engine pumps (Step
        // 11): the UI gates enqueueing on the Compatible preference (default
        // OFF); the engine never falls back to original bytes when the queue
        // is unavailable.
        await engine.setCompatibleQueueClient(queueClient)
        guard transitionIsCurrent(generation, scope: scope) else { return }
        await engine.activate(scope: scope, preferences: preferences)
        guard transitionIsCurrent(generation, scope: scope) else { return }
        engineActiveScope = scope
        await refresh(generation: generation)
        // `autoResumeOnLaunch` off: crash/quit-recovered rows (queued with a
        // resumable `.part`) stay paused until the user resumes them.
        if !preferences.autoResumeOnLaunch, transitionIsCurrent(generation, scope: scope) {
            await pauseRecoveredRecords(generation: generation)
        }
    }

    /// Offline launch (Phase 6/7): prime the UI feed from the store WITHOUT
    /// activating the engine — part resolution needs the server, so queued
    /// rows must not pump while offline. The reconnect path (`activate`)
    /// takes over from here.
    func prepareOfflineFeed(scope: DownloadScope) async {
        let generation = beginTransition()
        activeScope = scope
        await refresh(generation: generation)
    }

    func deactivate() async {
        let generation = beginTransition()
        activeScope = nil
        engineActiveScope = nil
        guard let engine else {
            await refresh(generation: generation)
            return
        }
        await engine.deactivate()
        guard transitionIsCurrent(generation) else { return }
        await refresh(generation: generation)
    }

    /// Rows the engine recovered as `queued` that still hold a resumable
    /// `.part` — paused when auto-resume is off.
    private func pauseRecoveredRecords(generation: Int? = nil) async {
        guard let engine, generation == nil || generation == transitionGeneration else { return }
        let candidates = records.filter { $0.status == .queued && resumablePartExists(for: $0) }
        for record in candidates {
            guard generation == nil || generation == transitionGeneration else { return }
            try? await engine.pause(id: record.id)
            guard generation == nil || generation == transitionGeneration else { return }
        }
        await refresh(generation: generation)
    }

    /// A `.part` that exists and is below the expected total (resumable).
    private func resumablePartExists(for record: DownloadRecord) -> Bool {
        guard let root = location.resolveRoot(kind: record.rootKind),
              let temp = record.tempRelativePath else { return false }
        let partURL = DownloadPaths.resolve(root, relativePath: temp)
        guard fileSystem.exists(at: partURL) else { return false }
        guard let expected = record.partSize else { return true }
        return (fileSystem.size(at: partURL) ?? 0) < expected
    }

    /// System sleep: pause every transfer (tasks cancelled, rows normalized
    /// to `paused`; `.part` offsets survive for the wake).
    func systemWillSleep() async {
        let generation = beginTransition()
        guard let engine else { return }
        interruptedAtSleep = Set(records.filter { $0.status == .downloading }.map(\.id))
        engineActiveScope = nil
        await engine.deactivate()
        guard transitionIsCurrent(generation, scope: activeScope) else { return }
        await refresh(generation: generation)
    }

    /// System wake: re-activate the scope and — when auto-resume is on —
    /// resume exactly the rows that were downloading at sleep time.
    func systemDidWake() async {
        let generation = beginTransition()
        guard let engine, let scope = activeScope else { return }
        // `deactivate` preserves the installed queue client, so this is
        // usually redundant — but an offline launch (`prepareOfflineFeed`)
        // never ran `activate(scope:)`, and wake can be the engine's first
        // activation. The setter is idempotent, so install unconditionally.
        await engine.setCompatibleQueueClient(queueClient)
        guard transitionIsCurrent(generation, scope: scope) else { return }
        await engine.activate(scope: scope, preferences: preferences)
        guard transitionIsCurrent(generation, scope: scope) else { return }
        engineActiveScope = scope
        await refresh(generation: generation)
        guard preferences.autoResumeOnLaunch, transitionIsCurrent(generation, scope: scope) else { return }
        let ids = interruptedAtSleep
        interruptedAtSleep = []
        for id in ids {
            guard transitionIsCurrent(generation, scope: scope) else { return }
            guard let record = record(id: id), record.status == .paused,
                  resumablePartExists(for: record) else { continue }
            try? await engine.resume(id: id)
            guard transitionIsCurrent(generation, scope: scope) else { return }
        }
        await refresh(generation: generation)
    }

    // MARK: - Sign-out wipe

    /// Removes one scope's download rows and files (sign-out path). The
    /// engine-active scope goes through the engine (tasks cancelled first);
    /// any other scope — or the engine-inactive offline state — is wiped
    /// straight from the store. Never throws: a wipe that partially fails
    /// reports what it removed.
    func wipeScope(_ scope: DownloadScope) async -> DownloadWipeResult {
        guard let store else { return DownloadWipeResult(scope: scope, rows: 0) }
        let generation = beginTransition()
        if let engine, engineActiveScope == scope {
            let results = (try? await engine.wipeScope()) ?? []
            guard transitionIsCurrent(generation, scope: scope) else {
                return results.first ?? DownloadWipeResult(scope: scope, rows: 0)
            }
            engineActiveScope = nil
            await refresh(generation: generation)
            return results.first ?? DownloadWipeResult(scope: scope, rows: 0)
        }
        let existing = (try? await store.records(scope: scope)) ?? []
        guard transitionIsCurrent(generation, scope: scope) else {
            return DownloadWipeResult(scope: scope, rows: 0)
        }
        for record in existing {
            removeFiles(for: record)
        }
        let wiped = (try? await store.wipeScope(scope)) ?? DownloadWipeResult(scope: scope, rows: 0)
        guard transitionIsCurrent(generation, scope: scope) else { return wiped }
        await refresh(generation: generation)
        return wiped
    }

    /// Deletes every file a record owns (final, `.part`, artwork) — best
    /// effort; a missing file is not an error.
    private func removeFiles(for record: DownloadRecord) {
        guard let root = location.resolveRoot(kind: record.rootKind) else { return }
        if let relative = record.relativePath {
            try? fileSystem.removeIfExists(at: DownloadPaths.resolve(root, relativePath: relative))
        }
        if let temp = record.tempRelativePath {
            try? fileSystem.removeIfExists(at: DownloadPaths.resolve(root, relativePath: temp))
        }
        if let poster = record.artworkPosterPath {
            try? fileSystem.removeIfExists(at: DownloadPaths.resolve(root, relativePath: poster))
        }
        if let backdrop = record.artworkBackdropPath {
            try? fileSystem.removeIfExists(at: DownloadPaths.resolve(root, relativePath: backdrop))
        }
    }

    // MARK: - Termination

    /// True when downloads need handling at quit (in-flight or queued rows
    /// to normalize). The AppDelegate fast path checks this.
    var hasActiveWork: Bool { activeCount > 0 }

    /// Quit normalisation: cancel in-flight transfers and normalize
    /// `downloading` rows to `paused` (the `.part` survives; the next
    /// launch resumes from the offset).
    func prepareForTermination() async {
        let generation = beginTransition()
        guard let engine else { return }
        engineActiveScope = nil
        await engine.deactivate()
        guard transitionIsCurrent(generation) else { return }
        await refresh(generation: generation)
    }

    // MARK: - Entitlement reconciliation

    /// Upper bound on records reconciled per pass (a throttled slice of the
    /// completed queue, not all of it — PLAN §7 Step 9).
    private static let reconcileBatchLimit = 25

    /// Re-checks completed downloads' server entitlements after a reconnect.
    /// For each completed record — bounded and throttled — sweeps the item and
    /// maps the outcome through `DownloadEngine.mapEntitlementOutcome`, then
    /// annotates the row. Reconciliation **never deletes** a row or a file:
    /// 404 → `.remoteRemoved`, 403/401 → `.restricted`, size/validator drift →
    /// `.sourceChanged`, a match → `.ok`; anything unrecognised leaves the row
    /// untouched. A token expiry or transport failure simply skips the row (the
    /// next reconnect or launch retries it) — we never annotate on a guess.
    func reconcileEntitlements() async {
        guard let app, let engine else { return }
        let completed = ((try? await engine.records()) ?? []).filter { $0.status == .completed }
        guard !completed.isEmpty else { return }
        for record in completed.prefix(Self.reconcileBatchLimit) {
            let outcome: DownloadAvailability
            do {
                let item = try await app.serverRequest { client in
                    try await client.fullItem(ratingKey: record.ratingKey)
                }
                // The metadata response does not expose the part's ETag; the
                // byte size is the drift signal observable here.
                let observed = livePartSize(item, mediaIndex: record.mediaIndex,
                                            partIndex: record.partIndex)
                outcome = DownloadEngine.mapEntitlementOutcome(statusCode: 200,
                                                               expectedSize: record.partSize,
                                                               observedSize: observed,
                                                               etagChanged: false)
            } catch let error as PlexAPIError {
                switch error {
                case .http(let status, _):
                    outcome = DownloadEngine.mapEntitlementOutcome(statusCode: status,
                                                                   expectedSize: nil,
                                                                   observedSize: nil,
                                                                   etagChanged: false)
                default:
                    // tokenExpired / transport / decoding: skip the row; a later
                    // reconnect retries it. Never annotate on a guess.
                    continue
                }
            } catch {
                continue
            }
            guard outcome != .unknown else { continue }
            try? await engine.updateAvailability(id: record.id, availability: outcome)
            // Throttle: give the server room between sweeps.
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        await refresh()
    }

    /// The live byte size of the record's selected part, or nil when the
    /// metadata no longer exposes it (itself a drift signal).
    private func livePartSize(_ item: PlexMetadata, mediaIndex: Int, partIndex: Int) -> Int64? {
        guard let media = item.media else { return nil }
        let version = media.indices.contains(mediaIndex) ? media[mediaIndex] : media.first
        guard let parts = version?.parts else { return nil }
        let part = parts.indices.contains(partIndex) ? parts[partIndex] : parts.first
        return part?.size
    }
}
