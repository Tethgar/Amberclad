import Foundation
import Observation
import PlexKit
import AmbercladStore

/// One watchlist row with its active-server match. The watchlist itself is
/// Plex's account Discover list; `serverRatingKey` is filled by matching the
/// item's `plex://...` GUID against the active server's movie/show library.
struct WatchlistEntry: Identifiable, Hashable, Sendable {
    let item: PlexMetadata
    let availability: PlexWatchlistAvailability

    var id: String { item.ratingKey }
    var serverRatingKey: String? {
        if case .onServer(let ratingKey) = availability { return ratingKey }
        return nil
    }
    var isOnServer: Bool { serverRatingKey != nil }
}

/// Owns the account watchlist feed, per-profile cache, and add/remove
/// mutations. Mirrors `DownloadsCoordinator`'s self-disabling store policy:
/// a store failure turns caching off but never blocks the live watchlist.
@MainActor
@Observable
final class WatchlistCoordinator {
    private(set) var items: [WatchlistEntry] = []
    private(set) var totalCount = 0
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var usingCachedData = false
    private(set) var errorMessage: String?
    private(set) var storeError: String?
    private(set) var watchlistKeys: Set<String> = []

    @ObservationIgnored private weak var app: AppState?
    @ObservationIgnored private var store: SQLiteWatchlistStore?
    /// Persisted server GUID index (schema v4, perf option 2): one library
    /// scan per server per TTL window instead of a rescan every launch.
    @ObservationIgnored private var serverIndexStore: SQLiteServerIndexStore?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var databaseResetGeneration: Int?
    @ObservationIgnored private var activeLoadTask: Task<Void, Never>?
    @ObservationIgnored private var cachedGuidIndex: [String: String]?
    @ObservationIgnored private var cachedGuidIndexServerID: String?
    /// Bumped on every `items` change; the sorted-feed memo key misses
    /// exactly when the feed changes (perf option 5).
    @ObservationIgnored private var itemsRevision = 0
    @ObservationIgnored private var sortMemoKey: SortMemoKey?
    @ObservationIgnored private var sortMemoValue: [WatchlistEntry] = []

    init(app: AppState) {
        self.app = app
        do {
            let databaseURL = try StoreLocation.defaultDatabaseURL()
            store = try SQLiteWatchlistStore(path: databaseURL.path)
            // Perf option 2 tier 2: a persisted-index failure only degrades
            // GUID matching to session-memory caching — the watchlist cache
            // itself stays live (SQLiteConnection closes on deinit).
            serverIndexStore = try? SQLiteServerIndexStore(path: databaseURL.path)
            if serverIndexStore == nil {
                Log.note("watchlist: persisted GUID index unavailable — launch rescans will run")
            }
        } catch {
            storeError = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            Log.note("watchlist: cache disabled — \(storeError ?? "unknown")")
        }
    }

    /// Closes both watchlist-related SQLite connections before a shared
    /// database reset and drops every in-memory cache for the old session.
    func closeForDatabaseReset() async {
        activeLoadTask?.cancel()
        activeLoadTask = nil
        await store?.close()
        await serverIndexStore?.close()
        store = nil
        serverIndexStore = nil
        resetForSessionChange()
        databaseResetGeneration = generation
    }

    /// Reopens the watchlist cache and persisted GUID index after the shared
    /// database has been recreated. Both handles are created before either is
    /// installed; a secondary-index failure closes the first handle rather than
    /// leaving a half-rewired cache.
    func reopenStoreAfterReset() async -> Bool {
        guard databaseResetGeneration != nil else { return false }
        // A newer load/session transition may have changed the generation while
        // the reset awaited. Preserve an already-live stack; recreate only when
        // the reset left missing handles.
        if store != nil && serverIndexStore != nil {
            databaseResetGeneration = nil
            return true
        }
        await store?.close()
        await serverIndexStore?.close()
        store = nil
        serverIndexStore = nil
        do {
            let databaseURL = try StoreLocation.defaultDatabaseURL()
            let newStore = try SQLiteWatchlistStore(path: databaseURL.path)
            let newIndexStore: SQLiteServerIndexStore
            do {
                newIndexStore = try SQLiteServerIndexStore(path: databaseURL.path)
            } catch {
                await newStore.close()
                throw error
            }
            store = newStore
            serverIndexStore = newIndexStore
            databaseResetGeneration = nil
            storeError = nil
            return true
        } catch {
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            storeError = message
            serverIndexStore = nil
            Log.note("watchlist: store reopen after reset failed — \(message)")
            return false
        }
    }

