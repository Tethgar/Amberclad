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
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var activeLoadTask: Task<Void, Never>?
    @ObservationIgnored private var cachedGuidIndex: [String: String]?
    @ObservationIgnored private var cachedGuidIndexServerID: String?

    init(app: AppState) {
        self.app = app
        do {
            let databaseURL = try StoreLocation.defaultDatabaseURL()
            store = try SQLiteWatchlistStore(path: databaseURL.path)
        } catch {
            storeError = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            Log.note("watchlist: cache disabled — \(storeError ?? "unknown")")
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

    var offlineNotice: String? {
        usingCachedData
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
        guard let token = await app.watchlistAccountToken() else {
            guard requestGeneration == generation else { return }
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
                makeEntry(item: item,
                          serverIndex: serverIndex,
                          activeServerID: activeServerID,
                          cachedServerID: nil,
                          cachedServerRatingKey: nil)
            }
            apply(entries: entries, offline: false, error: nil)
            let now = Int(Date().timeIntervalSince1970)
            let rows = entries.enumerated().map { index, entry in
                WatchlistCachedItem(
                    userID: userID,
                    item: entry.item,
                    serverID: serverIndex != nil ? activeServerID : nil,
                    serverRatingKey: entry.serverRatingKey,
                    position: index,
                    updatedAt: now)
            }
            try? await store?.replace(userID: userID, items: rows)
        } catch {
            guard requestGeneration == generation,
                  userID == app.watchlistScopeUserID else { return }
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            await applyFailure(message: message, userID: userID,
                               generation: requestGeneration)
        }
    }

    /// Session-cached server GUID index (one library scan per server session;
    /// explicit Refresh and server changes force a fresh scan).
    private func serverGuidIndex(for app: AppState, serverID: String?,
                                 refresh: Bool) async -> [String: String]? {
        guard let serverID else { return nil }
        if !refresh, cachedGuidIndexServerID == serverID, let cachedGuidIndex {
            return cachedGuidIndex
        }
        let fetched = await app.watchlistServerGuidIndex()
        if let fetched {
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
            let activeServerID = app?.activeServer?.id
            let entries = cached.map { row in
                makeEntry(item: row.item, serverIndex: nil,
                          activeServerID: activeServerID,
                          cachedServerID: row.serverID,
                          cachedServerRatingKey: row.serverRatingKey)
            }
            apply(entries: entries, offline: true, error: nil)
            return
        }
        apply(entries: [], offline: false, error: message)
        loaded = false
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
            totalCount = previousTotal
            let message = PlexRedactor.redact(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            app.showToast(message, style: .error)
            return nil
        }
    }
}
