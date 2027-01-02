import AppKit
import SwiftUI
import Observation
import PlexKit
import PlaybackKit
import SyncKit
import DownloadsKit

/// Single source of truth for the app session: sign-in phase, active server,
/// library structure, navigation route stack, appearance settings, and toasts
/// (PLAN.md §2.2 route model, §3.1 module map).
@MainActor
@Observable
final class AppState {
    // MARK: - Session phase

    enum Phase: Equatable {
        case signedOut
        /// Launch-time attempt to restore a Keychain account token.
        case restoring
        /// PIN created; waiting for the user to authorize in the browser.
        case awaitingAuthorization
        case choosingServer
        /// A remembered PIN-protected Plex Home profile is waiting for its PIN.
        case unlockingProfile(PlexHomeUser)
        case ready
        /// Connection/library loading failed terminally; UI offers retry.
        case failed(String)
    }

    private(set) var phase: Phase = .signedOut
    /// Active profile's account (the signed-in admin initially, then the
    /// selected Plex Home profile).
    var account: PlexAccount?
    /// The original signed-in admin account, kept so switching back to the
    /// admin profile can reuse the account JWT for resource discovery.
    private(set) var adminAccount: PlexAccount?
    /// The active Plex Home profile row id (`homeUsers`), for the switcher's
    /// current-profile check and relaunch restore.
    private(set) var activeProfileID: String?
    /// Profile currently being switched to (drives the switcher spinner).
    private(set) var switchingProfileID: String?
    /// Account token of a switched managed profile (memory only; admin uses
    /// the Keychain account JWT). Needed to re-run resource discovery.
    @ObservationIgnored private var activeProfileToken: String?
    /// Profile awaiting a launch-time PIN after a remembered protected profile.
    private(set) var pendingProfileUnlock: PlexHomeUser?
    /// Bumped whenever a session reset/sign-out or unlock cancel starts so an
    /// in-flight profile switch/unlock cannot mutate a replaced session.
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    private static let activeProfileDefaultsKey = "amberclad.activeProfileID"
    /// Every server id seen during this signed-in account's session (across
    /// Plex Home profiles) so a confirmed sign-out wipes their scoped data
    /// even if the active profile later narrows the server list.
    @ObservationIgnored private var knownServerIDs = Set<String>()
    private(set) var servers: [PlexServer] = [] {
        didSet { knownServerIDs.formUnion(servers.map(\.id)) }
    }
    var activeServer: PlexServer?
    /// Base URL of the connection last successfully answered. `serverRequest`
    /// updates it on every success so failover winners are remembered and
    /// artwork follows the working candidate instead of always the first one
    /// (verifier finding M8).
    private(set) var activeBaseURL: URL?
    /// Plex Home profiles for the signed-in account (switcher list; fetched
    /// with the account JWT so it stays valid while a managed profile is active).
    private(set) var homeUsers: [PlexHomeUser] = []
    private(set) var sections: [PlexSection] = []
    var signInError: String?
    /// Runtime server-list refresh failure (Settings Servers card, gap
    /// increment #4). Never fatal — the last known list stays on screen.
    var serverListError: String?

    let auth = PlexAuth(productVersion: AppState.productVersion)
    /// Sparkle auto-update wrapper (Settings Updates card + app menu).
    let updater = AppUpdater()