    // MARK: - Query

    func loadIfNeeded() async {
        if !loaded && !loading {
            await load()
        }
    }

    /// Offline launch path: show the per-profile cache immediately without
    /// attempting the network (restoreOfflineSession calls this directly).
    func loadOfflineCache() async {
        guard let app, !loaded, !loading else { return }
        let generation = nextGeneration()
        let userID = app.watchlistScopeUserID
        loading = true
        defer {
            if generation == self.generation { loading = false }
        }
        await applyFailure(message: "You're offline.", userID: userID,
                           generation: generation)
    }

    /// Retries an offline cached list (or a failed empty load) after app
    /// activation/wake so reconnecting leaves cached read-only mode.
    func refreshIfStale() async {
        guard !loading else { return }
        if loaded && usingCachedData {
            await refresh()
        } else if !loaded, errorMessage != nil {
            await refresh()
        }
    }

    func isInWatchlist(_ item: PlexMetadata) -> Bool {
        guard let key = PlexWatchlistClient.discoverKey(for: item) else { return false }
        return watchlistKeys.contains(key)
    }

    /// Cached-mode banner. Gated on `!loading` (perf option 2, 2026-12-30):
    /// the cached-first seed renders while a fresh fetch is still in flight,
    /// and "reconnect to refresh" would be wrong during that window.
    var offlineNotice: String? {
        usingCachedData && !loading
            ? "Showing your cached Watchlist. Reconnect to refresh or change it."
            : nil
    }

    /// Resets in-memory state when the active profile/session or active
    /// server changes. Cached rows stay on disk and are reloaded on demand.
    func resetForSessionChange() {
        generation += 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        items = []
        itemsRevision += 1
        totalCount = 0
        loading = false
        loaded = false
        usingCachedData = false
        errorMessage = nil
        watchlistKeys = []
        cachedGuidIndex = nil
        cachedGuidIndexServerID = nil
    }

    /// Removes cached watchlists for profiles being wiped on sign-out.
    func wipeCaches(userIDs: [String]) async {
        for userID in Set(userIDs) {
            try? await store?.wipe(userID: userID)
        }
    }

    // MARK: - Loading

    func load(force: Bool = false, refreshServerIndex: Bool = false) async {
        guard let app else { return }
        if loading && !force { return }
        if loaded && !force { return }
        let generation = nextGeneration()
        let userID = app.watchlistScopeUserID
        loading = true
        errorMessage = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performLoad(generation: generation,
                                   userID: userID,
                                   force: force,
                                   refreshServerIndex: refreshServerIndex)
        }
        activeLoadTask = task
        await task.value
    }

    func refresh() async {
        await load(force: true, refreshServerIndex: true)
    }

    private func nextGeneration() -> Int {
        generation += 1
        return generation
    }

    private func performLoad(generation requestGeneration: Int, userID: String,
                             force: Bool, refreshServerIndex: Bool) async {
        guard let app else { return }
        defer {
            if requestGeneration == generation { loading = false }
        }
        // Offline launch: show the per-profile cache immediately instead of
        // waiting out the provider timeout. Activation/wake forces a retry.
        if !force, app.isOffline || app.phase != .ready {
            await applyFailure(message: "You're offline.", userID: userID,
                               generation: requestGeneration)
            return
        }
        // Cached-first render (perf option 2, 2026-12-30): seed the grid from
        // the per-profile cache before touching the network, so a 500+ item
        // watchlist paints immediately even online. The fresh fetch replaces
        // the seed below; on failure the seed stays visible (no re-apply
        // flicker). Forced loads (refresh/mutation) skip the seed — the
        // in-memory rows are already newer than the cache.
        let cachedRows = (try? await store?.items(userID: userID)) ?? []
        var seeded = false
        if !force, !cachedRows.isEmpty {
            guard requestGeneration == generation,
                  userID == app.watchlistScopeUserID else { return }
            applyCachedRows(cachedRows)
            seeded = true
        }
        // Cached per-item matches carry forward so rows keep their server
        // availability while a fresh scan resolves (or when none can run).
        var cachedMatchByKey: [String: WatchlistCachedItem] = [:]
        for row in cachedRows where cachedMatchByKey[row.item.ratingKey] == nil {
            cachedMatchByKey[row.item.ratingKey] = row
        }
        guard let token = await app.watchlistAccountToken() else {
            guard requestGeneration == generation else { return }
            if seeded { return }
            await applyFailure(message: "Sign in to load your Watchlist.", userID: userID,
                               generation: requestGeneration)
            return
        }
        do {
            let client = PlexWatchlistClient(identity: app.auth.currentIdentity)
            let raw = try await client.all(token: token)
            let activeServerID = app.activeServer?.id
            let serverIndex: [String: String]?
            if raw.isEmpty {
                serverIndex = nil
            } else {
                serverIndex = await serverGuidIndex(for: app,
                                                    serverID: activeServerID,
                                                    refresh: refreshServerIndex)
            }
            guard requestGeneration == generation,
                  userID == app.watchlistScopeUserID else { return }
            let entries = raw.map { item in
                let cached = cachedMatchByKey[item.ratingKey]
                return makeEntry(item: item,
                                 serverIndex: serverIndex,
                                 activeServerID: activeServerID,
                                 cachedServerID: cached?.serverID,
                                 cachedServerRatingKey: cached?.serverRatingKey)
            }
            apply(entries: entries, offline: false, error: nil)
            let now = Int(Date().timeIntervalSince1970)
            let rows = entries.enumerated().map { index, entry in
                WatchlistCachedItem(
                    userID: userID,
                    item: entry.item,
                    // When no fresh scan resolved, carry the cached row's
                    // server scoping forward (same server only) so cached
                    // availability keeps working; a stale server's cache
                    // degrades to unknown instead of a wrong not-on-server.
                    serverID: serverIndex != nil
                        ? activeServerID
                        : cachedMatchByKey[entry.item.ratingKey]?.serverID
                            .flatMap { $0 == activeServerID ? $0 : nil },
                    serverRatingKey: entry.serverRatingKey,
                    position: index,
                    updatedAt: now)
            }
            try? await store?.replace(userID: userID, items: rows)
        } catch {
            guard requestGeneration == generation,
                  userID == app.watchlistScopeUserID else { return }
            if seeded {
                // The cached-first seed is already on screen; re-applying
                // the failure would only flicker the same rows.
                return
            }
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            await applyFailure(message: message, userID: userID,
                               generation: requestGeneration)
        }
    }

    /// Renders per-profile cache rows with their cached server matches —
    /// shared by the cached-first seed, the offline launch, and the failure
    /// fallback.
    private func applyCachedRows(_ rows: [WatchlistCachedItem]) {
        let activeServerID = app?.activeServer?.id
        let entries = rows.map { row in
            makeEntry(item: row.item, serverIndex: nil,
                      activeServerID: activeServerID,
                      cachedServerID: row.serverID,
                      cachedServerRatingKey: row.serverRatingKey)
        }
        apply(entries: entries, offline: true, error: nil)
    }

    /// A persisted scan stays fresh for this long (perf option 2): relaunch
    /// within a day skips the full library walk entirely.
    private static let guidIndexTTLSeconds = 24 * 60 * 60

    /// Server GUID index in three tiers (perf option 2, 2026-12-30): session
    /// memory → persisted SQLite scan (24 h TTL) → live parallel library
    /// scan. An explicit Refresh (and a server change, which resets the
    /// session tier) bypasses the tiers and persists the fresh scan.
    private func serverGuidIndex(for app: AppState, serverID: String?,
                                 refresh: Bool) async -> [String: String]? {
        guard let serverID else { return nil }
        if !refresh, cachedGuidIndexServerID == serverID, let cachedGuidIndex {
            return cachedGuidIndex
        }
        if !refresh, let indexStore = serverIndexStore,
           let disk = try? await indexStore.index(serverID: serverID,
                                                  maxAgeSeconds: Self.guidIndexTTLSeconds) {
            if app.activeServer?.id == serverID {
                cachedGuidIndex = disk
                cachedGuidIndexServerID = serverID
            }
            return disk
        }
        let fetched = await app.watchlistServerGuidIndex()
        if let fetched {
            try? await serverIndexStore?.replace(
                serverID: serverID, index: fetched,
                fetchedAt: Int(Date().timeIntervalSince1970))
            if app.activeServer?.id == serverID {
                cachedGuidIndex = fetched
                cachedGuidIndexServerID = serverID
            }
            return fetched
        }
        if cachedGuidIndexServerID == serverID { return cachedGuidIndex }
        return nil
    }

    private func makeEntry(item: PlexMetadata, serverIndex: [String: String]?,
                           activeServerID: String?, cachedServerID: String?,
                           cachedServerRatingKey: String?) -> WatchlistEntry {
        let availability = PlexWatchlistClient.availability(
            guid: item.guid,
            serverIndex: serverIndex,
            activeServerID: activeServerID,
            cachedServerID: cachedServerID,
            cachedServerRatingKey: cachedServerRatingKey)
        return WatchlistEntry(item: item, availability: availability)
    }

    private func apply(entries: [WatchlistEntry], offline: Bool, error: String?) {
        items = entries
        itemsRevision += 1
        totalCount = entries.count
        loaded = true
        usingCachedData = offline
        errorMessage = error
        var keys = Set<String>()
        for entry in entries {
            keys.insert(entry.item.ratingKey)
            if let key = PlexWatchlistClient.discoverKey(for: entry.item) {
                keys.insert(key)
            }
        }
        watchlistKeys = keys
    }

    private func applyFailure(message: String, userID: String,
                              generation requestGeneration: Int) async {
        let cached = try? await store?.items(userID: userID)
        guard requestGeneration == generation,
              userID == app?.watchlistScopeUserID else { return }
        if let cached, !cached.isEmpty {
            applyCachedRows(cached)
            return
        }
        apply(entries: [], offline: false, error: message)
        loaded = false
    }

    /// Client-side sort over the fully loaded watchlist via the shared pure
    /// PlexKit sort helper, memoized outside the view body (perf option 5,
    /// 2026-12-30): the grid-size slider re-evaluates the body continuously,
    /// so a 500+ entry sort must not run per tick. The memo misses exactly
    /// when `items` changes (`itemsRevision` bumps on apply, removal and
    /// rollback — only the data owner can invalidate exactly).
    func sortedEntries(by sort: PlexWatchlistSort, ascending: Bool) -> [WatchlistEntry] {
        let key = SortMemoKey(sort: sort, ascending: ascending, revision: itemsRevision)
        if sortMemoKey == key {
            return sortMemoValue
        }
        let entries = items
        let sortedKeys = PlexWatchlistSort.sorted(entries.map(\.item), by: sort,
                                                  ascending: ascending).map(\.ratingKey)
        var order: [String: Int] = [:]
        for (index, ratingKey) in sortedKeys.enumerated() where order[ratingKey] == nil {
            order[ratingKey] = index
        }
        let sorted = entries.enumerated().sorted { lhs, rhs in
            let left = order[lhs.element.item.ratingKey] ?? lhs.offset
            let right = order[rhs.element.item.ratingKey] ?? rhs.offset
            if left == right { return lhs.offset < rhs.offset }
            return left < right
        }.map(\.element)
        sortMemoKey = key
        sortMemoValue = sorted
        return sorted
    }

    /// Memo key for the sorted feed (perf option 5).
    private struct SortMemoKey: Hashable {
        var sort: PlexWatchlistSort
        var ascending: Bool
        var revision: Int
    }

    // MARK: - Mutations

    private struct MutationContext {
        let token: String
        let userID: String
        let serverID: String?
        let generation: Int
    }

    /// Ensures the list is loaded and writable, retrying a cached offline
    /// list first so a reconnect lets Detail/context-menu actions succeed.
    private func prepareMutation() async -> MutationContext? {
        guard let app else { return nil }
        if !loaded {
            await loadIfNeeded()
        }
        if usingCachedData {
            await refresh()
        }
        if usingCachedData || app.isOffline {
            app.showToast("Watchlist is read-only while offline.", style: .info)
            return nil
        }
        guard loaded else {
            app.showToast(errorMessage ?? "Watchlist is unavailable while offline.",
                          style: .info)
            return nil
        }
        guard let token = await app.watchlistAccountToken() else {
            app.showToast("Sign in to change your Watchlist.", style: .error)
            return nil
        }
        return MutationContext(token: token,
                               userID: app.watchlistScopeUserID,
                               serverID: app.activeServer?.id,
                               generation: generation)
    }

    private func contextStillCurrent(_ context: MutationContext) -> Bool {
        guard let app else { return false }
        return generation == context.generation
            && app.watchlistScopeUserID == context.userID
            && app.activeServer?.id == context.serverID
    }

    /// Toggles an item on the account watchlist. Returns the new membership
    /// when the server accepted the mutation, `nil` on failure/offline.
    @discardableResult
    func toggle(item: PlexMetadata) async -> Bool? {
        guard let app else { return nil }
        guard let key = PlexWatchlistClient.discoverKey(for: item) else {
            app.showToast("This item can't be added to the Watchlist (missing Plex GUID).", style: .error)
            return nil
        }
        return await mutate(key: key, item: item, explicitAdd: nil)
    }

    /// Removes a watchlist row from the Watchlist page (works even when the
    /// provider row has no `plex://` guid; the ratingKey is the Discover key).
    @discardableResult
    func remove(entry: WatchlistEntry) async -> Bool? {
        await mutate(key: entry.item.ratingKey, item: entry.item, explicitAdd: false)
    }

    private func mutate(key: String, item: PlexMetadata?, explicitAdd: Bool?) async -> Bool? {
        guard let app, let context = await prepareMutation() else { return nil }
        let adding = explicitAdd ?? !watchlistKeys.contains(key)
        let previousKeys = watchlistKeys
        let previousItems = items
        let previousTotal = totalCount
        if adding {
            watchlistKeys.insert(key)
        } else {
            watchlistKeys.remove(key)
            items.removeAll { entry in
                entry.item.ratingKey == key
                    || (item?.guid != nil && entry.item.guid == item?.guid)
            }
            itemsRevision += 1
            totalCount = items.count
        }
        let client = PlexWatchlistClient(identity: app.auth.currentIdentity)
        do {
            if adding {
                try await client.add(token: context.token, ratingKey: key)
            } else {
                try await client.remove(token: context.token, ratingKey: key)
                try? await store?.remove(userID: context.userID, ratingKey: key)
            }
            guard contextStillCurrent(context) else { return adding }
            app.showToast(adding ? "Added to Watchlist." : "Removed from Watchlist.", style: .success)
            // Refresh from the provider so ordering/metadata match Discover.
            await load(force: true)
            return adding
        } catch {
            guard contextStillCurrent(context) else { return nil }
            watchlistKeys = previousKeys
            items = previousItems
            itemsRevision += 1
            totalCount = previousTotal
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            app.showToast(message, style: .error)
            return nil
        }
    }
}