    static var productVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    }

    static var productBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    // MARK: - Navigation (custom route stack; no tabs — PLAN.md §2.2)

    enum Route: Hashable {
        case home
        case watchlist
        case library(sectionID: Int)
        case search
        case activity
        case downloads
        case settings
        case item(ratingKey: String)
        case person(tagKey: String, name: String)
        case player(PlaybackLaunch)
    }

    /// Player route is on top: the shell hides the sidebar and renders the
    /// full-window player (Phase 2 has no mini player; Back stops playback).
    var isPlayerOnTop: Bool {
        if case .player = currentRoute { return true }
        return false
    }

    /// Bumped whenever playback may have changed server watch state, so
    /// watches re-read metadata (DetailView, Home) and watched/progress
    /// badges reflect the result.
    private(set) var watchStateRevision = 0

    /// Unified playback coordinator (owns the single `PlaybackHost`).
    @ObservationIgnored private(set) var playback: PlaybackCoordinator!

    /// Window-level presentation of the single persistent player surface
    /// (Phase 5): owns the presentation phase machine for the stage overlay.
    /// Its transition logging goes to the coordinator (diagnostics only).
    @ObservationIgnored let presentation: PlayerPresentationController

    /// Shared chrome auto-hide activity source (Step 9): one clock/state for
    /// inline and full-screen-stage chrome.
    @ObservationIgnored let chromeActivity = PlayerChromeActivity()

    /// Dynamic Theater window edge (Phase 5 Step 16, P1 optional; preference
    /// `dynamicTheaterEnabled` defaults off). Owns the window frame, the
    /// pinned inline height and a 30 Hz timer only while armed or mid-move;
    /// completely inert while the flag is off and the window is expanded.
    @ObservationIgnored let dynamicTheater: DynamicTheaterWindowController

    /// Player presentation preferences (Step 9: chrome auto-hide delay;
    /// Step 11: skip intro/credits policies). Persisted as tolerant JSON;
    /// defaults apply when absent.
    var playerPreferences: PlayerPreferences {
        didSet {
            persistPlayerPreferences()
            // Skip pills/auto-skip derive from the live policies: re-evaluate
            // immediately so a Settings change takes effect mid-session.
            if playback != nil { playback.skipPreferencesDidChange() }
        }
    }

    private static let playerPreferencesKey = "amberclad.playerPreferences"

    private func persistPlayerPreferences() {
        guard let data = try? JSONEncoder().encode(playerPreferences) else { return }
        defaults.set(data, forKey: Self.playerPreferencesKey)
    }

    /// Durable watch-state sync stack (Phase 4 Wave B).
    @ObservationIgnored let sync: SyncCoordinator
    /// Minimal observable projection of the engine status (full UI is Step 13).
    var syncStatusModel: SyncStatusModel { sync.statusModel }
    /// Mirror overrides cache for the active scope. Refreshed wherever the app
    /// already reloads watch state; the read path that consumes it is Step 8.
    private(set) var syncMirrorOverrides: [String: WatchStateRow] = [:]
    /// Bumped when local history entries change (History UI is Step 12).
    private(set) var syncHistoryRevision = 0
    @ObservationIgnored private var syncActivatedScope: SyncScope?
    @ObservationIgnored private var syncActivatedBase: URL?
    @ObservationIgnored private var recoveredSyncScopes: Set<SyncScope> = []
    @ObservationIgnored private var sessionResetTask: Task<Void, Never>?
    @ObservationIgnored private var sessionResetSequence: UInt64 = 0
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var lifecycleSequence: UInt64 = 0
    /// Explicit shared-database reset, serialized with lifecycle and sign-out
    /// work so a generation change cannot strand a store with nil handles.
    @ObservationIgnored private var databaseResetTask: Task<Void, Never>?
    @ObservationIgnored private var databaseResetID: UUID?

    private enum LifecycleEvent: Sendable {
        case activation
        case sleep
        case wake
    }

    /// Downloads stack (Phase 6): store + engine + location + preferences.
    /// Self-disables on store failure exactly like `sync`; assigned last in
    /// `init` (its engine closures resolve through this session).
    @ObservationIgnored private(set) var downloads: DownloadsCoordinator!
    /// Plex account watchlist coordinator (Discover host list + mutations +
    /// per-profile SQLite cache). Created last in init like downloads.
    @ObservationIgnored private(set) var watchlist: WatchlistCoordinator!

    /// Offline session cache (Phase 6/7): a token-free JSON snapshot of the
    /// signed-in state in the app container; `restoreSession` falls back to
    /// it when the cloud is unreachable.
    @ObservationIgnored private let sessionCache =
        SessionCacheStore(url: AppState.sessionCacheURL())
    /// Per-server access tokens (Keychain vault, account
    /// `serverToken.<serverID>`). The cache JSON never carries tokens —
    /// the vault does.
    @ObservationIgnored private let tokenVault = ServerTokenVault.keychainBacked

    /// The cache file inside the app container (created on demand).
    private static func sessionCacheURL() -> URL {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directory = base.appendingPathComponent("Amberclad", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("session.json", isDirectory: false)
    }

    /// Phase 7: persist the offline session state — every discovered server's
    /// token to the Keychain vault and a token-free `CachedSession` snapshot
    /// to the app container. Best-effort: a cache failure never breaks the
    /// live session. Runs after every successful sign-in / server selection /
    /// library load / connection probe.
    private func persistSessionState() {
        for server in servers {
            guard let token = server.accessToken, !token.isEmpty else { continue }
            try? tokenVault.setToken(token, forServer: server.id)
        }
        var session = CachedSession(account: nil, servers: [], homeUsers: [], sections: [],
                                    activeServerID: nil, lastBaseURL: nil, savedAt: Date())
        session.account = account?.toCachedAccount()
        session.servers = servers.map { $0.toCachedServer() }
        session.homeUsers = homeUsers.map { $0.toCachedHomeUser() }
        session.sections = sections.map { $0.toCachedSection() }
        session.activeServerID = activeServer?.id
        session.lastBaseURL = activeBaseURL?.absoluteString
        try? sessionCache.save(session)
    }

    func playbackDidFinish() {
        watchStateRevision += 1
        Task { await loadHome() }
    }

    /// Called by the sync coordinator after reconciliation changed watch state.
    func playbackDidDetectWatchStateChange() {
        watchStateRevision += 1
        Task { await loadHome() }
    }

    /// Called by the sync coordinator when the local history log changed.
    func syncHistoryDidChange() {
        syncHistoryRevision += 1
    }

    // MARK: - Effective watch state (Step 8 read path)

    /// Effective watch state for display/resume: the engine's pure merge of
    /// the server metadata, the local mirror override and any pending local
    /// mutation (`WatchStateMerge.effective`). Server wins unless a pending
    /// local mutation exists; a local-only short-stop resume is flagged; an
    /// active playback playhead for the same key is never overwritten.
    func effectiveWatchState(for item: PlexMetadata) -> EffectiveWatchState {
        let local = syncMirrorOverrides[item.ratingKey]
        return WatchStateMerge.effective(
            server: PlexWatchState(item),
            local: local,
            hasPendingLocal: local?.pending ?? false,
            activePlayheadMs: activePlayheadMs(for: item.ratingKey)
        )
    }

    private func activePlayheadMs(for ratingKey: String) -> Int? {
        guard playback != nil, playback.active, playback.item?.ratingKey == ratingKey else { return nil }
        let ms = Int(max(0, playback.currentTime) * 1000)
        return ms > 0 ? ms : nil
    }

    /// Watched flag from the effective state (server + mirror + pending local).
    func isWatched(_ item: PlexMetadata) -> Bool {
        effectiveWatchState(for: item).watched
    }

    /// True when a pending explicit mark-unwatched intent owns the key: the
    /// optimistic mirror is `.explicit` + unwatched while its outbox row is
    /// still live. Position display/resume is suppressed until it confirms or
    /// is discarded (m16; `WatchStateMerge.effective` itself is unchanged).
    func hasPendingExplicitUnwatch(forKey ratingKey: String) -> Bool {
        guard let local = syncMirrorOverrides[ratingKey] else { return false }
        return local.pending && local.source == .explicit && !local.watched
    }

    /// 0...1 for partially watched items from the effective state; nil when
    /// unwatched/complete, suppressed by a pending unwatch, or nothing to resume.
    func progressFraction(_ item: PlexMetadata) -> Double? {
        guard !hasPendingExplicitUnwatch(forKey: item.ratingKey) else { return nil }
        let state = effectiveWatchState(for: item)
        guard state.positionMs > 0, let duration = item.duration, duration > 0,
              state.positionMs < duration else { return nil }
        return min(1, Double(state.positionMs) / Double(duration))
    }

    /// "1h 2m left" from the effective resume position; nil when none, or
    /// while a pending explicit unwatch owns the key (m16).
    func remainingText(_ item: PlexMetadata) -> String? {
        guard !hasPendingExplicitUnwatch(forKey: item.ratingKey) else { return nil }
        let state = effectiveWatchState(for: item)
        guard state.positionMs > 0, let duration = item.duration, duration > 0,
              state.positionMs < duration else { return nil }
        guard let text = Format.duration(duration - state.positionMs) else { return nil }
        return "\(text) left"
    }

    /// Starts playback for a playable item. Movies/episodes from Detail,
    /// episode rows, Home/Library cards and Search all route here.
    ///
    /// Phase 5: re-selecting the item that is already the live session returns
    /// to the player route without reloading the engine/session (no reload,
    /// no new sync session). "From Beginning" always restarts.
    func play(ratingKey: String, startFromBeginning: Bool = false) {
        if !startFromBeginning, playback.active, playback.failure == nil, !playback.ended,
           playback.item?.ratingKey == ratingKey {
            restorePlayer()
            return
        }
        let launch = PlaybackLaunch(ratingKey: ratingKey, startFromBeginning: startFromBeginning)
        push(.player(launch))
        presentation.activate()
        Task { await playback.start(launch) }
    }

    /// Returns to the player route for the live session (mini tap-to-restore,
    /// PiP restore UI callback, re-selecting the active item) and asks the
    /// presentation controller to morph the surface back inline. Pushes the
    /// player route with the session's current launch only when it is not
    /// already on top. Never starts or reloads playback.
    func restorePlayer() {
        guard playback.active else { return }
        if !isPlayerOnTop {
            guard let launch = playback.currentLaunch else { return }
            push(.player(launch))
        }
        presentation.activate()
    }

    /// "Next Episode" (Steps 11–12: the credits skip pill, the ended card's
    /// primary action, and the `N` key): starts the resolved next episode
    /// as a new logical session. When the player route is already on top its
    /// launch is replaced in place (no duplicate player route stacked);
    /// otherwise the player route is pushed. `PlaybackCoordinator.start` ends
    /// the current session through the existing replacement path, so the swap
    /// reports exactly one final `stopped` and one `started` (never a
    /// duplicate session or a zero-position report).
    func playNextEpisode(ratingKey: String) {
        let launch = PlaybackLaunch(ratingKey: ratingKey)
        if isPlayerOnTop, !routeStack.isEmpty {
            routeStack[routeStack.count - 1] = .player(launch)
            // Same history semantics as `push`: a new launch discards the
            // forward stack.
            forwardStack = []
        } else {
            push(.player(launch))
        }
        presentation.activate()
        Task { await playback.start(launch) }
    }

    /// Phase 6 (offline playback): play a completed download from its local
    /// file. The launch carries the downloads-table id; `PlaybackCoordinator`
    /// resolves a local-file plan from the record's snapshot instead of
    /// contacting the server (works online and offline alike).
    func playDownloaded(record: DownloadRecord) {
        let launch = PlaybackLaunch(ratingKey: record.ratingKey, downloadID: record.id)
        push(.player(launch))
        presentation.activate()
        Task { await playback.start(launch) }
    }

    /// Programmatic mini-player action from the player chrome (Step 9): stops
    /// nothing. On the player route it uses the existing Back rule (pop the
    /// route and dock the surface to mini); if the player route is somehow not
    /// on top it docks the surface in place while the session continues.
    func minimizePlayer() {
        if isPlayerOnTop, routeStack.count > 1 {
            pop()
            return
        }
        if playback.active && playback.failure == nil && !playback.ended {
            presentation.minimize()
        }
    }

    /// Pull-gesture minimize commit (Q16): the controller is already morphing
    /// the surface to mini; mirror Back's route rule so the previous route
    /// (detail page) shows beneath the docked mini instead of the black player
    /// page. Never stops playback and never re-triggers the morph.
    func popPlayerRouteForDockedMini() {
        guard isPlayerOnTop, routeStack.count > 1 else { return }
        routeStack.removeLast()
    }

    // MARK: - Mini player toggle (Step 13 menu item + `I` key)

    /// True while the Mini Player command / `I` key has an honest action:
    /// minimizing from the player route needs steady playback (active, no
    /// failure, not ended — an ended card's Back stops instead); restoring
    /// needs only a live session (the docked ended/failure card can restore).
    var canToggleMiniPlayer: Bool {
        guard phase == .ready, let playback, playback.active else { return false }
        if isPlayerOnTop { return playback.failure == nil && !playback.ended }
        return true
    }

    /// View-menu title mirroring what the action will do right now. Only a
    /// docked live session advertises "Restore"; an idle menu keeps the
    /// neutral minimize title (the item is disabled either way).
    var miniPlayerToggleTitle: String {
        if isPlayerOnTop { return "Minimize to Mini Player" }
        return playback?.active == true ? "Restore Player" : "Minimize to Mini Player"
    }

    /// Shared by the View-menu Mini Player item and the hoisted `I` key:
    /// on the player route it uses Back's minimize rule; docked it restores
    /// (re-pushing the player route via `restorePlayer()`). Never stops
    /// playback and never reloads the session.
    func toggleMiniPlayer() {
        guard canToggleMiniPlayer else { return }
        if isPlayerOnTop {
            minimizePlayer()
        } else {
            restorePlayer()
        }
    }

    /// True while the player route shows the surface in a steady in-window
    /// presentation (inline / full-screen stage) that can toggle
    /// stage full-screen from the View menu (Step 9).
    var canToggleStagePresentation: Bool {
        guard phase == .ready, isPlayerOnTop, playback != nil, playback.active,
              playback.failure == nil, !playback.ended else { return false }
        switch presentation.output.phase {
        case .inline, .fullscreen: return true
        default: return false
        }
    }

    /// Native window full screen (F / green button). Updated from the
    /// NSWindow enter/exit full-screen notifications in RootView.
    var isWindowFullScreen = false

    /// Set when a native full-screen exit notification lands while a stage
    /// morph is still in flight; RootView's phase-change handler then exits
    /// the stage once the flight commits `.fullscreen` in a windowed window
    /// (and clears the flag on an inline/mini/hidden landing — an exit
    /// flight also passes through `.settling(.fullscreen, …)`). Only the
    /// window notification arms this, so the DEBUG presentation gate — which
    /// never enters native full screen — is unaffected.
    var pendingStageExitOnSettledFullscreen = false

    /// View-menu / ⇧⌘F gate for the full-screen stage. Stricter than
    /// `canToggleStagePresentation` (which the DEBUG presentation gate also
    /// drives from a windowed window): the stage is a full-screen-mode-only
    /// presentation — hidden in the windowed chrome per the 2026-12-29 user
    /// decision, and the menu/shortcut match it. Offered only while the
    /// window is natively full screen, or while the stage itself is active
    /// (as its exit control).
    var canToggleStageFromMenu: Bool {
        canToggleStagePresentation
            && (isWindowFullScreen || presentation.output.phase == .fullscreen)
    }

    private(set) var routeStack: [Route] = [.home]
    private(set) var forwardStack: [Route] = []

    var currentRoute: Route { routeStack.last ?? .home }
    var topLevelRoute: Route { routeStack.first ?? .home }
    var canGoBack: Bool { routeStack.count > 1 }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func push(_ route: Route) {
        routeStack.append(route)
        forwardStack = []
    }

    /// Back / ⌘[. Phase 5 (Q3): popping the player route while playback is
    /// active (and not ended/failed) DOCKs the mini player and returns to the
    /// previous route — the session, heartbeat and surface continue untouched.
    /// When the session is over/failed or idle it stops as before.
    func pop() {
        guard routeStack.count > 1 else { return }
        let popped = routeStack.removeLast()
        if case .player = popped {
            if playback.active && playback.failure == nil && !playback.ended {
                presentation.minimize()
            } else {
                playback.stop(reason: .userExited)
                presentation.stopAndHide()
            }
            return
        }
        forwardStack.append(popped)
    }

    /// Explicit Stop & Back (Playback menu ⌘., chrome More → Stop & Back):
    /// stops playback (final `stopped` timeline, as before) and, when the
    /// player route is on top, returns to the previous route. Unlike Back it
    /// never docks the mini player.
    func stopPlaybackAndBack() {
        let onPlayer = isPlayerOnTop
        playback.stop(reason: .userExited)
        presentation.stopAndHide()
        if onPlayer, routeStack.count > 1 {
            routeStack.removeLast()
        }
    }

    /// ⌘] — forward history (PLAN.md §2.2).
    func redo() {
        guard let route = forwardStack.popLast() else { return }
        routeStack.append(route)
    }

    func selectTopLevel(_ route: Route) {
        if isPlayerOnTop {
            playback.stop(reason: .userExited)
            presentation.stopAndHide()
        }
        routeStack = [route]
        forwardStack = []
    }

    // MARK: - Home data

    var homeHubs: [PlexHubItem] = []
    var continueWatching: [PlexMetadata] = []
    var homeLoading = false
    @ObservationIgnored private var homeLoadRequest = UUID()
    var homeError: String?

    // MARK: - Search state (hoisted so query/results survive back/forward
    // navigation and post-watched-toggle refreshes have a target)

    var searchQuery = ""
    private(set) var searchResults: [PlexMetadata] = []
    private(set) var searchLoading = false
    private(set) var searchError: String?
    private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchRequest = UUID()

    // MARK: - Catalog search state (Plex global Discover search, 2026-12-29)
    //
    // Runs alongside the library search and never touches the server: the
    // Discover provider answers even when the active PMS is offline.

    private(set) var catalogSearchResults: [PlexDiscoverSearchClient.Result] = []
    private(set) var catalogSearchLoading = false
    private(set) var catalogSearchError: String?
    private var catalogSearchTask: Task<Void, Never>?
    @ObservationIgnored private var catalogSearchRequest = UUID()
    /// The query the current result sets belong to; a changed query clears
    /// stale rows so the panel falls back to its loading state (verifier
    /// fix 2026-12-29).
    private var resultsQuery = ""

    /// Catalog hits minus titles the library search already returned (matched
    /// by Discover key), so "Plex Catalog" lists only what the server search
    /// did not find.
    var catalogSearchDisplay: [PlexDiscoverSearchClient.Result] {
        let libraryKeys = Set(searchResults.compactMap { PlexWatchlistClient.discoverKey(for: $0) })
        guard !libraryKeys.isEmpty else { return catalogSearchResults }
        return catalogSearchResults.filter { result in
            guard let key = result.discoverKey else { return true }
            return !libraryKeys.contains(key)
        }
    }

    /// Debounced entry point: each keystroke cancels the pending search tasks.
    func searchDebounced() {
        searchTask?.cancel()
        catalogSearchTask?.cancel()
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchRequest = UUID()
            catalogSearchRequest = UUID()
            searchLoading = false
            catalogSearchLoading = false
            searchResults = []
            searchError = nil
            catalogSearchResults = []
            catalogSearchError = nil
            resultsQuery = ""
            return
        }
        if q != resultsQuery {
            resultsQuery = q
            searchResults = []
            searchError = nil
            catalogSearchResults = []
            catalogSearchError = nil
        }
        searchTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self.runSearch(q)
        }
        catalogSearchTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self.runCatalogSearch(q)
        }
    }

    /// Runs one `/hubs/search` query through the failover client.
    func runSearch(_ query: String) async {
        let generation = sessionGeneration
        let request = UUID()
        searchRequest = request
        searchLoading = true
        defer {
            if searchRequest == request { searchLoading = false }
        }
        let start = Date()
        do {
            let found = try await serverRequest { try await $0.search(query: query) }
            guard !Task.isCancelled, generation == sessionGeneration, resultsQuery == query else { return }
            searchResults = found
            searchError = nil
            Log.note("search finished in \(Int(Date().timeIntervalSince(start) * 1000))ms — \(found.count) result(s)")
        } catch {
            guard !Task.isCancelled, generation == sessionGeneration, resultsQuery == query else { return }
            searchResults = []
            searchError = error.localizedDescription
        }
    }

    /// Runs the global catalog search on discover.provider.plex.tv (contract:
    /// private brain `specs/discover-search.md`). Independent of
    /// `serverRequest` — no PMS required. The provider allows anonymous
    /// reads, but the active profile's account token is sent for consistency
    /// with the watchlist client.
    func runCatalogSearch(_ query: String) async {
        let generation = sessionGeneration
        let request = UUID()
        catalogSearchRequest = request
        catalogSearchLoading = true
        defer {
            if catalogSearchRequest == request { catalogSearchLoading = false }
        }
        let start = Date()
        do {
            let token = await watchlistAccountToken() ?? ""
            let client = PlexDiscoverSearchClient(identity: auth.currentIdentity)
            let found = try await client.search(token: token, query: query)
            guard !Task.isCancelled, generation == sessionGeneration, resultsQuery == query else { return }
            catalogSearchResults = found
            catalogSearchError = nil
            Log.note("catalog search finished in \(Int(Date().timeIntervalSince(start) * 1000))ms — \(found.count) result(s)")
        } catch {
            guard !Task.isCancelled, generation == sessionGeneration, resultsQuery == query else { return }
            catalogSearchResults = []
            catalogSearchError = error.localizedDescription
        }
    }

    /// Person-page data (person-page increment 2026-12-31; wire truth
    /// `docs/person-page/`): the Discover bio + global filmography ride the
    /// active profile's account token (both people routes are token-walled —
    /// 401 without a valid token), and the local filmography rides the
    /// server token. Each half degrades independently and never fails the
    /// other; `discoverOK`/`localOK` report whether that half answered
    /// (a 200-empty bio is a valid answer — "no Discover entry" — and still
    /// counts as OK).
    func loadPersonPage(tagKey: String) async -> PersonPageData {
        var bio: PlexPersonBio?
        var creditGroups: [PlexPersonCreditGroup] = []
        var discoverOK = false
        if let token = await watchlistAccountToken(), !token.isEmpty {
            let client = PlexPersonClient(identity: auth.currentIdentity)
            do {
                // do/catch, NOT `if let try?`: personBio's nil (valid 200-empty
                // "no Discover entry") flattens through try? into a failed
                // optional binding, which would skip credits and mislabel a
                // successful answer as a Discover failure (verifier M3,
                // 2026-12-31).
                bio = try await client.personBio(tagKey: tagKey, token: token)
                discoverOK = true
                do {
                    creditGroups = try await client.personCredits(tagKey: tagKey, token: token)
                } catch {
                    // Bio answered but the credits route failed: discoverOK
                    // stays true, filmography stays empty (logged, redacted).
                    Log.note("person credits unavailable: \(PlexRedactor.redact(error.localizedDescription))")
                }
            } catch {
                Log.note("person discover half unavailable: \(PlexRedactor.redact(error.localizedDescription))")
            }
        }
        var localRows: [PlexMetadata] = []
        var localOK = false
        if let rows = try? await serverRequest({ try await $0.personMedia(tagKey: tagKey) }) {
            localRows = rows
            localOK = true
        }
        return PersonPageData(bio: bio,
                              creditGroups: creditGroups,
                              localRows: localRows,
                              discoverOK: discoverOK,
                              localOK: localOK)
    }

    var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Appearance / settings (persisted)

    private let defaults = UserDefaults.standard
    private static let accentKey = "amberclad.accentHex"
    private static let sidebarKey = "amberclad.sidebarIconsOnly"
    private static let appearanceKey = "amberclad.appearanceMode"

    enum AppearanceMode: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var label: String {
            switch self {
            case .system: return "System"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }
    }

    var accentHex: UInt32 {
        didSet { defaults.set(Int(accentHex), forKey: Self.accentKey) }
    }

    var sidebarIconsOnly: Bool {
        didSet { defaults.set(sidebarIconsOnly, forKey: Self.sidebarKey) }
    }

    /// Width occupied by the floating Liquid Glass sidebar overlay (80 pt
    /// icons-only rail or 204 pt expanded). Home shelves scroll underneath it;
    /// other routes are inset by this width.
    var sidebarWidth: CGFloat { sidebarIconsOnly ? 80 : 204 }

    var appearanceMode: AppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Self.appearanceKey) }
    }

    /// Builds the resolved palette for the environment's effective color
    /// scheme (system mode is resolved by the view layer).
    func theme(for scheme: ColorScheme) -> Theme {
        Theme(colorScheme: scheme, accent: Color(hex: accentHex), accentHex: accentHex)
    }

    var resolvedColorScheme: ColorScheme? {
        switch appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    // MARK: - Toasts

    struct Toast: Identifiable, Equatable {
        enum Style { case info, success, error }
        let id = UUID()
        var text: String
        var style: Style
    }

    var toast: Toast?
    private var toastTask: Task<Void, Never>?

    func showToast(_ text: String, style: Toast.Style = .info) {
        toastTask?.cancel()
        toast = Toast(text: text, style: style)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // MARK: - Init

    init() {
        PlexDiagnostics.setNote { Log.note($0) }
        accentHex = UInt32(max(0, defaults.integer(forKey: Self.accentKey))) == 0
            ? AccentOption.defaultHex
            : UInt32(defaults.integer(forKey: Self.accentKey))
        sidebarIconsOnly = defaults.object(forKey: Self.sidebarKey) as? Bool ?? true
        appearanceMode = AppearanceMode(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "system") ?? .system
        playerPreferences = PlayerPreferences.decode(
            from: defaults.data(forKey: Self.playerPreferencesKey) ?? Data()
        )
        let coordinator = SyncCoordinator(clientIdentifier: auth.currentIdentity.clientIdentifier)
        sync = coordinator
        let playbackCoordinator = PlaybackCoordinator(
            clientIdentifier: { [auth] in auth.currentIdentity.clientIdentifier },
            coordinator: coordinator
        )
        playback = playbackCoordinator
        presentation = PlayerPresentationController(playback: playbackCoordinator)
        dynamicTheater = DynamicTheaterWindowController()
        dynamicTheater.attach(app: self)
        playbackCoordinator.attach(app: self)
        // A committed scroll-down restore gesture leaves the model awaiting its
        // inline anchor: bring the player route back (this pushes it when the
        // user navigated elsewhere) and resolve the anchor from the page.
        presentation.onRestoreCommitted = { [weak self] in
            self?.restorePlayer()
        }
        // A committed pull-to-minimize gesture docks the surface via the
        // controller; pop the player route so the previous route shows beneath
        // the mini (Back's rule), instead of the black player page (Q16).
        presentation.onMinimizeCommitted = { [weak self] in
            self?.popPlayerRouteForDockedMini()
        }
        // Dynamic Theater (Step 16): any intent that leaves the steady inline
        // phase (minimize, full-screen stage, hide, pull-to-minimize) first
        // restores a collapsed window and re-syncs the stage bounds, so the
        // morph captures its mini/fullscreen target rects from the expanded
        // window. A no-op while the window is expanded (flag-off inertness).
        presentation.onWillLeaveInline = { [weak self] in
            self?.dynamicTheater.prepareForLeavingInline()
        }
        // PiP restore (system UI) returns to the player route when needed and
        // brings the window forward; the surface stays the same persistent view.
        playback.onRestoreFromPiP = { [weak self] in
            guard let self else { return }
            self.restorePlayer()
            if let window = NSApp.windows.first(where: { $0.isVisible || $0.isMiniaturized }) {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        coordinator.onWatchStateChanged = { [weak self] in
            self?.playbackDidDetectWatchStateChange()
        }
        coordinator.onHistoryChanged = { [weak self] in
            self?.syncHistoryDidChange()
        }
        // Phase 6: downloads subsystem, last — its engine's resolve/artwork
        // closures reach back into this session through the coordinator's
        // bridge. A store failure disables it gracefully (storeError).
        downloads = DownloadsCoordinator(app: self)
        watchlist = WatchlistCoordinator(app: self)
        Log.note("app launched")
    }

    // MARK: - Sign-in (JWT PIN flow — PLAN.md §2.3 Onboarding)

    private var pollTask: Task<Void, Never>?
    var pinChallenge: PlexAuth.PinChallenge?
    private var didAttemptRestore = false

    /// Silently restores a session from the Keychain account token at launch
    /// (runs once per process). First launch / signed-out stays on the
    /// sign-in card; an expired token clears itself and returns there too.
    func restoreSession() async {
        await sessionResetTask?.value
        guard !didAttemptRestore else { return }
        didAttemptRestore = true

        let token: String?
        do {
            token = try await auth.accountToken
        } catch {
            Log.note("restore: keychain read failed — \(error.localizedDescription)")
            return
        }
        guard let token else {
            Log.note("restore: no account token — first run or signed out")
            return
        }

        phase = .restoring
        do {
            let cloud = PlexCloudClient(identity: auth.currentIdentity)
            account = try await cloud.currentUser(token: token)
            adminAccount = account
            activeProfileID = adminAccount?.id
            activeProfileToken = nil
            pendingProfileUnlock = nil
            homeUsers = (try? await cloud.homeUsers(token: token)) ?? []
            servers = try await cloud.resources(token: token).map(PlexServer.init(resource:))
            if let savedID = defaults.string(forKey: Self.activeProfileDefaultsKey),
               let saved = homeUsers.first(where: { $0.id == savedID }),
               saved.id != adminAccount?.id {
                do {
                    let resolved = try await resolveProfile(saved, pin: nil, adminToken: token)
                    account = resolved.account
                    servers = resolved.servers
                    activeProfileID = saved.id
                    activeProfileToken = resolved.profileToken
                } catch let error as PlexHomeSwitchError where error == .pinRequired {
                    pendingProfileUnlock = saved
                    Log.note("restore: remembered profile '\(saved.title)' needs PIN")
                    phase = .unlockingProfile(saved)
                    return
                } catch {
                    Log.note("restore: remembered profile switch failed — \(error.localizedDescription)")
                    defaults.removeObject(forKey: Self.activeProfileDefaultsKey)
                }
            }
            Log.note("restore: account '\(account?.title ?? "?")' — \(servers.count) server(s)")
            if servers.count == 1, let only = servers.first {
                await selectServer(only)
            } else if servers.isEmpty {
                phase = .signedOut
                signInError = "No Plex servers found for this account."
            } else {
                phase = .choosingServer
            }
        } catch PlexAPIError.tokenExpired {
            Log.note("restore: token expired — clearing and requiring sign-in")
            try? await auth.setAccountToken(nil)
            phase = .signedOut
        } catch {
            Log.note("restore failed — \(error.localizedDescription)")
            // Phase 7: the cloud may simply be unreachable — try the cached
            // offline session before dropping to the sign-in card.
            await restoreOfflineSession()
        }
    }

    /// Phase 7: rebuild the session from the token-free cache + the Keychain
    /// vault when the cloud is unreachable. The provisional base URL is the
    /// last one that answered; sync activates against it and the engine
    /// reports `.offline` on the first failed send. Downloads deliberately
    /// stay inactive offline (part resolution needs the server) — the
    /// reconnect path activates them. With no usable cache, or no resolvable
    /// active server, the app stays on the sign-in card.
    private func restoreOfflineSession() async {
        guard let cached = sessionCache.load() else {
            Log.note("restore: offline session unavailable — no cache")
            phase = .signedOut
            return
        }
        account = cached.account?.toAccount()
        adminAccount = nil
        activeProfileID = account?.id
        activeProfileToken = nil
        pendingProfileUnlock = nil
        homeUsers = cached.homeUsers.map { $0.toHomeUser() }
        sections = cached.sections.map { $0.toSection() }
        servers = cached.servers.map { cachedServer in
            let token = (try? tokenVault.token(forServer: cachedServer.id)) ?? nil
            return cachedServer.toServer(accessToken: token)
        }
        guard let activeID = cached.activeServerID,
              let active = servers.first(where: { $0.id == activeID }) else {
            Log.note("restore: offline cache has no resolvable active server — sign-in required")
            phase = .signedOut
            return
        }
        activeServer = active
        // Provisional winner: the last URL that answered; `selectServer`
        // keeps it while it is one of this server's candidates.
        activeBaseURL = cached.lastBaseURL.flatMap { URL(string: $0) } ?? active.primaryBaseURL
        phase = .ready
        Log.note("restore: offline session — \(active.name) via \(activeBaseURL?.host ?? "?")")
        await activateSyncIfPossible()
        await reloadMirrorOverrides()
        // Phase 6: prime the downloads UI feed from the store — the engine
        // stays inactive offline (part resolution needs the server); the
        // reconnect path activates it.
        await downloads.prepareOfflineFeed(scope:
            DownloadScope(serverID: active.id, userID: account?.id ?? "account"))
        await watchlist.loadOfflineCache()
    }

    func startSignIn() {
        didAttemptRestore = true
        signInError = nil
        serverListError = nil
        pinChallenge = nil
        phase = .awaitingAuthorization
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let challenge = try await self.auth.createPinChallenge() else {
                    // Plex reused an authorized PIN and handed back a token.
                    Log.note("sign-in: PIN reused — token returned immediately")
                    await self.completeSignIn()
                    return
                }
                self.pinChallenge = challenge
                Log.note("sign-in: PIN \(challenge.pinID) created, code=\(challenge.code)")
                let opened = NSWorkspace.shared.open(challenge.authURL)
                Log.note("sign-in: browser open \(opened ? "succeeded" : "FAILED") — \(challenge.authURL.absoluteString)")
                var consecutiveFailures = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    do {
                        if try await self.auth.pollPin(pinID: challenge.pinID) != nil {
                            Log.note("sign-in: PIN authorized — completing")
                            await self.completeSignIn()
                            return
                        }
                        consecutiveFailures = 0
                    } catch {
                        consecutiveFailures += 1
                        Log.note("sign-in: poll failure #\(consecutiveFailures) — \(error.localizedDescription)")
                        if consecutiveFailures >= 5 { throw error }
                    }
                }
            } catch is CancellationError {
                Log.note("sign-in: cancelled")
                return
            } catch {
                Log.note("sign-in failed — \(error.localizedDescription)")
                self.pinChallenge = nil
                self.signInError = error.localizedDescription
                self.phase = .signedOut
            }
        }
    }

    func cancelSignIn() {
        pollTask?.cancel()
        pollTask = nil
        pinChallenge = nil
        phase = .signedOut
    }

    private func completeSignIn() async {
        await sessionResetTask?.value
        // NOTE: this runs *inside* the poll task — clearing (not cancelling)
        // the handle avoids cancelling the currently executing task, which
        // would make every in-flight URLSession call throw `.cancelled`.
        pollTask = nil
        pinChallenge = nil
        do {
            guard let token = try await auth.accountToken else {
                throw PlexAPIError.tokenExpired
            }
            let cloud = PlexCloudClient(identity: auth.currentIdentity)
            account = try await cloud.currentUser(token: token)
            adminAccount = account
            activeProfileID = adminAccount?.id
            activeProfileToken = nil
            pendingProfileUnlock = nil
            defaults.removeObject(forKey: Self.activeProfileDefaultsKey)
            homeUsers = (try? await cloud.homeUsers(token: token)) ?? []
            servers = try await cloud.resources(token: token).map(PlexServer.init(resource:))
            // Phase 7: tokens to the vault + a token-free cache snapshot so
            // an offline relaunch can rebuild this session.
            persistSessionState()
            Log.note("sign-in complete: account '\(account?.title ?? "?")' — \(servers.count) server(s)")
            if servers.count == 1, let only = servers.first {
                await selectServer(only)
            } else {
                phase = .choosingServer
            }
        } catch {
            Log.note("completeSignIn failed — \(error.localizedDescription)")
            signInError = error.localizedDescription
            phase = .signedOut
        }
    }

    // MARK: - Plex Home profiles (user switcher)

    private struct ResolvedHomeProfile {
        let account: PlexAccount
        let servers: [PlexServer]
        let profileToken: String?
    }

    /// Exchanges the signed-in account JWT for the target profile's account
    /// token (via `/api/home/users/{id}/switch`; admin reuses the account
    /// JWT), then resolves that profile's per-server access tokens through
    /// `/api/v2/resources`. Runs before any UI/playback state is touched so
    /// a failed or cancelled switch leaves the current profile untouched.
    private func resolveProfile(_ user: PlexHomeUser, pin: String?,
                                adminToken: String) async throws -> ResolvedHomeProfile {
        let cloud = PlexCloudClient(identity: auth.currentIdentity)
        let isAdmin = user.id == adminAccount?.id || (adminAccount == nil && user.homeAdmin)
        // The admin's own profile reuses the account JWT; managed profiles
        // switch through plex.tv (whose 1041 response, not the home-users
        // password flag, is the authoritative PIN requirement).
        let profileToken: String
        if isAdmin {
            profileToken = adminToken
        } else {
            profileToken = try await cloud.switchHomeUser(id: user.id, accountToken: adminToken, pin: pin)
        }
        let resources: [PlexResource]
        do {
            resources = try await cloud.resources(token: profileToken)
        } catch PlexAPIError.tokenExpired {
            // A rejected managed-profile token is not a rejected admin
            // session; surface it without signing the admin out.
            if isAdmin { throw PlexAPIError.tokenExpired }
            throw PlexHomeSwitchError.profileTokenRejected
        }
        let profileServers = resources.map(PlexServer.init(resource:))
        guard !profileServers.isEmpty else { throw PlexHomeSwitchError.noServers }
        let profileAccount: PlexAccount
        if isAdmin, let admin = adminAccount {
            profileAccount = admin
        } else {
            profileAccount = PlexAccount(id: user.id, title: user.title, friendlyName: user.title,
                                         email: user.email, home: true, homeAdmin: user.homeAdmin,
                                         guest: user.guest, plexPass: adminAccount?.plexPass)
        }
        return ResolvedHomeProfile(account: profileAccount, servers: profileServers,
                                   profileToken: isAdmin ? nil : profileToken)
    }

    /// Switches to another Plex Home profile at runtime. Resolves the target's
    /// account + per-server tokens first; on success stops/flushes playback,
    /// swaps the session, and reconnects library, Home, sync and downloads
    /// under the new `(server, profile)` scope. Throws `PlexHomeSwitchError`
    /// (pinRequired / pinRejected, etc.) without disturbing the current state.
    func switchHomeUser(_ user: PlexHomeUser, pin: String? = nil) async throws {
        if let reset = databaseResetTask { await reset.value }
        guard phase == .ready else { throw PlexHomeSwitchError.inProgress }
        guard switchingProfileID == nil else { throw PlexHomeSwitchError.inProgress }
        guard user.id != activeProfileID else { return }
        // Claim the switch before the first suspension so two rapid taps
        // cannot interleave. Advancing the generation also invalidates any
        // older home/library continuations as soon as the switch begins.
        sessionGeneration &+= 1
        let generation = sessionGeneration
        switchingProfileID = user.id
        defer {
            // Only clear our own claim: a cancelled/superseded switch must
            // never clear a newer switch's guard.
            if generation == sessionGeneration, switchingProfileID == user.id {
                switchingProfileID = nil
            }
        }
        guard let adminToken = try await auth.accountToken else { throw PlexAPIError.tokenExpired }
        guard generation == sessionGeneration, phase == .ready else { return }
        let trimmedPin = pin?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = try await resolveProfile(user, pin: trimmedPin, adminToken: adminToken)
        guard generation == sessionGeneration, phase == .ready else { return }

        await playback.stopForScopeChange()
        guard generation == sessionGeneration, phase == .ready else { return }
        presentation.stopAndHide()
        account = resolved.account
        servers = resolved.servers
        activeProfileID = user.id
        activeProfileToken = resolved.profileToken
        defaults.set(user.id, forKey: Self.activeProfileDefaultsKey)
        routeStack = [.home]
        forwardStack = []
        homeHubs = []
        continueWatching = []
        homeError = nil
        searchQuery = ""
        searchResults = []
        searchError = nil
        resultsQuery = ""
        searchTask?.cancel()
        searchLoading = false
        catalogSearchTask?.cancel()
        catalogSearchResults = []
        catalogSearchError = nil
        catalogSearchLoading = false
        let target = resolved.servers.first { $0.id == activeServer?.id } ?? resolved.servers[0]
        watchlist.resetForSessionChange()
        await selectServer(target)
        // selectServer advances the generation for its own load fence; clear
        // this switch's claim explicitly rather than relying on the old defer.
        if switchingProfileID == user.id { switchingProfileID = nil }
        Log.note("profile switched to '\(user.title)' — \(resolved.servers.count) server(s)")
    }

    /// Launch-time PIN completion for a remembered protected profile.
    func unlockPendingProfile(pin: String) async throws {
        if let reset = databaseResetTask { await reset.value }
        guard case .unlockingProfile(let user) = phase else { return }
        guard switchingProfileID == nil else { throw PlexHomeSwitchError.inProgress }
        sessionGeneration &+= 1
        let generation = sessionGeneration
        switchingProfileID = user.id
        defer {
            if generation == sessionGeneration, switchingProfileID == user.id {
                switchingProfileID = nil
            }
        }
        guard let adminToken = try await auth.accountToken else { throw PlexAPIError.tokenExpired }
        guard generation == sessionGeneration else { return }
        guard case .unlockingProfile(let pending) = phase, pending.id == user.id else { return }
        let resolved = try await resolveProfile(
            user, pin: pin.trimmingCharacters(in: .whitespacesAndNewlines), adminToken: adminToken)
        guard generation == sessionGeneration else { return }
        guard case .unlockingProfile(let stillPending) = phase, stillPending.id == user.id else { return }
        pendingProfileUnlock = nil
        account = resolved.account
        servers = resolved.servers
        activeProfileID = user.id
        activeProfileToken = resolved.profileToken
        defaults.set(user.id, forKey: Self.activeProfileDefaultsKey)
        watchlist.resetForSessionChange()
        if servers.count == 1, let only = servers.first {
            // Leave the unlock phase before the async server activation so a
            // late "Continue as admin" cannot split the applied profile.
            phase = .restoring
            await selectServer(only)
        } else {
            phase = .choosingServer
        }
        if switchingProfileID == user.id { switchingProfileID = nil }
    }

    /// The active Plex Home profile row (matched by id), if the profile list
    /// has loaded.
    var activeProfile: PlexHomeUser? {
        if let id = activeProfileID, let match = homeUsers.first(where: { $0.id == id }) {
            return match
        }
        guard let id = account?.id else { return nil }
        return homeUsers.first(where: { $0.id == id })
    }

    /// Avatar URL for the active profile: the freshly-refreshed Home row
    /// first, then the account payload's thumb.
    var activeAvatarURL: String? {
        if let thumb = activeProfile?.thumb, !thumb.isEmpty { return thumb }
        return account?.thumb
    }

    /// Memory-cached profile avatar data for a plex.tv avatar URL. The account
    /// token rides in the header only; only plex.tv hosts are accepted.
    func profileAvatarData(for urlString: String?) async -> Data? {
        guard let urlString, let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(),
              host == "plex.tv" || host.hasSuffix(".plex.tv") else { return nil }
        // Memory cache first: avoid a Keychain read for every rendered chip.
        if let cached = await PlexImageLoader.shared.cachedAvatarData(url: url) {
            return cached
        }
        let token = try? await auth.accountToken
        return await PlexImageLoader.shared.avatarData(url: url, token: token)
    }

    private var lastHomeProfilesRefresh: Date?

    /// Refreshes the Plex Home profile list (titles + avatar URLs) with the
    /// account JWT so profile-picture changes made on plex.tv reach the
    /// sidebar and switcher. `force: false` applies a short activation
    /// throttle; opening the switcher forces a refresh.
    func refreshHomeProfiles(force: Bool = true) async {
        guard phase == .ready, switchingProfileID == nil else { return }
        if !force, let last = lastHomeProfilesRefresh,
           Date().timeIntervalSince(last) < 60 { return }
        let generation = sessionGeneration
        guard let token = try? await auth.accountToken else { return }
        let cloud = PlexCloudClient(identity: auth.currentIdentity)
        guard let fresh = try? await cloud.homeUsers(token: token), !fresh.isEmpty else { return }
        guard generation == sessionGeneration, phase == .ready else { return }
        homeUsers = fresh
        lastHomeProfilesRefresh = Date()
        if let adminID = adminAccount?.id,
           let adminMatch = fresh.first(where: { $0.id == adminID }) {
            adminAccount?.title = adminMatch.title
            adminAccount?.thumb = adminMatch.thumb
        }
        if let activeID = activeProfileID,
           let match = fresh.first(where: { $0.id == activeID }),
           account?.id == match.id {
            account?.title = match.title
            account?.thumb = match.thumb
        }
        persistSessionState()
    }

    /// Dismisses the launch-time PIN prompt and continues as the admin profile.
    func cancelPendingProfileUnlock() {
        guard case .unlockingProfile = phase else { return }
        // Invalidate any in-flight unlock network call so it cannot apply its
        // result after the user chose the admin profile.
        sessionGeneration &+= 1
        switchingProfileID = nil
        pendingProfileUnlock = nil
        defaults.removeObject(forKey: Self.activeProfileDefaultsKey)
        activeProfileID = adminAccount?.id
        activeProfileToken = nil
        if servers.count == 1, let only = servers.first {
            phase = .restoring
            Task { await selectServer(only) }
        } else if servers.isEmpty {
            phase = .signedOut
            signInError = "No Plex servers found for this account."
        } else {
            phase = .choosingServer
        }
    }

    // MARK: - Server activation

    func selectServer(_ server: PlexServer) async {
        if let reset = databaseResetTask { await reset.value }
        // Advance synchronously before the first suspension. Any older home,
        // library, search, or connection continuation now fails its generation
        // check instead of applying a response for the previous server.
        sessionGeneration &+= 1
        let generation = sessionGeneration
        await sessionResetTask?.value
        guard generation == sessionGeneration else { return }
        // Stop playback and freeze/flush the old scope BEFORE switching.
        await playback.stopForScopeChange()
        guard generation == sessionGeneration else { return }
        presentation.stopAndHide()
        // Search continuations belong to the previous server/profile scope.
        searchTask?.cancel()
        catalogSearchTask?.cancel()
        searchResults = []
        catalogSearchResults = []
        searchError = nil
        catalogSearchError = nil
        searchLoading = false
        catalogSearchLoading = false
        resultsQuery = ""
        syncActivatedScope = nil
        syncActivatedBase = nil
        activeServer = server
        // Re-match the watchlist against the selected server: reset discards
        // stale server ratingKeys from a previous server/reconnect, then the
        // background load at the end of this method re-warms it.
        watchlist.resetForSessionChange()
        // Drop the previous server's winner so probes and artwork cannot
        // target a stale host — unless the existing base is one of THIS
        // server's candidate connections. An offline launch keeps the cached
        // winner until a probe wins (PLAN §7 Step 7).
        if let current = activeBaseURL,
           server.connections.contains(where: { URL(string: $0.uri) == current }) {
            // Keep the provisional base; `establishConnection` replaces it
            // when a probe wins.
        } else {
            activeBaseURL = nil
        }
        await establishConnection()
        guard generation == sessionGeneration else { return }
        await loadLibrary()
        guard generation == sessionGeneration else { return }
        // Scope + server base URL are now resolved: install the durable sync
        // transport and recover/prime the engine for this scope.
        await activateSyncIfPossible()
        guard generation == sessionGeneration else { return }
        // Phase 6: activate the downloads engine for this scope (the previous
        // scope's in-flight transfers normalize to `paused` first; `.part`
        // offsets survive for the next activation).
        await activateDownloadsIfPossible()
        guard generation == sessionGeneration else { return }
        // Phase 7: refresh the offline cache with the pinned winner.
        persistSessionState()
        // Watchlist is account-scoped: warm it (and server GUID matching) in
        // the background once the active server/profile is ready.
        Task { [weak self] in await self?.watchlist.loadIfNeeded() }
    }

    /// Phase 6: activate the downloads engine for the selected scope.
    private func activateDownloadsIfPossible() async {
        await sessionResetTask?.value
        guard let server = activeServer, let token = server.accessToken, !token.isEmpty,
              let userID = account?.id else { return }
        await downloads.activate(scope: DownloadScope(serverID: server.id, userID: userID))
    }

    /// Installs the engine transport once scope + base URL are ready, then
    /// recovers (first activation in this process) and primes the mirror.
    private func activateSyncIfPossible() async {
        await sessionResetTask?.value
        guard let base = activeBaseURL, let server = activeServer,
              let token = server.accessToken, !token.isEmpty else { return }
        let scope = playbackScope
        if sync.activeScope == scope, syncActivatedScope == scope, syncActivatedBase == base { return }
        let client = PlexServerClient(baseURL: base, token: token, identity: auth.currentIdentity)
        let transport = PlexSyncTransport(client: client,
                                          clientIdentifier: auth.currentIdentity.clientIdentifier)
        await sync.activate(scope: scope, transport: transport)
        syncActivatedScope = scope
        syncActivatedBase = base
        if recoveredSyncScopes.insert(scope).inserted {
            // Launch / first entry into this scope: crash recovery + launch poll.
            await sync.recover()
        } else {
            // Transport/connection was re-established for a known scope.
            await sync.reconcile(.reconnect)
        }
        await reloadMirrorOverrides()
    }

    /// Reloads the active scope's mirror overrides cache (read-path usage is
    /// Step 8; this keeps the cache current at existing refresh points).
    func reloadMirrorOverrides() async {
        syncMirrorOverrides = await sync.mirrorOverrides()
    }

    /// Serializes lifecycle notifications in notification order. Each task
    /// captures the session generation before waiting, so a server/profile
    /// switch or sign-out invalidates older work instead of letting it activate
    /// a new scope accidentally.
    private func scheduleLifecycle(_ event: LifecycleEvent) {
        let previous = lifecycleTask
        let databaseReset = databaseResetTask
        let sessionReset = sessionResetTask
        let generation = sessionGeneration
        lifecycleSequence &+= 1
        let sequence = lifecycleSequence
        lifecycleTask = Task { [weak self] in
            defer {
                // Do not retain a completed notification chain indefinitely.
                if self?.lifecycleSequence == sequence { self?.lifecycleTask = nil }
            }
            await previous?.value
            await databaseReset?.value
            // The captured reset task provides ordering. A reset that started
            // later advances sessionGeneration, so the generation guard—not a
            // transient reset-ID check—decides whether this event is stale.
            guard let self, generation == self.sessionGeneration else { return }
            await sessionReset?.value
            guard generation == self.sessionGeneration else { return }
            switch event {
            case .activation:
                await self.performActivation(generation: generation)
            case .sleep:
                await self.performSleep(generation: generation)
            case .wake:
                await self.performWake(generation: generation)
            }
        }
    }

    /// App activation trigger (NSApplication.didBecomeActiveNotification via
    /// AppDelegate): reconnect if needed, throttled reconcile + poll now, and
    /// reload the mirror overrides.
    func handleActivation() {
        scheduleLifecycle(.activation)
    }

    private func performActivation(generation: UInt64) async {
        guard generation == sessionGeneration else { return }
        await activateSyncIfPossible()
        guard generation == sessionGeneration else { return }
        // Phase 6/9: reconnect path — the downloads engine re-activates
        // (crash recovery for rows left mid-transfer) and entitlement
        // reconciliation hooks in here (Step 9).
        await activateDownloadsIfPossible()
        guard generation == sessionGeneration else { return }
        await downloads.reconcileEntitlements()
        guard generation == sessionGeneration else { return }
        await sync.handleAppActivation()
        guard generation == sessionGeneration else { return }
        await watchlist.refreshIfStale()
        guard generation == sessionGeneration else { return }
        await reloadMirrorOverrides()
        guard generation == sessionGeneration else { return }
        await refreshHomeProfiles(force: false)
    }

    /// System sleep (NSWorkspace.willSleepNotification via AppDelegate):
    /// pause the session at its playhead, then persist it and freeze ticking
    /// so no phantom progress accrues while asleep. Downloads pause too —
    /// in-flight transfers cancel and `.part` offsets survive for the wake.
    func handleSleep() {
        scheduleLifecycle(.sleep)
    }

    private func performSleep(generation: UInt64) async {
        guard generation == sessionGeneration else { return }
        await playback.systemWillSleep()
        guard generation == sessionGeneration else { return }
        await sync.sleep()
        guard generation == sessionGeneration else { return }
        await downloads.systemWillSleep()
    }

    /// System wake (NSWorkspace.didWakeNotification via AppDelegate):
    /// reconcile remote state before resuming sends, then resume playback if
    /// it was playing when the Mac slept. Downloads resume from their `.part`
    /// offsets when auto-resume is on.
    func handleWake() {
        scheduleLifecycle(.wake)
    }

    private func performWake(generation: UInt64) async {
        guard generation == sessionGeneration else { return }
        await sync.wake()
        guard generation == sessionGeneration else { return }
        await reloadMirrorOverrides()
        guard generation == sessionGeneration else { return }
        await downloads.systemDidWake()
        guard generation == sessionGeneration else { return }
        // Phase 6/9: wake is a reconnect-like event — reconcile completed
        // downloads' entitlements (bounded, never deletes).
        await downloads.reconcileEntitlements()
        guard generation == sessionGeneration else { return }
        await watchlist.refreshIfStale()
        guard generation == sessionGeneration else { return }
        playback.systemDidWake()
    }

    /// Races a liveness probe across all candidate connections and pins the
    /// first one that answers as `activeBaseURL`. The static connection
    /// ranking can put an unreachable candidate first (a stale interface
    /// address ranks equal to the live LAN one); without this, every request
    /// pays that candidate's connect timeout before failing over.
    private func establishConnection() async {
        let generation = sessionGeneration
        guard let server = activeServer, let token = server.accessToken, !token.isEmpty else { return }
        let identity = auth.currentIdentity
        // Wave 1 prefers LAN candidates (privacy and stability); wave 2 falls
        // back to remote/relay only when nothing local answers.
        let ranked = server.candidateConnections.compactMap { connection -> (URL, Bool)? in
            guard let url = URL(string: connection.uri) else { return nil }
            return (url, connection.local)
        }
        guard !ranked.isEmpty else { return }
        let start = Date()
        for wave in [ranked.filter { $0.1 }, ranked.filter { !$0.1 }] {
            guard !wave.isEmpty else { continue }
            let winner: URL? = await withTaskGroup(of: URL?.self) { group in
                for (url, _) in wave {
                    group.addTask {
                        let client = PlexServerClient(baseURL: url, token: token, identity: identity,
                                                      timeoutInterval: 4)
                        do {
                            try await client.probe()
                            return url
                        } catch {
                            return nil
                        }
                    }
                }
                var result: URL?
                while let answer = await group.next() {
                    if let answer {
                        result = answer
                        break
                    }
                }
                group.cancelAll()
                return result
            }
            guard generation == sessionGeneration else { return }
            if let winner {
                activeBaseURL = winner
                Log.note("connection probe: \(winner.host ?? "?") answered in \(Int(Date().timeIntervalSince(start) * 1000))ms")
                // Phase 7: the winner is the offline cache's provisional base.
                persistSessionState()
                return
            }
        }
        Log.note("connection probe: no candidate answered")
    }

    func retryConnection() {
        guard let server = activeServer else {
            phase = .signedOut
            return
        }
        Task { await selectServer(server) }
    }

    private func loadLibrary() async {
        let generation = sessionGeneration
        do {
            let loaded = try await serverRequest { try await $0.sections() }
            guard generation == sessionGeneration else { return }
            sections = loaded
            phase = .ready
            routeStack = [.home]
            Log.note("library ready — \(sections.count) video section(s)")
            // Phase 7: the offline Library renders from these sections +
            // download snapshots; refresh the cache now that they are fresh.
            persistSessionState()
            await loadHome()
        } catch {
            guard generation == sessionGeneration else { return }
            // Token expiry routes through handleTokenExpired (already at
            // .signedOut); don't clobber that with the failure screen.
            guard phase != .signedOut else { return }
            Log.note("library load failed — \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
        }
    }

    func loadHome() async {
        let generation = sessionGeneration
        let request = UUID()
        homeLoadRequest = request
        homeLoading = true
        defer {
            // An older request must not clear the spinner for a newer one.
            if homeLoadRequest == request { homeLoading = false }
        }
        let start = Date()
        do {
            // Independent fetches: run them concurrently instead of paying
            // each round trip in sequence.
            async let hubs = serverRequest { try await $0.promotedHubs() }
            async let watching = serverRequest { try await $0.continueWatchingItems() }
            // Assign only after both succeed so a mixed failure cannot leave
            // fresh hubs beside a stale continue-watching list.
            let freshHubs = try await hubs
            let freshWatching = try await watching
            guard generation == sessionGeneration, homeLoadRequest == request else { return }
            homeHubs = freshHubs
            continueWatching = freshWatching
            homeError = nil
            Log.note("home loaded in \(Int(Date().timeIntervalSince(start) * 1000))ms — \(homeHubs.count) hub(s)")
        } catch {
            guard generation == sessionGeneration, homeLoadRequest == request else { return }
            homeError = error.localizedDescription
        }
        guard generation == sessionGeneration, homeLoadRequest == request else { return }
        await reloadMirrorOverrides()
    }

    /// Perf option 7 (2026-12-30): drops an item from the Continue Watching
    /// row after an explicit mark-watched, instead of refetching every Home
    /// hub. The mirror already drives card badges; only row membership needs
    /// the local patch (the next loadHome reconciles with the server).
    func removeContinueWatching(ratingKey: String) {
        continueWatching.removeAll { $0.ratingKey == ratingKey }
    }

    /// Runs an operation against the active server, failing over across the
    /// server's candidate connections on transport errors (PLAN.md §3.1).
    /// Token expiry aborts immediately and drops back to sign-in.
    func serverRequest<T>(_ operation: (PlexServerClient) async throws -> T) async throws -> T {
        guard let server = activeServer, let token = server.accessToken, !token.isEmpty else {
            throw PlexAPIError.tokenExpired
        }
        var candidates = server.candidateConnections
        // The connection that answered last goes first: skipping straight to
        // the known winner avoids re-probing unreachable candidates on every
        // request (establishConnection pins the winner at selection).
        if let base = activeBaseURL,
           let index = candidates.firstIndex(where: { URL(string: $0.uri) == base }) {
            let winner = candidates.remove(at: index)
            candidates.insert(winner, at: 0)
        }
        guard !candidates.isEmpty else {
            throw PlexAPIError.transport("server has no connections")
        }
        // Before a winner exists every attempt is a guess; keep those short so
        // a dead server fails fast instead of stalling per candidate.
        let attemptTimeout: TimeInterval = activeBaseURL == nil ? 8 : 30
        var lastError: Error = PlexAPIError.transport("no connections")
        for connection in candidates {
            guard let url = URL(string: connection.uri) else { continue }
            let client = PlexServerClient(baseURL: url, token: token, identity: auth.currentIdentity,
                                          timeoutInterval: attemptTimeout)
            do {
                let result = try await operation(client)
                activeBaseURL = url
                // Offline → online transition: a candidate answered again.
                // Reconnect the sync engine now (PLAN §7 Step 6), reactivate
                // downloads, and reconcile completed rows' entitlements
                // (PLAN §7 Step 9 — bounded, never deletes).
                if syncStatusModel.connectivity == .offline {
                    Task {
                        await self.activateSyncIfPossible()
                        await self.activateDownloadsIfPossible()
                        await self.downloads.reconcileEntitlements()
                        await self.watchlist.refreshIfStale()
                    }
                }
                return result
            } catch let error as PlexAPIError {
                switch error {
                case .tokenExpired:
                    handleTokenExpired()
                    throw error
                case .transport:
                    lastError = error
                    continue
                default:
                    throw error
                }
            }
        }
        throw lastError
    }

    private func handleTokenExpired() {
        showToast("Plex session expired — sign in again", style: .error)
        phase = .signedOut
        // Expiry is not a confirmed sign-out: reset credentials/session but
        // never wipe scoped sync data without explicit user confirmation.
        scheduleResetSession(keepDeviceIdentity: true, wipeScopes: [])
    }

    /// Called by profile-switch UI when plex.tv rejects the account token
    /// during a switch/unlock: route through the normal re-auth path instead
    /// of leaving the app ready with a stale JWT.
    func sessionRejectedForProfileSwitch() {
        handleTokenExpired()
    }

    /// User-initiated sign-out. Wiping this Mac's local sync data for the
    /// account is destructive and requires explicit confirmation (PLAN.md
    /// §4.2): cancelling signs out of nothing and wipes nothing. Pre-session
    /// states (no signed-in account) only reset transient state and never
    /// touch the database.
    func signOut() {
        switch phase {
        case .signedOut, .awaitingAuthorization, .restoring, .unlockingProfile:
            phase = .signedOut
            scheduleResetSession(keepDeviceIdentity: false, wipeScopes: [])
            return
        case .choosingServer, .failed, .ready:
            break
        }
        guard confirmSignOutWipe() else { return }
        let scopes = scopesForLocalWipe()
        phase = .signedOut
        scheduleResetSession(keepDeviceIdentity: false, wipeScopes: scopes)
    }

    /// Serializes session resets/sign-out wipes (m13): a fast re-sign-in
    /// awaits this task at the start of restore/sign-in/activation flows, so
    /// the wipe can never race a fresh activation.
    private func scheduleResetSession(keepDeviceIdentity: Bool, wipeScopes: [SyncScope]) {
        // Invalidate any in-flight profile switch/unlock before the async
        // reset runs so it cannot resurrect the old state.
        sessionGeneration &+= 1
        watchlist?.resetForSessionChange()
        switchingProfileID = nil
        let previous = sessionResetTask
        // Capture the reset task at scheduling time. A reset that starts later
        // will await this task as its predecessor, never the other way around.
        let databaseReset = databaseResetTask
        sessionResetSequence &+= 1
        let sequence = sessionResetSequence
        sessionResetTask = Task { [weak self] in
            defer {
                if self?.sessionResetSequence == sequence { self?.sessionResetTask = nil }
            }
            await previous?.value
            await databaseReset?.value
            guard let self else { return }
            await self.resetSession(keepDeviceIdentity: keepDeviceIdentity, wipeScopes: wipeScopes)
        }
    }

    /// AppKit confirmation before sign-out wipes local sync data. Returns
    /// true only when the user explicitly confirms.
    private func confirmSignOutWipe() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Sign out of Amberclad?"
        alert.informativeText = "Signing out removes your Plex credentials from this Mac and wipes this account's local data — pending sync activity, cached watch state, local history and downloaded files. Your watch state on the Plex server is not changed. To revoke access for a lost device, remove Amberclad in your Plex account settings."
        let confirm = alert.addButton(withTitle: "Sign Out and Wipe Local Data")
        confirm.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Every scope this Mac may hold local sync data under for the signed-in
    /// account: all known servers × all Plex Home profiles (the admin + every
    /// listed profile + the active one) plus the live/activated scope.
    private func scopesForLocalWipe() -> [SyncScope] {
        var userIDs = Set<String>()
        if let id = account?.id { userIDs.insert(id) }
        if let id = adminAccount?.id { userIDs.insert(id) }
        if let id = activeProfileID { userIDs.insert(id) }
        for user in homeUsers { userIDs.insert(user.id) }
        if userIDs.isEmpty { userIDs.insert("account") }
        var serverIDs = knownServerIDs
        serverIDs.formUnion(servers.map(\.id))
        if let id = activeServer?.id { serverIDs.insert(id) }
        var scopes = Set<SyncScope>()
        for serverID in serverIDs {
            for userID in userIDs {
                scopes.insert(SyncScope(serverID: serverID, userID: userID))
            }
        }
        if let live = sync.activeScope { scopes.insert(live) }
        if let activated = syncActivatedScope { scopes.insert(activated) }
        return scopes.sorted { lhs, rhs in
            if lhs.serverID != rhs.serverID { return lhs.serverID < rhs.serverID }
            return lhs.userID < rhs.userID
        }
    }

    /// Deactivates the old scope (bounded flush) BEFORE clearing the session
    /// state, so no old-scope work leaks across a server/account switch. On a
    /// confirmed sign-out, wipes each account scope's local sync data only.
    private func resetSession(keepDeviceIdentity: Bool, wipeScopes: [SyncScope] = []) async {
        pollTask?.cancel()
        pollTask = nil
        searchTask?.cancel()
        searchTask = nil
        await playback.stopForScopeChange()
        presentation.stopAndHide()
        if !wipeScopes.isEmpty {
            for scope in wipeScopes {
                let wiped = await sync.wipeScope(scope)
                Log.note("sync: sign-out wipe \(scope.serverID) — sessions \(wiped.sessions), rows \(wiped.rows), mirror \(wiped.mirrorRows), history \(wiped.history)")
                // Phase 6: downloaded rows + files for the same account scope
                // (active scope goes through the engine, others via the store).
                let downloadResult = await downloads.wipeScope(
                    DownloadScope(serverID: scope.serverID, userID: scope.userID))
                Log.note("downloads: sign-out wipe \(scope.serverID) — rows \(downloadResult.rows)")
            }
            await watchlist?.wipeCaches(userIDs: wipeScopes.map(\.userID))
        }
        syncActivatedScope = nil
        syncActivatedBase = nil
        recoveredSyncScopes.removeAll()
        syncMirrorOverrides = [:]
        syncHistoryRevision += 1
        pinChallenge = nil
        signInError = nil
        serverListError = nil
        var credentialWipeFailed = false
        if keepDeviceIdentity {
            // The account JWT was rejected/expired; clear it inside this
            // serialized reset so a fast subsequent sign-in cannot be clobbered.
            do { try await auth.setAccountToken(nil) } catch { credentialWipeFailed = true }
        } else {
            // Phase 7: an explicit sign-out also clears the offline cache and
            // every per-server token — including tokens cached for other
            // Plex Home profiles (all `serverToken.*` vault entries). Remove
            // known ids explicitly too, so a Keychain listing failure cannot
            // leave a token behind. Attempt every known id even if one delete
            // fails, and surface an incomplete wipe rather than hiding it.
            for serverID in knownServerIDs {
                do { try tokenVault.removeToken(forServer: serverID) } catch { credentialWipeFailed = true }
            }
            do { try tokenVault.removeAllTokens() } catch { credentialWipeFailed = true }
            sessionCache.remove()
        }
        account = nil
        adminAccount = nil
        activeProfileID = nil
        activeProfileToken = nil
        switchingProfileID = nil
        pendingProfileUnlock = nil
        defaults.removeObject(forKey: Self.activeProfileDefaultsKey)
        servers = []
        knownServerIDs = []
        activeServer = nil
        activeBaseURL = nil
        homeUsers = []
        sections = []
        routeStack = [.home]
        forwardStack = []
        homeHubs = []
        continueWatching = []
        homeError = nil
        searchQuery = ""
        searchResults = []
        searchError = nil
        resultsQuery = ""
        searchLoading = false
        catalogSearchTask?.cancel()
        catalogSearchResults = []
        catalogSearchError = nil
        catalogSearchLoading = false
        if !keepDeviceIdentity {
            do { try await auth.signOut() } catch { credentialWipeFailed = true }
        }
        if credentialWipeFailed {
            showToast("Sign out finished, but some stored credentials could not be removed. Check Keychain Access.", style: .error)
        }
    }

    // MARK: - Helpers for views

    func section(id: Int) -> PlexSection? {
        sections.first { $0.sectionID == id }
    }

    /// Fetches artwork for a relative Plex path (thumb/art) through the
    /// token-header image loader — the token rides in an `X-Plex-Token`
    /// request header, never in a URL (verifier finding M3), and the loader
    /// caches in memory only.
    ///
    /// `maxPixel` (perf option 1, 2026-12-30) is the ≈2× cell budget: the
    /// server branch sends size-qualified query params (server-side resize)
    /// and the loader downsamples both branches locally, so grid cells never
    /// fetch or decode full-resolution originals. Nil keeps the legacy
    /// full-size path (now-playing artwork, downloads engine).
    func artworkData(path: String?, maxPixel: Int? = nil) async -> Data? {
        guard let path, !path.isEmpty else { return nil }
        if let url = URL(string: path), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return await PlexImageLoader.shared.remoteArtworkData(url: url, maxPixel: maxPixel)
        }
        guard let server = activeServer, let token = server.accessToken, !token.isEmpty,
              let base = activeBaseURL ?? server.primaryBaseURL else { return nil }
        return await PlexImageLoader.shared.data(baseURL: base, path: path, token: token,
                                                 width: maxPixel, height: maxPixel)
    }

    // MARK: - Watchlist session bridge

    /// True when the active account is a managed Plex Home profile rather
    /// than the signed-in admin. Offline restore has no admin object, so the
    /// cached home-user row and account flags provide the fail-closed fallback.
    private var isManagedProfileSession: Bool {
        guard let activeProfileID else { return false }
        if let adminAccount { return activeProfileID != adminAccount.id }
        if let profile = homeUsers.first(where: { $0.id == activeProfileID }) {
            return !profile.homeAdmin
        }
        return account?.homeAdmin == false
    }

    /// Re-resolves a managed profile's own token after an offline restore or a
    /// process-lifetime token loss. The admin JWT is used only to perform the
    /// explicit Plex Home switch; it is never returned as the profile identity.
    /// A PIN-required or failed switch stays read-only and leaves the session
    /// untouched.
    private func reresolveManagedProfileToken() async -> String? {
        guard phase == .ready, isManagedProfileSession,
              let profileID = activeProfileID else { return nil }
        let generation = sessionGeneration
        guard let adminToken = try? await auth.accountToken else { return nil }
        guard generation == sessionGeneration else { return nil }
        let cloud = PlexCloudClient(identity: auth.currentIdentity)
        do {
            let token = try await cloud.switchHomeUser(id: profileID,
                                                       accountToken: adminToken,
                                                       pin: nil)
            guard generation == sessionGeneration, phase == .ready,
                  activeProfileID == profileID else { return nil }
            // Another concurrent re-resolve may have completed first. Use its
            // token rather than returning nil to the loser.
            if let existing = activeProfileToken, !existing.isEmpty { return existing }
            activeProfileToken = token
            return token
        } catch {
            return nil
        }
    }

    /// Account token for the active Plex Home profile: admin JWT or the
    /// in-memory switched profile token. A managed profile must never fall
    /// back to the admin JWT: that would mutate/cache the wrong account while
    /// writing under the managed profile's local scope. If its in-memory token
    /// is unavailable, re-resolve it through the explicit Home switch when the
    /// app is online; otherwise remain read-only.
    func watchlistAccountToken() async -> String? {
        if let token = activeProfileToken, !token.isEmpty { return token }
        if isManagedProfileSession { return await reresolveManagedProfileToken() }
        return try? await auth.accountToken
    }

    /// Cache scope for the watchlist: the active Plex Home profile id.
    var watchlistScopeUserID: String {
        activeProfileID ?? account?.id ?? "account"
    }

    /// Library GUID → server ratingKey index for the active server; `nil`
    /// when the server is unreachable so rows can keep an unknown match state.
    func watchlistServerGuidIndex() async -> [String: String]? {
        guard activeServer != nil else { return nil }
        do {
            return try await serverRequest { client in
                // Perf option 2 (2026-12-30): bounded parallel library scan
                // (user-approved range 3–4); the merge stays library-order
                // exact, identical to the sequential scan.
                try await client.libraryGuidIndex(maxConcurrentSections: 4)
            }
        } catch {
            Log.note("watchlist: server GUID index unavailable — \(PlexRedactor.redact(error.localizedDescription))")
            return nil
        }
    }

    /// Phase 6: resolves one download's source from live metadata — the part
    /// key is re-derived on every start/resume (the stored key is diagnostics
    /// only), identity headers ride in headers only, and the bearer never
    /// enters the URL (PLAN §7 Step 6). The engine maps thrown errors to
    /// failure kinds.
    func resolveDownloadSource(for request: DownloadResolveRequest) async throws -> ResolvedDownloadSource {
        try await serverRequest { client in
            let item = try await client.fullItem(ratingKey: request.ratingKey)
            guard let media = item.media, request.mediaIndex < media.count else {
                throw DownloadError.transferFailure("no media version \(request.mediaIndex) for this item")
            }
            let version = media[request.mediaIndex]
            guard let parts = version.parts, request.partIndex < parts.count else {
                throw DownloadError.transferFailure("no part \(request.partIndex) in this version")
            }
            let part = parts[request.partIndex]
            guard let partKey = part.key, !partKey.isEmpty else {
                throw DownloadError.transferFailure("server did not expose a part key")
            }
            let source = client.playbackRequest(forPartKey: partKey)
            return ResolvedDownloadSource(url: source.url, headers: source.forTransport(),
                                          expectedSize: part.size,
                                          container: part.container ?? version.container,
                                          partKey: partKey)
        }
    }

    /// Re-runs resource discovery from the server picker (or after a failure).
    func refreshServers() {
        let generation = sessionGeneration
        Task { [weak self] in
            guard let self else { return }
            self.serverListError = nil
            do {
                guard let resourceToken = await self.watchlistAccountToken() else {
                    // A managed profile without its own token is read-only;
                    // never substitute the admin identity for resource discovery.
                    guard generation == self.sessionGeneration else { return }
                    if !self.isManagedProfileSession {
                        // Preserve the admin session's original failure behavior:
                        // a missing account token is a sign-out, not a ready screen
                        // with stale servers. Managed profiles stay read-only.
                        self.phase = .signedOut
                        return
                    }
                    self.serverListError = "The active profile's token is unavailable; switch profiles or relaunch online."
                    return
                }
                guard generation == self.sessionGeneration else { return }
                let cloud = PlexCloudClient(identity: self.auth.currentIdentity)
                let fetched = try await cloud.resources(token: resourceToken).map(PlexServer.init(resource:))
                guard generation == self.sessionGeneration, self.phase != .signedOut else { return }
                self.servers = fetched
                // Auto-select only when the lone result is not already the
                // active server: a runtime refresh (Settings Servers card)
                // would otherwise stop playback and reload the library for
                // nothing. Sign-in/picker contexts have no active server,
                // so their behavior is unchanged.
                if fetched.count == 1, let only = fetched.first,
                   only.id != self.activeServer?.id {
                    await self.selectServer(only)
                }
            } catch {
                guard generation == self.sessionGeneration else { return }
                self.signInError = error.localizedDescription
                self.serverListError = error.localizedDescription
            }
        }
    }

    // MARK: - Playback session helpers

    /// Active server/user scope tag for watch-state sync and download
    /// isolation: switches with the active Plex Home profile.
    var playbackScope: SyncScope {
        SyncScope(serverID: activeServer?.id ?? "none", userID: account?.id ?? "account")
    }

    // MARK: - Offline-aware session state (Phase 7)

    /// True while the sync engine reports no connectivity (offline launch or
    /// a network outage). UI surfaces switch to snapshot data on this flag.
    var isOffline: Bool { syncStatusModel.connectivity == .offline }

    /// A server client for sync work that survives an offline launch: the
    /// pinned base + token when a connection is live, else the cached base
    /// with the vault's token, else a sentinel base that fails as a
    /// transport error (requests never silently succeed).
    func offlineSyncClient() -> PlexServerClient { sessionClient() }

    /// Playback/decision client — the same selection as `offlineSyncClient`:
    /// playback rides the working connection, and offline it degrades to the
    /// vault-backed cached base where local-file playback takes over (Step 8).
    func playbackClient() -> PlexServerClient { sessionClient() }

    private func sessionClient() -> PlexServerClient {
        if let server = activeServer, let base = activeBaseURL ?? server.primaryBaseURL {
            let token = server.accessToken.flatMap { $0.isEmpty ? nil : $0 }
                ?? (try? tokenVault.token(forServer: server.id))
            if let token, !token.isEmpty {
                return PlexServerClient(baseURL: base, token: token, identity: auth.currentIdentity)
            }
        }
        // No usable session: fail fast and visibly as a transport error.
        return PlexServerClient(baseURL: URL(string: "https://offline.invalid")!,
                                token: "", identity: auth.currentIdentity)
    }

    func isLocalConnection(_ base: URL) -> Bool {
        guard let server = activeServer else { return true }
        if let match = server.connections.first(where: { URL(string: $0.uri) == base }) {
            return match.local
        }
        let host = base.host ?? ""
        return host.hasPrefix("192.168.") || host.hasPrefix("10.") || host.hasPrefix("172.")
    }

    private static let playbackSourcePolicyKey = "amberclad.playback.sourcePolicy"

    var playbackSourcePolicy: SourcePolicy {
        get { SourcePolicy(rawValue: defaults.string(forKey: Self.playbackSourcePolicyKey) ?? "") ?? .originalOnly }
        set { defaults.set(newValue.rawValue, forKey: Self.playbackSourcePolicyKey) }
    }

    /// Effective playback settings. The default is the verified original-part
    /// path; Plex HLS conversion is opt-in (experimental) and Dolby Vision is
    /// never transcoded. P7 policy stays `.convertToP81` (no `.hdr10Base`
    /// user setting shipped this phase; the planner/host option is tested).
    func playbackSettings(connectionLocal: Bool) -> PlaybackSettings {
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = playbackSourcePolicy
        settings.hlsLocation = connectionLocal ? "lan" : "wan"
        settings.p7Policy = .convertToP81
        // Subtitle language default (gap increment #8, 2026-12-30): the engine
        // auto-activates the best-matching subtitle track at the end of a load
        // (`LoadOptions.preferredSubtitleLanguages`, ISO 639-1/2 codes); an
        // explicit in-player selection or clear always overrides it.
        settings.preferredSubtitleLanguages =
            playerPreferences.preferredSubtitleLanguage.map { [$0] } ?? []
        return settings
    }

    // MARK: - Explicit watch-state intents (Step 11)

    /// Marks an item watched/unwatched through the durable outbox (explicit
    /// intent; never a direct server write). Optimistic: the engine writes the
    /// optimistic mirror immediately, the read path refreshes from it, and
    /// confirmation arrives through coordinator invalidation/status refresh.
    /// Failures surface in the Sync Status card + the existing toast idiom.
    func setWatched(ratingKey: String, watched: Bool, item: PlexMetadata? = nil,
                    then refresh: @escaping () async -> Void = {}) {
        let snapshot = item.map { HistoryItemSnapshot($0) }
        let generation = sessionGeneration
        let scope = playbackScope
        Task { [weak self] in
            guard let self, generation == self.sessionGeneration, self.playbackScope == scope else { return }
            let queued: Bool
            if watched {
                queued = await self.sync.markWatched(ratingKey: ratingKey, snapshot: snapshot, scope: scope)
            } else {
                queued = await self.sync.markUnWatched(ratingKey: ratingKey, snapshot: snapshot, scope: scope)
            }
            guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
            guard queued else {
                self.showToast("Sync is unavailable — could not save watch-state change", style: .error)
                return
            }
            self.watchStateRevision += 1
            await self.reloadMirrorOverrides()
            guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
            self.showToast(watched ? "Marked as watched" : "Marked as unwatched", style: .success)
            await refresh()
        }
    }

    /// Bulk explicit mark watched/unwatched for a show or season container:
    /// resolves episode leaves via `/library/metadata/{key}/children` (one
    /// extra hop through seasons for a show) and enqueues one explicit intent
    /// per leaf. Per-leaf outcomes/failures surface in Sync Status.
    func setWatched(container: PlexMetadata, watched: Bool,
                    then refresh: @escaping () async -> Void = {}) {
        let containerKey = container.ratingKey
        let containerLabel = container.title ?? "episodes"
        let generation = sessionGeneration
        let scope = playbackScope
        Task { [weak self] in
            guard let self, generation == self.sessionGeneration, self.playbackScope == scope else { return }
            do {
                let leaves = try await self.episodeLeaves(
                    forContainerKey: containerKey, generation: generation, scope: scope)
                guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
                guard !leaves.isEmpty else {
                    self.showToast("No episodes found to update", style: .info)
                    return
                }
                let intents: [WatchIntent] = leaves.map { leaf in
                    watched ? .markWatched(leaf.ratingKey, snapshot: HistoryItemSnapshot(leaf))
                            : .markUnwatched(leaf.ratingKey, snapshot: HistoryItemSnapshot(leaf))
                }
                let queued = await self.sync.enqueueExplicit(intents, scope: scope)
                guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
                guard queued else {
                    self.showToast("Sync is unavailable — could not save watch-state change", style: .error)
                    return
                }
                self.watchStateRevision += 1
                await self.reloadMirrorOverrides()
                guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
                let count = leaves.count
                self.showToast("Marking \(count) episode\(count == 1 ? "" : "s") \(watched ? "watched" : "unwatched")", style: .success)
                await refresh()
            } catch is CancellationError {
                return
            } catch {
                guard generation == self.sessionGeneration, self.playbackScope == scope else { return }
                self.showToast("Could not load \(containerLabel): \(PlexRedactor.redact(error.localizedDescription))", style: .error)
            }
        }
    }

    /// Episode leaves for a show or season container (children filtered to
    /// `type == "episode"`; shows resolve one level of seasons first). Every
    /// request is fenced to the session/scope that started the bulk action.
    private func episodeLeaves(forContainerKey key: String, generation: UInt64,
                               scope: SyncScope) async throws -> [PlexMetadata] {
        guard generation == sessionGeneration, playbackScope == scope else { throw CancellationError() }
        let (children, _) = try await serverRequest { try await $0.children(ratingKey: key) }
        guard generation == sessionGeneration, playbackScope == scope else { throw CancellationError() }
        let direct = WatchIntentPlanner.leaves(from: children)
        if !direct.isEmpty { return direct }
        let seasons = children.filter { $0.type == "season" }
        guard !seasons.isEmpty else { return [] }
        var leaves: [PlexMetadata] = []
        for season in seasons {
            guard generation == sessionGeneration, playbackScope == scope else { throw CancellationError() }
            let (seasonChildren, _) = try await serverRequest { try await $0.children(ratingKey: season.ratingKey) }
            guard generation == sessionGeneration, playbackScope == scope else { throw CancellationError() }
            leaves.append(contentsOf: WatchIntentPlanner.leaves(from: seasonChildren))
        }
        return leaves
    }

    // MARK: - Sync Status / History actions (Steps 12–13)

    func historyItems() async -> [HistoryEntry] {
        await sync.historyItems()
    }

    func clearLocalHistory() async {
        await sync.clearLocalHistory()
    }

    func removeHistoryEntry(id: Int64) async {
        await sync.deleteHistoryEntry(id: id)
    }

    /// "Refresh now" (Q11 resolution): the Settings Sync card's manual
    /// reconcile surface — `reconcile(.manualRefresh)` + Home reload. No ⌘R.
    func refreshSyncNow() async {
        await sync.manualRefresh()
        watchStateRevision += 1
        await loadHome()
    }

    func retrySyncRow(_ row: SyncRowSummary) async {
        await sync.retry(rowID: row.rowID)
        await reloadMirrorOverrides()
        watchStateRevision += 1
    }

    func discardSyncRow(_ row: SyncRowSummary) async {
        await sync.discard(rowID: row.rowID)
        await reloadMirrorOverrides()
        watchStateRevision += 1
    }

    func retryAllFailedSyncRows() async {
        await sync.retryAllFailedRows()
        await reloadMirrorOverrides()
        watchStateRevision += 1
    }

    /// Q14: explicit user-tapped reset of the sync database after the
    /// subsystem self-disabled (`.corrupt` / `.futureSchema`). Never
    /// automatic: deletes the DB file, recreates v1 migrations, recovers the
    /// active scope. Plex watch state is never touched.
    func resetSyncDatabase() async {
        if databaseResetID != nil {
            await databaseResetTask?.value
            return
        }
        let id = UUID()
        // Capture predecessors before publishing the reset task. Tasks scheduled
        // during the reset await this task instead, so the two chains cannot
        // wait on each other.
        let previousLifecycle = lifecycleTask
        let previousReset = sessionResetTask
        databaseResetID = id
        sessionGeneration &+= 1
        let generation = sessionGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performDatabaseReset(previousLifecycle: previousLifecycle,
                                            previousReset: previousReset,
                                            generation: generation)
        }
        databaseResetTask = task
        await task.value
        if databaseResetID == id {
            databaseResetID = nil
            databaseResetTask = nil
        }
    }

    private func performDatabaseReset(previousLifecycle: Task<Void, Never>?,
                                      previousReset: Task<Void, Never>?,
                                      generation: UInt64) async {
        await previousLifecycle?.value
        await previousReset?.value
        // All stores share amberclad.sqlite. Close their connections before
        // sync.resetStore deletes the file, then reopen/rewire every store so
        // downloads and watchlist do not retain unlinked database handles.
        await downloads.closeForDatabaseReset()
        await watchlist.closeForDatabaseReset()
        let reset = await sync.resetStore()
        let downloadsReady = await downloads.reopenStoreAfterReset()
        let watchlistReady = await watchlist.reopenStoreAfterReset()
        if reset, downloadsReady, watchlistReady {
            // A sign-out requested during the reset changes phase immediately
            // and queues sessionResetTask behind this task. A profile/server
            // switch advances the generation instead. In either case, do not
            // reactivate or reload the old session after that request.
            if phase == .ready && sessionResetTask == nil && generation == sessionGeneration {
                // Do not call activateDownloadsIfPossible here: a sign-out task
                // scheduled during the reset may own sessionResetTask and be
                // waiting for this reset task to finish.
                if let server = activeServer, let token = server.accessToken, !token.isEmpty,
                   let userID = account?.id {
                    await downloads.activate(scope: DownloadScope(serverID: server.id, userID: userID))
                    // Sign-out or a profile/server switch can land while the
                    // engine activation is suspended. Do not continue the old
                    // reset's success path after that newer transition.
                    guard phase == .ready, sessionResetTask == nil,
                          generation == sessionGeneration else { return }
                }
                await reloadMirrorOverrides()
                guard phase == .ready, sessionResetTask == nil,
                      generation == sessionGeneration else { return }
                watchStateRevision += 1
                syncHistoryRevision += 1
                showToast("Sync database and local caches reset", style: .success)
                await loadHome()
            }
        } else {
            // Failure reporting is also session-scoped: after sign-out or a
            // profile/server switch, do not show an old session's reset error.
            guard phase == .ready, sessionResetTask == nil,
                  generation == sessionGeneration else { return }
            let message = sync.storeError ?? downloads.storeError ?? watchlist.storeError
                ?? "Could not reset the shared local database"
            showToast(message, style: .error)
        }
    }
}
