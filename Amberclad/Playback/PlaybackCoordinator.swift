import AppKit
import AVFoundation
import Foundation
import Observation
import PlexKit
import PlaybackKit
import SyncKit

/// Coordinates one logical playback session: resolves the plan, drives the
/// single `PlaybackHost`, applies fallbacks and the stall watchdog, feeds the
/// watch-state sync actor, and publishes one UI snapshot.
@MainActor
@Observable
final class PlaybackCoordinator {
    enum StopReason {
        case userExited
        case scopeChange
        case terminated
        case replaced
    }

    // MARK: - Host / dependencies

    @ObservationIgnored let host = PlaybackHost()
    @ObservationIgnored weak var app: AppState?
    @ObservationIgnored private let sync: WatchSyncService
    /// Generation token of the current sync session (guards late calls).
    @ObservationIgnored private var syncToken: WatchSyncService.SessionToken?
    /// True while the loaded item is an extras clip: no watch-state session
    /// is started and every sync event is dropped (user decision 2026-12-31
    /// — trailers/extras are not library items and never hit the sync
    /// machinery, even via the background teardown's nil-token window).
    @ObservationIgnored private var syncSuppressed = false
    /// In-flight `stop` chain, awaited before a replacement session starts.
    @ObservationIgnored private var stopTask: Task<Void, Never>?

    // MARK: - Observable snapshot

    private(set) var active = false
    private(set) var launch: PlaybackLaunch?
    private(set) var item: PlexMetadata?
    private(set) var plan: PlaybackPlan?
    private(set) var usedPlan: EngineLoadPlan?
    private(set) var usedFallback = false
    private(set) var state: EnginePlaybackState = .idle
    private(set) var phase: EnginePhase = .idle
    /// Engine-reported presented format; `nil` until the engine actually
    /// reports one, so badges never claim an SDR/DV fallback before truth.
    private(set) var videoFormat: EngineVideoFormat?
    private(set) var videoRoute: EngineVideoRoute = .none
    private(set) var audioDelivery: EngineAudioDelivery = .none
    private(set) var firstFrameReady = false
    private(set) var isSeeking = false
    private(set) var isBuffering = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    private(set) var bufferedPosition: Double = 0
    private(set) var isPiPPossible = false
    private(set) var isPiPActive = false
    private(set) var badges: [String] = []
    private(set) var failure: PlaybackFailure?
    private(set) var failureStage: String?
    private(set) var startupProgress: Double?
    private(set) var startupStage: String?
    private(set) var audioTracks: [PlaybackHost.AudioTrackOption] = []
    private(set) var selectedAudioTrackIndex: Int?
    /// Subtitle tracks with honest labels (Step 6; Subtitles menu UI is Step 10).
    private(set) var subtitleTracks: [PlaybackHost.SubtitleTrackOption] = []
    /// Engine track id of the active subtitle track, nil when subtitles are off.
    private(set) var selectedSubtitleTrackIndex: Int?
    /// Decoded cues for the active subtitle track (presentation-only mirror).
    private(set) var subtitleCues: [EngineSubtitleCue] = []
    /// Overlay-model cues for the active track (Step 10 overlay consumes this).
    /// Remapped and formatted only when the engine publishes a new cue array
    /// (never per tick; huge ASS tracks stay cheap).
    private(set) var subtitleOverlayCues: [SubtitleCue] = []
    /// Bitmap payloads for the active track, keyed by cue id (PGS/VobSub).
    private(set) var subtitleCueImages: [Int: EngineSubtitleImage] = [:]
    /// Media chapters reported by the engine (Step 13 scrubber consumes this).
    private(set) var chapters: [EngineChapter] = []
    /// Engine-resident seekable ranges and rebuffer fill (diagnostics; Step 13 scrubber).
    private(set) var residentRanges: [ClosedRange<Double>] = []
    private(set) var rebufferProgress: Double?
    private(set) var eventLog: [String] = []
    private(set) var watchPolicy: WatchPolicy = WatchPolicy()
    /// Phase 6: the current session plays a downloaded local file (no server
    /// in the path). Derived from the live plan's source so version switches
    /// keep it honest.
    private(set) var isLocalPlayback = false
    private(set) var isRecovering = false
    private(set) var ended = false
    /// Set by the Playback menu (⌘I) or chrome to present the Playback Info sheet.
    var infoSheetRequested = false

    // MARK: - Subtitle search (gap increment #1, 2026-12-30)

    /// Phase of the in-player subtitle search panel.
    enum SubtitleSearchPhase: Equatable {
        case idle, loading, loaded, failed(String)
    }

    /// Per-candidate apply state, keyed by search-result id. Candidate ids are
    /// ephemeral (every search mints new ones), so the dict resets with each
    /// search; "already on the server" is re-derived by the open-scan.
    enum SubtitleApplyState: Equatable {
        /// Apply PUT in flight.
        case applying
        /// Server-side attach being polled (async, ~5 s observed).
        case installing
        /// Installed on the server from an earlier apply; not yet registered
        /// with this session's engine.
        case serverInstalled
        /// Registered as an engine external track (and selected).
        case installed
        case failed(String)
    }

    private(set) var subtitleSearchPhase: SubtitleSearchPhase = .idle
    private(set) var subtitleSearchResults: [PlexSubtitleSearchResult] = []
    /// Two-letter search language, seeded from the preferred subtitle language.
    private(set) var subtitleSearchLanguage: String = "en"
    private(set) var subtitleApplyStates: [Int: SubtitleApplyState] = [:]

    /// The chrome may offer "Search subtitles…": a server-backed movie or
    /// episode session (the provider covers movie + TV libraries; local
    /// downloads have no server in the path).
    var canSearchSubtitles: Bool {
        guard active, !isLocalPlayback, app?.activeServer != nil,
              let type = item?.type else { return false }
        return type == "movie" || type == "episode"
    }

    @ObservationIgnored private var subtitleSearchTask: Task<Void, Never>?
    @ObservationIgnored private var subtitleApplyTask: Task<Void, Never>?
    /// Candidate id of the in-flight apply (so a superseded apply can reset
    /// the previous row instead of leaving it stuck on a spinner).
    @ObservationIgnored private var subtitleApplyInFlightID: Int?
    /// Engine external track id → downloaded sidecar file (cleanup on removal
    /// and session reset).
    @ObservationIgnored private var externalSubtitleFiles: [Int: URL] = [:]
    /// Installed-stream id → engine external track id for streams already
    /// registered this session, so re-applying the same stream selects the
    /// existing track instead of minting a duplicate (shared-file hazard).
    @ObservationIgnored private var externalSubtitleTrackOwners: [Int: Int] = [:]

    // MARK: - Presentation facts (Phase 5; logging + diagnostics only)

    private(set) var presentationPhase: PlayerPresentationPhase = .hidden
    private(set) var presentationSurfaceRect: CGRect?
    private(set) var presentationShadowWeight: Double = 0
    private(set) var presentationBackdropOpacity: Double = 0
    /// Last few presentation transitions for the diagnostics PRESENTATION block.
    private(set) var presentationEvents: [String] = []
    /// Live display/power environment (Step 14): screen EDR/eligibility and
    /// Low Power Mode. Single source for Playback Info, the status chip and
    /// the diagnostics PRESENTATION block; observes screen/power
    /// notifications, never touches the engine session or sync.
    @ObservationIgnored let display = DisplayEnvironment()

    /// The one set of advisory inputs every surface derives from
    /// (`advisories`, Playback Info, the chrome chip, diagnostics). PiP is a
    /// session fact read here; display/power facts come from `display`.
    var advisoryInputs: PresentationAdvisoryInputs {
        PresentationAdvisoryInputs(
            engineFormat: videoFormat,
            route: videoRoute,
            planWarnings: plan?.warnings.map(\.message) ?? [],
            displayEligible: display.displayEligible,
            edrHeadroom: display.edrHeadroom,
            lowPowerMode: display.lowPowerMode,
            pipActive: isPiPActive,
            // `presentationState` intentionally unset: the pure compute never
            // reads it, and populating it here would keep a third state-label
            // mapping alive (the sheet renders its own human-readable label;
            // diagnostics use `presentationPhaseLabel`) with nothing
            // consuming it — a drift footgun.
            screenRecordingNote: DisplayEnvironment.screenRecordingNote
        )
    }

    /// Ordered advisory rows (via the pure `PresentationAdvisory.compute`)
    /// for Playback Info and the single chrome status chip. A computed
    /// property over the observable inputs, so Observation re-renders views
    /// whenever the environment (screen/power/eligibility), PiP, route,
    /// format, plan or presentation phase changes — no stale copy to fall
    /// out of step with diagnostics.
    var advisories: [Advisory] {
        PresentationAdvisory.compute(advisoryInputs)
    }

    // MARK: - Skip markers + Up Next (Step 11)

    /// Markers for the current item (intro / credits / other), sorted by start.
    private(set) var skipMarkers: [PlaybackMarker] = []
    /// Latest derived skip decision (throttled per engine clock tick).
    private(set) var skipDecision: SkipDecision = .none
    /// Skip availability for the current item (no markers / pass-gated / available).
    private(set) var skipAvailability: SkipAvailability = .noMarkers
    /// Active undo banner after a skip (auto-dismisses; once per marker).
    private(set) var skipBanner: SkipUndoBanner?
    /// Resolved next episode for the credits "Next Episode" pill and the ended
    /// card's "Next Episode" action (suggestion only: season children → next
    /// season → On Deck fallback; no play queue). Lifetime: cleared on failure,
    /// on a new session/stop (`resetSnapshot`), and when consumed by
    /// `playNextEpisode()`; it deliberately survives the natural-end
    /// transition so the ended card can still offer it after `.ended` (the
    /// skip pill itself stays suppressed — `evaluateSkip` holds `.none` once
    /// `ended`).
    private(set) var upNext: UpNextItem?
    /// Seconds remaining until Up Next autoplay fires (10...1); nil when no
    /// countdown is running. Autoplay is default-on with a 10-second countdown
    /// and a cancel on the Finished card (user decision 2026-12-30).
    private(set) var upNextAutoplayCountdown: Int?
    /// Current playback speed (gap increment #3). Per-session: every load resets
    /// to `PlaybackRates.normal` (user decision 2026-12-30).
    private(set) var playbackRate: Float = PlaybackRates.normal
    /// Current playback volume 0...1 (gap increment #3), persisted in
    /// `PlayerPreferences.volume` and re-asserted at every load.
    private(set) var volume: Float = 1.0
    /// Speed options for the chrome's speed menu, sized to the engine's current
    /// per-session cap (`maxSupportedRate`).
    var availableRates: [Float] { PlaybackRates.supported(maxRate: host.maxSupportedRate) }

    var isPlaying: Bool { state == .playing }
    /// Launch of the current (or most recent, until reset) session. Used by
    /// `AppState.restorePlayer()` to re-open the player route for the mini player.
    var currentLaunch: PlaybackLaunch? { launch }
    var title: String { item?.title ?? "" }
    var subtitle: String { item.map { NowPlayingMetadata.artistLine($0) ?? "" } ?? "" }
    var canSwitchVersion: Bool { candidateIndex + 1 < candidates.count }
    var canLowerQuality: Bool {
        // Only non-DV experimental conversion offers a server-side fallback;
        // Dolby Vision is never sent to a Plex video transcode.
        guard let plan else { return false }
        return plan.expected.isDolbyVision == false && candidateIndex + 1 < candidates.count
    }
    var isHLSPlan: Bool { usedPlan?.source.isPlexHLS == true }

    /// Active media/part indices of the live session (Step 9 version menu).
    private(set) var activeMediaIndex = 0
    private(set) var activePartIndex = 0

    /// Every playable media version/part of the current item, with the active
    /// one flagged for the Version menu.
    var availableVersions: [PlaybackVersionOption] {
        guard let item else { return [] }
        return PlaybackVersionListing.options(
            item: item, currentMediaIndex: activeMediaIndex, currentPartIndex: activePartIndex
        )
    }

    // MARK: - Private session state

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var sessionID = UUID()
    @ObservationIgnored private var candidates: [EngineLoadPlan] = []
    @ObservationIgnored private var candidateIndex = 0
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var syncChain: Task<Void, Never>?
    @ObservationIgnored private var isLoadingAttempt = false
    @ObservationIgnored private var syncStarted = false
    @ObservationIgnored private var wasSeeking = false
    @ObservationIgnored private var lastSyncedTime = 0.0
    @ObservationIgnored private var bufferingSent = false
    @ObservationIgnored private var previousState: EnginePlaybackState = .idle
    @ObservationIgnored private var watchdogLastTime = 0.0
    @ObservationIgnored private var watchdogLastChangeAt = Date()
    @ObservationIgnored private var recoveryStage = 0
    @ObservationIgnored private var currentClient: PlexServerClient?
    @ObservationIgnored private var sessionScope: SyncScope?
    @ObservationIgnored private var loadAttemptToken = UUID()
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    /// True when playback was playing at system sleep and should resume on wake.
    @ObservationIgnored private var wasPlayingBeforeSleep = false
    /// Skip bookkeeping for the live session (pure `SkipSession`) + throttle
    /// + async Up Next resolution and undo-banner dismiss tasks.
    @ObservationIgnored private var skipSession = SkipSession()
    @ObservationIgnored private var skipGate = SkipEvaluationGate()
    @ObservationIgnored private var upNextTask: Task<Void, Never>?
    @ObservationIgnored private var upNextAutoplayTask: Task<Void, Never>?
    /// Identity token for the running autoplay countdown: a superseded or
    /// externally cancelled run compares it before touching published state,
    /// so it can never clear a newer countdown (Step 1 verifier Minor 2).
    @ObservationIgnored private var upNextAutoplayEpoch = 0
    @ObservationIgnored private var skipBannerTask: Task<Void, Never>?

    /// Live version switch guard: while a replacement load opens inside the
    /// same logical session, engine clock resets (to 0) and engine state
    /// transitions are held back so no zero-position / duplicate session
    /// report is emitted (Step 9). Cleared at the new load's first frame.
    private struct VersionSwitchHold {
        var playhead: Double
        let resumePlayback: Bool
    }
    @ObservationIgnored private var versionSwitchHold: VersionSwitchHold?
    /// After the hold clears, ignores any delayed clock ticks still below the
    /// preserved playhead (one-time floor until the new clock reaches it).
    @ObservationIgnored private var versionSwitchFloor: Double?

    init(clientIdentifier: @escaping () -> String = { "amberclad" }, coordinator: SyncCoordinator) {
        self.sync = WatchSyncService(coordinator: coordinator, clientIdentifier: clientIdentifier)
    }

    func attach(app: AppState) {
        self.app = app
        display.start()
        // Gap increment #3: restore the persisted volume once at attach; the
        // engine remembers `desiredVolume` before any session, and every load
        // re-asserts it in `loadCandidate`.
        let restored = Float(app.playerPreferences.volume)
        host.volume = restored
        volume = restored
    }

    // MARK: - Start

    func start(_ launch: PlaybackLaunch) async {
        guard let app else { return }
        await endCurrentSessionForReplacement()

        generation &+= 1
        let gen = generation
        resetSnapshot()
        self.launch = launch
        active = true
        sessionID = UUID()

        let resolved = await resolvePlan(launch: launch, app: app, generation: gen)
        guard gen == generation, active else { return }
        guard let resolved else { return }
        // Extras clips never write watch state (user decision 2026-12-31).
        syncSuppressed = resolved.item.type == "clip"
        item = resolved.item
        plan = resolved.plan
        isLocalPlayback = isLocalSourcePlan(resolved.plan)
        activeMediaIndex = resolved.plan.mediaIndex
        activePartIndex = resolved.plan.partIndex
        watchPolicy = resolved.policy
        currentClient = resolved.client
        sessionScope = resolved.scope
        configureSkipSession(for: resolved.item)
        resolveUpNext(for: resolved.item, generation: gen)

        // Now Playing identity (artwork arrives asynchronously afterwards).
        host.setNowPlayingInfo(NowPlayingMetadata.make(
            item: resolved.item, artworkData: nil,
            durationSeconds: Double(resolved.item.duration ?? 0) / 1000
        ))
        queueArtwork(item: resolved.item, gen: gen, downloadID: launch.downloadID)

        let durationMs = resolved.item.duration ?? 0
        if !syncSuppressed {
            let historyItem = HistoryItemSnapshot(
                ratingKey: resolved.item.ratingKey,
                mediaType: resolved.item.type,
                title: resolved.item.title,
                seriesTitle: resolved.item.grandparentTitle,
                episodeCode: resolved.item.episodeCode,
                artworkKey: resolved.item.thumb ?? resolved.item.art,
                durationMs: resolved.item.duration
            )
            // Publish the token before the first await so stop/replacement can
            // address this exact session even while sync.start is suspended.
            let token = sync.prepare(sessionID: sessionID)
            syncToken = token
            let started = await sync.start(
                token: token,
                client: resolved.client,
                scope: resolved.scope,
                sessionID: sessionID,
                ratingKey: resolved.item.ratingKey,
                durationMs: durationMs,
                startTimeMs: Int(resolved.plan.load.startPosition * 1000),
                viewCountAtStart: resolved.item.viewCount,
                policy: resolved.policy,
                markers: PlaybackMarkers.markers(from: resolved.item),
                historyItem: historyItem
            )
            guard started, gen == generation, active, syncToken == token else {
                // The adapter also cleans up a beginSession that completed after
                // invalidation; this stop is a idempotent backstop for the race.
                await sync.stop(timeMs: 0, token: token)
                if syncToken == token { syncToken = nil }
                return
            }
        }

        candidates = [resolved.plan.load] + resolved.plan.fallbacks
        candidateIndex = 0
        recomputeBadges()

        startEventPump(generation: gen)
        startWatchdog(generation: gen)
        await loadCandidate(0, generation: gen)
    }

    private struct ResolvedPlan {
        var item: PlexMetadata
        var plan: PlaybackPlan
        var policy: WatchPolicy
        var client: PlexServerClient
        var scope: SyncScope
    }

    private func resolvePlan(launch: PlaybackLaunch, app: AppState, generation gen: Int) async -> ResolvedPlan? {
        // Phase 6 (offline playback): a launch carrying a download id plays
        // the downloaded file through the same engine path — the snapshot's
        // item/facts/policy come from the record; the server is never
        // contacted.
        if launch.downloadID != nil {
            return await resolveDownloadPlan(launch: launch, app: app, generation: gen)
        }
        let fetched: PlexMetadata
        do {
            fetched = try await app.serverRequest { try await $0.fullItem(ratingKey: launch.ratingKey) }
        } catch {
            if gen == generation {
                presentPlanningFailure("Could not load this title from Plex: \(PlexRedactor.redact(error.localizedDescription))")
            }
            return nil
        }
        guard gen == generation else { return nil }
        guard let server = app.activeServer, let token = server.accessToken, !token.isEmpty,
              let base = app.activeBaseURL else {
            presentPlanningFailure("The Plex server connection is not available.")
            return nil
        }
        let identity = app.auth.currentIdentity
        let local = app.isLocalConnection(base)
        let settings = app.playbackSettings(connectionLocal: local)

        // Server watch-completion prefs (best effort; defaults 90 % / behaviour 3).
        let policy: WatchPolicy
        if let prefs = try? await app.serverRequest({ try await $0.serverPrefs() }) {
            policy = WatchPolicy(prefs: prefs)
        } else {
            policy = WatchPolicy()
        }
        guard gen == generation else { return nil }

        // Effective resume position (Step 8): the merge of server metadata,
        // the local mirror and pending local mutations. A pending local
        // position or a local-only short-stop resume is carried as
        // `startAtMs`; From Beginning and explicit start points still win.
        let effectiveState = app.effectiveWatchState(for: fetched)
        // m16: a pending explicit unwatch owns the key; never resume from the
        // stale server position while it is in flight.
        let pendingUnwatch = app.hasPendingExplicitUnwatch(forKey: fetched.ratingKey)
        var effectiveLaunch = launch
        if !pendingUnwatch, !launch.startFromBeginning, launch.startAtMs == nil,
           effectiveState.positionMs > 0 {
            let duration = fetched.duration ?? 0
            if duration <= 0 || effectiveState.positionMs < duration {
                effectiveLaunch.startAtMs = effectiveState.positionMs
                if effectiveState.isLocalOnlyPosition {
                    logEvent("resume local-only \(effectiveState.positionMs)ms")
                }
            }
        }

        // Decision pre-check: only when the non-default conversion mode is on
        // and the item is NOT Dolby Vision (DV is never transcoded).
        var decision: DecisionOutcome?
        let mediaIndex = launch.mediaIndex ?? 0
        let partIndex = launch.partIndex ?? 0
        let facts = ExpectedMediaFacts.project(fetched, mediaIndex: mediaIndex, partIndex: partIndex)
        if settings.sourcePolicy == .allowPlexConversion, !facts.isDolbyVision {
            let offset = PlaybackPlanner.startPosition(item: fetched, launch: effectiveLaunch)
            do {
                let response = try await app.serverRequest {
                    try await $0.decision(ratingKey: fetched.ratingKey, mediaIndex: mediaIndex,
                                          partIndex: partIndex, mode: .legacy,
                                          params: PlexDecisionParams(location: settings.hlsLocation,
                                                                     offsetSeconds: offset))
                }
                decision = PlaybackDecisionContract.evaluate(verdict: DecisionVerdict(response: response), facts: facts)
                logEvent("decision=\(decision?.label ?? "?")")
            } catch {
                decision = nil
                logEvent("decision fetch failed")
            }
        }
        guard gen == generation else { return nil }

        let alternates = server.candidateConnections
            .compactMap { URL(string: $0.uri) }
            .filter { $0 != base }
        let input = PlaybackPlanInput(
            item: fetched,
            baseURL: base,
            headers: RedactedHeaders([:]),
            identity: identity,
            token: token,
            launch: effectiveLaunch,
            settings: settings,
            relayConnection: false,
            remoteConnection: !local,
            decision: decision,
            alternateBaseURLs: alternates
        )
        do {
            let planned = try PlaybackPlanner.plan(input: input)
            let client = PlexServerClient(baseURL: base, token: token, identity: identity)
            let scope = app.playbackScope
            return ResolvedPlan(item: fetched, plan: planned, policy: policy, client: client, scope: scope)
        } catch {
            presentPlanningFailure("This title has no playable media: \(error.localizedDescription)")
            return nil
        }
    }

    /// Phase 6 (offline playback): resolve a launch that carries a download
    /// id. The record's snapshot is immutable (built at enqueue), so the item,
    /// media facts and watch policy all come from it — no server prefs, no
    /// decision verdict, no fallbacks. The file must exist and be playable
    /// right now; the sync client is the offline-aware selection (watch-state
    /// rows queue locally and flush on reconnect).
    private func resolveDownloadPlan(launch: PlaybackLaunch, app: AppState, generation gen: Int) async -> ResolvedPlan? {
        guard let downloadID = launch.downloadID else { return nil }
        // Store-direct lookup: works with the engine inactive (offline
        // launch), where the live feed would be empty.
        guard let record = await app.downloads.storeRecord(id: downloadID) else {
            presentPlanningFailure("This download is no longer available.")
            return nil
        }
        guard record.isPlayable, let url = app.downloads.playableURL(for: record) else {
            presentPlanningFailure("The downloaded file is missing or unavailable.")
            return nil
        }
        guard gen == generation else { return nil }
        let item = record.snapshot.item
        let facts = ExpectedMediaFacts.project(item, mediaIndex: record.mediaIndex,
                                               partIndex: record.partIndex)
        // Offline: the snapshot's watch policy (captured at enqueue) is the
        // only policy — live `serverPrefs` would need the server.
        let policy = WatchPolicy(thresholdPercent: record.snapshot.watchPolicy.thresholdPercent,
                                 playedAtBehaviour: record.snapshot.watchPolicy.playedAtBehaviour)
        let settings = app.playbackSettings(connectionLocal: true)
        let offset = PlaybackPlanner.startPosition(item: item, launch: launch)
        let planned = PlaybackPlanner.localFile(
            url: url, settings: settings, startPosition: offset,
            item: item, facts: facts,
            ratingKey: item.ratingKey, mediaIndex: record.mediaIndex, partIndex: record.partIndex)
        logEvent("download playback \(item.ratingKey) — \(url.lastPathComponent)")
        return ResolvedPlan(item: item, plan: planned, policy: policy,
                            client: app.playbackClient(), scope: app.playbackScope)
    }

    /// A plan whose primary source is a local file (Phase 6 offline playback).
    private func isLocalSourcePlan(_ plan: PlaybackPlan) -> Bool {
        if case .localFile = plan.load.source { return true }
        return false
    }

    private func queueArtwork(item: PlexMetadata, gen: Int, downloadID: String? = nil) {
        artworkTask?.cancel()
        let path = item.thumb ?? item.art
        artworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var data: Data?
            if let downloadID, let app = self.app {
                // Offline playback: captured artwork comes from the download's
                // root — the live loader needs the server.
                if let record = await app.downloads.storeRecord(id: downloadID) {
                    data = app.downloads.artworkData(for: record)
                }
            }
            if data == nil, let app = self.app {
                data = await app.artworkData(path: path)
            }
            guard let data else { return }
            guard gen == self.generation, self.active, self.item?.ratingKey == item.ratingKey else { return }
            let durationSeconds = Double(item.duration ?? 0) / 1000
            self.host.setNowPlayingInfo(NowPlayingMetadata.make(item: item, artworkData: data,
                                                                 durationSeconds: durationSeconds))
        }
    }

    private func presentPlanningFailure(_ message: String) {
        failure = PlaybackFailure(kind: "planningFailed", message: message)
        failureStage = "plan"
        state = .error(message)
    }

    // MARK: - Loading + fallback ladder

    private func loadCandidate(_ index: Int, generation gen: Int) async {
        guard gen == generation, active, candidates.indices.contains(index) else { return }
        candidateIndex = index
        let candidate = candidates[index]
        usedPlan = candidate
        usedFallback = index > 0
        failure = nil
        failureStage = nil
        ended = false
        firstFrameReady = false
        startupProgress = 0
        startupStage = "starting"
        isLoadingAttempt = true
        let token = UUID()
        loadAttemptToken = token
        logEvent("load[\(index)] \(candidate.source.kindLabel) start=\(String(format: "%.1f", candidate.startPosition))")
        do {
            let probeDuration = try await host.load(candidate)
            guard gen == generation, loadAttemptToken == token else { return }
            if let probeDuration, probeDuration > 0, duration <= 0 { duration = probeDuration }
            isLoadingAttempt = false
            // Gap increment #3: per-session speed reset + persisted volume
            // re-assert. Every engine load starts at 1.0×; keep the published
            // state and the host in agreement for this session leg.
            host.setRate(PlaybackRates.normal)
            playbackRate = PlaybackRates.normal
            if let app {
                let restored = Float(app.playerPreferences.volume)
                host.volume = restored
                volume = restored
            }
        } catch is CancellationError {
            guard gen == generation, loadAttemptToken == token else { return }
            isLoadingAttempt = false
        } catch {
            guard gen == generation, loadAttemptToken == token else { return }
            isLoadingAttempt = false
            logEvent("load[\(index)] failed: \(PlexRedactor.redact(error.localizedDescription))")
            await handleLoadFailure(PlaybackFailure(kind: "loadFailed",
                                                    message: error.localizedDescription,
                                                    videoRoute: videoRoute, phase: phase),
                                    failingIndex: index, token: token, generation: gen)
        }
    }

    private func handleLoadFailure(_ failure: PlaybackFailure, failingIndex: Int, token: UUID,
                                   generation gen: Int) async {
        guard gen == generation, active, token == loadAttemptToken else { return }
        await closeTranscodeIfNeeded(for: candidates.indices.contains(failingIndex) ? candidates[failingIndex] : nil)
        if failingIndex + 1 < candidates.count {
            logEvent("falling back to candidate \(failingIndex + 1)")
            await loadCandidate(failingIndex + 1, generation: gen)
        } else {
            terminalFailure(failure, stage: "load")
        }
    }

    private func terminalFailure(_ failure: PlaybackFailure, stage: String) {
        self.failure = failure
        self.failureStage = stage
        isLoadingAttempt = false
        isRecovering = false
        enqueueSync(.buffering(true, timeMs: Int(currentTime * 1000)))
        // The held preserved playhead stays (never zero); drop the switch guard
        // so later state/clock events of the failed load behave normally.
        versionSwitchHold = nil
        versionSwitchFloor = nil
        clearSkipAffordances()
        logEvent("terminal failure kind=\(failure.kind)")
    }

    /// User pressed Try Again: reload the current candidate from its plan.
    func retry() {
        guard active else {
            if let launch { Task { await start(launch) } }
            return
        }
        if failureStage == "plan" {
            if let launch { Task { await start(launch) } }
            return
        }
        let gen = generation
        failure = nil
        failureStage = nil
        ended = false
        if candidateIndex >= candidates.count { candidateIndex = 0 }
        Task { await loadCandidate(candidateIndex, generation: gen) }
    }

    /// Switch Version / Lower Quality: advance to the next ranked plan while
    /// preserving the live playhead and the logical session (same guarded
    /// switch path as the Version menu — no duplicate started/stopped, no
    /// zero-position report).
    func switchToFallback() {
        guard active, candidateIndex + 1 < candidates.count else { return }
        let gen = generation
        let next = candidateIndex + 1
        let previous = usedPlan
        let preserved = preservedPlayhead()
        let resumePlayback = state == .playing
        failure = nil
        failureStage = nil
        ended = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.closeTranscodeIfNeeded(for: previous)
            guard gen == self.generation, self.active,
                  self.candidates.indices.contains(next) else { return }
            let actual = max(preserved, self.preservedPlayhead())
            self.beginVersionSwitchHold(playhead: actual, resumePlayback: resumePlayback)
            self.currentTime = actual
            self.candidates[next].startPosition = actual
            await self.loadCandidate(next, generation: gen)
        }
    }

    /// Switches the live session onto a selected media version/part (Step 9
    /// Version menu). Preserves the logical session, sync token, play-intent
    /// and playhead; emits no `started`/`stopped` and no zero-position report.
    /// Dolby Vision policy is unchanged: the planner never routes DV to a
    /// Plex video transcode.
    func switchToVersion(mediaIndex: Int, partIndex: Int = 0) {
        guard active, !ended, let item, let app else { return }
        guard mediaIndex != activeMediaIndex || partIndex != activePartIndex else { return }
        guard PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: mediaIndex,
            partIndex: partIndex, playheadSeconds: max(0, currentTime)
        ) != nil else { return }
        let gen = generation
        let resumePlayback = state == .playing
        let requestedPlayhead = preservedPlayhead()
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let planned = await self.resolveVersionPlan(
                item: item, app: app, mediaIndex: mediaIndex, partIndex: partIndex,
                playhead: requestedPlayhead, generation: gen
            ) else {
                self.logEvent("version switch unavailable media=\(mediaIndex) part=\(partIndex)")
                return
            }
            guard self.generation == gen, self.active, !self.ended else { return }
            await self.applyVersionSwitch(
                plan: planned, mediaIndex: planned.mediaIndex, partIndex: planned.partIndex,
                preservedPlayhead: max(requestedPlayhead, self.preservedPlayhead()),
                resumePlayback: resumePlayback, generation: gen
            )
        }
    }

    /// Current playhead clamped to the known duration. Uses the engine clock
    /// when it is ahead of the last published `.time` sample so a switch right
    /// after a seek keeps the exact position.
    private func preservedPlayhead() -> Double {
        let captured = max(currentTime, host.currentTime)
        let bounded = captured.isFinite ? max(0, captured) : 0
        if duration > 0 { return min(bounded, duration) }
        return bounded
    }

    private func beginVersionSwitchHold(playhead: Double, resumePlayback: Bool) {
        versionSwitchHold = VersionSwitchHold(playhead: max(0, playhead),
                                              resumePlayback: resumePlayback)
        versionSwitchFloor = nil
    }

    /// Plans a selected version with the same policy/DV rules as the initial
    /// plan: decision pre-check only in the experimental conversion mode and
    /// never for Dolby Vision (the planner also blocks DV transcodes).
    private func resolveVersionPlan(item: PlexMetadata, app: AppState,
                                    mediaIndex: Int, partIndex: Int,
                                    playhead: Double, generation gen: Int) async -> PlaybackPlan? {
        guard let launch = PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: mediaIndex,
            partIndex: partIndex, playheadSeconds: playhead
        ) else { return nil }
        guard let server = app.activeServer, let token = server.accessToken, !token.isEmpty,
              let base = app.activeBaseURL else { return nil }
        let identity = app.auth.currentIdentity
        let local = app.isLocalConnection(base)
        let settings = app.playbackSettings(connectionLocal: local)

        var decision: DecisionOutcome?
        let facts = ExpectedMediaFacts.project(item, mediaIndex: mediaIndex, partIndex: partIndex)
        if settings.sourcePolicy == .allowPlexConversion, !facts.isDolbyVision {
            let offset = PlaybackPlanner.startPosition(item: item, launch: launch)
            do {
                let response = try await app.serverRequest {
                    try await $0.decision(ratingKey: item.ratingKey, mediaIndex: mediaIndex,
                                          partIndex: partIndex, mode: .legacy,
                                          params: PlexDecisionParams(location: settings.hlsLocation,
                                                                     offsetSeconds: offset))
                }
                decision = PlaybackDecisionContract.evaluate(
                    verdict: DecisionVerdict(response: response), facts: facts
                )
                logEvent("decision=\(decision?.label ?? "?")")
            } catch {
                decision = nil
                logEvent("decision fetch failed")
            }
        }
        guard gen == generation else { return nil }

        let alternates = server.candidateConnections
            .compactMap { URL(string: $0.uri) }
            .filter { $0 != base }
        let input = PlaybackPlanInput(
            item: item, baseURL: base, headers: RedactedHeaders([:]),
            identity: identity, token: token, launch: launch, settings: settings,
            relayConnection: false, remoteConnection: !local,
            decision: decision, alternateBaseURLs: alternates
        )
        do {
            return try PlaybackPlanner.plan(input: input)
        } catch {
            logEvent("version plan failed: \(PlexRedactor.redact(error.localizedDescription))")
            return nil
        }
    }

    private func applyVersionSwitch(plan newPlan: PlaybackPlan, mediaIndex: Int, partIndex: Int,
                                    preservedPlayhead: Double, resumePlayback: Bool,
                                    generation gen: Int) async {
        guard gen == generation, active, !ended else { return }
        let previous = usedPlan
        await closeTranscodeIfNeeded(for: previous)
        guard gen == generation, active, !ended else { return }
        let actual = max(preservedPlayhead, self.preservedPlayhead())
        beginVersionSwitchHold(playhead: actual, resumePlayback: resumePlayback)
        // The new version's subtitle cues stream in after its first frame;
        // clear the previous version's mirrors so the overlay can never draw
        // stale cues against the preserved playhead during the swap.
        clearSubtitleCueMirrors()
        currentTime = actual
        var adjusted = newPlan
        adjusted.load.startPosition = actual
        adjusted.fallbacks = adjusted.fallbacks.map { candidate in
            var copy = candidate
            copy.startPosition = actual
            return copy
        }
        plan = adjusted
        isLocalPlayback = isLocalSourcePlan(adjusted)
        activeMediaIndex = mediaIndex
        activePartIndex = partIndex
        failure = nil
        failureStage = nil
        ended = false
        candidates = [adjusted.load] + adjusted.fallbacks
        recomputeBadges()
        logEvent("version switch media=\(mediaIndex) part=\(partIndex) at=\(String(format: "%.1f", actual))")
        await loadCandidate(0, generation: gen)
    }

    private func closeTranscodeIfNeeded(for plan: EngineLoadPlan?) async {
        guard let plan, let session = plan.transcodeSessionID, let client = currentClient else { return }
        await client.stopTranscode(sessionID: session)
    }

    // MARK: - Event pump

    private func startEventPump(generation gen: Int) {
        eventTask?.cancel()
        // A fresh per-session stream: the previous session's cancelled
        // consumer can never terminate this one (AsyncStream is
        // single-consumer and dies with its consumer).
        let stream = host.beginSession()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.generation == gen else { break }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case .state(let newState):
            let old = previousState
            previousState = newState
            state = newState
            if versionSwitchHold != nil {
                // Replacement load in flight within the same logical session:
                // never emit resumed/paused for the swapped engine session. A
                // real `ended` (e.g. the new version is shorter than the
                // preserved playhead) still reports, and a session whose very
                // first playable frame arrives after the switch still reports
                // its one and only `started`.
                if newState == .ended {
                    versionSwitchHold = nil
                    versionSwitchFloor = nil
                    enqueueSync(.ended(timeMs: Int((duration > 0 ? duration : currentTime) * 1000)))
                } else if newState == .playing, !syncStarted {
                    syncStarted = true
                    enqueueSync(.started)
                }
            } else if newState == .playing {
                if !syncStarted {
                    syncStarted = true
                    enqueueSync(.started)
                } else if old != .playing {
                    enqueueSync(.resumed(timeMs: Int(currentTime * 1000)))
                }
            } else if newState == .paused {
                enqueueSync(.paused(timeMs: Int(currentTime * 1000)))
            } else if newState == .ended {
                enqueueSync(.ended(timeMs: Int((duration > 0 ? duration : currentTime) * 1000)))
            }
            logEvent("state=\(newState)")
            if newState == .playing {
                // Resuming after pause/seek: let a suppressed auto-skip or a
                // newly active marker evaluate immediately.
                evaluateSkip(force: true)
            }

        case .phase(let newPhase):
            phase = newPhase
            switch newPhase {
            case .rebuffering, .stalled:
                if syncStarted, !bufferingSent, versionSwitchHold == nil {
                    bufferingSent = true
                    enqueueSync(.buffering(true, timeMs: Int(currentTime * 1000)))
                }
            case .playing:
                if bufferingSent {
                    bufferingSent = false
                    enqueueSync(.buffering(false, timeMs: Int(currentTime * 1000)))
                }
                isRecovering = false
            default:
                break
            }

        case .time(let seconds):
            if versionSwitchHold != nil {
                // Hold the preserved playhead while the replacement load opens
                // and the engine clock resets through 0.
                return
            }
            if let floor = versionSwitchFloor {
                if seconds < floor { return }
                versionSwitchFloor = nil
            }
            currentTime = seconds
            bufferedPosition = host.bufferedPosition
            if syncStarted, state == .playing, !isBuffering, failure == nil {
                let ms = Int(seconds * 1000)
                if abs(seconds - lastSyncedTime) >= 0.5 {
                    lastSyncedTime = seconds
                    enqueueSync(.progress(timeMs: ms))
                }
            }
            // Throttled skip derivation: pill on window entry, auto-skip once
            // per marker (never a loop; `SkipSession` records the marker before
            // the ordinary `seek(to:)`).
            evaluateSkip(force: false)

        case .duration(let seconds):
            if seconds > 0 {
                duration = seconds
                if var hold = versionSwitchHold, hold.playhead > seconds {
                    hold.playhead = max(0, seconds - 0.25)
                    versionSwitchHold = hold
                }
                if let floor = versionSwitchFloor, floor > seconds {
                    versionSwitchFloor = max(0, seconds - 0.25)
                }
            }

        case .videoFormat(let format):
            videoFormat = format
            recomputeBadges()
            logEvent("format=\(format.rawValue)")

        case .startup(let progress, let stage):
            // Engine startup truth; only meaningful before the first frame.
            if !firstFrameReady {
                if let progress { startupProgress = progress }
                if let stage { startupStage = stage }
                if progress == nil, stage == nil {
                    // Engine cleared startup progress (load superseded or
                    // ended): never linger on a stale stage from an earlier
                    // load attempt.
                    startupProgress = nil
                    startupStage = "starting"
                }
            }

        case .videoRoute(let route):
            videoRoute = route
            recomputeBadges()
            logEvent("route=\(route.rawValue)")

        case .audioDelivery(let delivery):
            audioDelivery = delivery
            recomputeBadges()
            logEvent("delivery=\(delivery.rawValue)")
            if delivery == .droppedNoPipeline {
                logEvent("audio dropped — demoting")
            }

        case .firstFrameReady(let ready):
            firstFrameReady = ready
            if ready {
                isLoadingAttempt = false
                startupProgress = 1
                startupStage = "presenting"
                watchdogLastTime = host.currentTime
                watchdogLastChangeAt = Date()
                recoveryStage = 0
                audioTracks = host.audioTrackOptions()
                subtitleTracks = host.subtitleTrackOptions(burnedIn: subtitlesBurnedIn)
                chapters = host.snapshot().activeChapters
                if let hold = versionSwitchHold {
                    // The replacement version has presented its first frame at
                    // the preserved playhead: release the hold and keep a
                    // one-time floor so a delayed pre-position clock tick can
                    // never regress the reported position to zero.
                    versionSwitchHold = nil
                    currentTime = hold.playhead
                    versionSwitchFloor = hold.playhead > 0.75
                        ? max(0, hold.playhead - 0.75) : nil
                    if !hold.resumePlayback { host.pause() }
                }
                // Refresh skip affordances against the new load's clock.
                evaluateSkip(force: true)
            }
            logEvent("firstFrame=\(ready)")

        case .subtitleTracksChanged:
            subtitleTracks = host.subtitleTrackOptions(burnedIn: subtitlesBurnedIn)

        case .subtitleTrackSelected(let index):
            // Engine-initiated track change (or clear): drop the previous
            // track's mirrors; the new track's `.subtitleCuesChanged` follows
            // and rebuilds them.
            if index != selectedSubtitleTrackIndex { clearSubtitleCueMirrors() }
            selectedSubtitleTrackIndex = index

        case .subtitleCuesChanged:
            // Subtitle cues are presentation-only: copying them here has no
            // sync side effects (no timeline/scrobble/heartbeat changes).
            let cues = host.currentSubtitleCues
            subtitleCues = cues
            subtitleOverlayCues = SubtitleCueMapping.overlayCues(from: cues)
            subtitleCueImages = Dictionary(
                cues.compactMap { cue in cue.image.map { (cue.id, $0) } },
                uniquingKeysWith: { _, new in new }
            )

        case .chaptersChanged:
            chapters = host.snapshot().activeChapters

        case .residentRangesChanged(let ranges):
            residentRanges = ranges

        case .rebufferProgressChanged(let progress):
            rebufferProgress = progress

        case .seeking(let seeking):
            let was = wasSeeking
            wasSeeking = seeking
            isSeeking = seeking
            if was && !seeking, syncStarted, versionSwitchHold == nil {
                watchdogLastTime = host.currentTime
                watchdogLastChangeAt = Date()
                enqueueSync(.seeked(timeMs: Int(host.currentTime * 1000)))
            }
            if was && !seeking {
                // A user seek that landed inside a marker (ask → pill, auto →
                // once-per-marker skip) evaluates once the seek settles.
                evaluateSkip(force: true)
            }

        case .buffering(let buffering):
            isBuffering = buffering

        case .audioTracksChanged:
            audioTracks = host.audioTrackOptions()

        case .audioTrackSelected(let index):
            selectedAudioTrackIndex = index

        case .error(let error):
            logEvent("error=\(error.kind)")
            guard failure == nil, active else { return }
            let gen = generation
            let token = loadAttemptToken
            Task { [weak self] in
                guard let self else { return }
                await self.handleLoadFailure(error, failingIndex: self.candidateIndex, token: token,
                                             generation: gen)
            }

        case .ended:
            versionSwitchHold = nil
            versionSwitchFloor = nil
            ended = true
            // Only the in-playback skip surface is dropped here: the resolved
            // Up Next suggestion (and any in-flight resolution) stays so the
            // ended card can offer "Next Episode" / `N` after the natural end.
            // The credits pill still cannot reappear: `evaluateSkip` publishes
            // `.none` whenever `ended` is true.
            clearSkipPresentation()
            enqueueSync(.ended(timeMs: Int((duration > 0 ? duration : currentTime) * 1000)))
            logEvent("ended")
            // Gap increment #2: start the Up Next autoplay countdown (default on,
            // 10 s) when a next episode is resolved; the Finished card cancels.
            startUpNextAutoplayIfNeeded()

        case .pipPossible(let possible):
            isPiPPossible = possible

        case .pipActive(let active):
            isPiPActive = active
            recomputeBadges()

        case .pip(let pipEvent):
            logEvent("pip=\(pipEvent)")
            if case .failedToStart(let message) = pipEvent {
                app?.showToast("Picture in Picture failed: \(message)", style: .error)
            }

        case .engineUnavailable(let message):
            terminalFailure(PlaybackFailure(kind: "engineUnavailable", message: message), stage: "engine")
        }
    }

    private func recomputeBadges() {
        guard let plan else {
            badges = []
            return
        }
        badges = PlaybackBadges.compute(plan: plan, engineFormat: videoFormat, route: videoRoute,
                                        audioDelivery: audioDelivery, isPiP: isPiPActive)
    }

    private func logEvent(_ text: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        eventLog.append("\(stamp) \(text)")
        if eventLog.count > 80 { eventLog.removeFirst(eventLog.count - 80) }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    // MARK: - Sync dispatch (ordered)

    private func enqueueSync(_ event: PlaybackSyncEvent) {
        // Clip sessions suppress every event, not just the session start —
        // a stale background teardown must never receive them either.
        guard !syncSuppressed else { return }
        let previous = syncChain
        let sync = self.sync
        let token = syncToken
        syncChain = Task {
            await previous?.value
            await sync.handle(event, token: token)
        }
    }

    // MARK: - Transport controls

    func togglePlayPause() {
        guard active, failure == nil else { return }
        host.togglePlayPause()
    }

    func play() { host.play() }
    func pause() { host.pause() }

    /// Cache-backed scrub preview still at the given session/display second.
    /// Delegates to AetherEngine's `scrubThumbnail`; `nil` shows the
    /// time/chapter tooltip without an image.
    func scrubPreviewImage(at seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        guard active, duration > 0 else { return nil }
        return await host.scrubThumbnail(at: seconds, maxWidth: maxWidth)
    }

    /// Releases scrub-preview decoders when the hovered/dragged preview closes.
    func endScrubPreview() async {
        guard active else { return }
        await host.releaseScrubPreview()
    }

    func seek(to seconds: Double) {
        guard active else { return }
        let limit = duration > 0 ? duration : seconds
        let target = min(max(0, seconds), limit)
        currentTime = target
        Task { [weak self] in await self?.host.seek(to: target) }
        // Skip affordances follow the optimistic playhead immediately (pill
        // appears/clears at the new position); auto-skip is deliberately not
        // triggered from a seek so seeks never chain — engine ticks run it.
        skipGate.reset()
        evaluateSkip(force: true, allowAutoSkip: false)
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    // MARK: - Skip pill + undo + Next Episode (Step 11)

    /// Skips the active intro/credits marker (Skip pill button or ⇧S): records
    /// the marker skipped, arms the once-per-marker undo banner, and issues a
    /// normal `seek(to:)` to `PlaybackMarkers.skipTargetMs(for:durationMs:)`
    /// (the existing seek/timeline path — never a scrobble or completion by
    /// itself). Honors availability (`canSkip`) and the marker kind's policy
    /// (`.off` never performs).
    func skipActiveMarker() {
        guard active, failure == nil, !ended, versionSwitchHold == nil else { return }
        let now = Self.monotonicNow
        let ms = Int(max(currentTime, 0) * 1000)
        refreshSkipContext(atMs: ms)
        guard let target = skipSession.manualSkipTarget(at: now) else {
            evaluateSkip(force: true, allowAutoSkip: false)
            return
        }
        let kind = PlaybackMarkers.activeMarker(atMs: ms, in: skipMarkers)?.kind.logName ?? "marker"
        logSkip("manual kind=\(kind) fromMs=\(ms) targetMs=\(target)")
        publishSkipDecision(.none)
        publishSkipBanner()
        seek(to: Double(target) / 1000)
    }

    /// Undoes the last skip: seeks back to the pre-skip playhead once and
    /// dismisses the banner. The marker stays recorded as skipped this session
    /// so an auto policy never re-skips after the undo seek lands back inside.
    func undoSkip() {
        guard active, failure == nil, !ended else { return }
        let now = Self.monotonicNow
        guard let previousMs = skipSession.undo(at: now) else {
            publishSkipBanner()
            return
        }
        skipBannerTask?.cancel()
        skipBannerTask = nil
        skipBanner = nil
        logSkip("undo toMs=\(previousMs)")
        seek(to: Double(previousMs) / 1000)
        evaluateSkip(force: true, allowAutoSkip: false)
    }

    /// Dismisses the undo banner (auto-dismiss timer or explicit call).
    func dismissSkipBanner() {
        skipBannerTask?.cancel()
        skipBannerTask = nil
        skipSession.dismissBanner()
        skipBanner = nil
    }

    /// Honest availability for the "Next Episode" menu item (Step 13): the
    /// same guard `playNextEpisode()` itself applies — a live session, no
    /// failure, not mid version switch, and a resolved next episode (the
    /// ended card's resolved `upNext` counts; nothing else offers a dead
    /// button).
    var canPlayNextEpisode: Bool {
        active && failure == nil && versionSwitchHold == nil && upNext != nil
    }

    /// "Next Episode" (credits pill, ended-card primary action, `N` key, Step
    /// 12): starts the resolved next episode through `AppState` as a new
    /// logical session. Works while playing (credits pill) **and** on the
    /// ended card after a natural end, where `.ended` was already enqueued:
    /// the replacement path awaits that report, then `endSession`'s `.stopped`
    /// is a no-op in the sync tracker (it never emits a second final report
    /// after `.ended`), so the finished episode gets its one final report and
    /// the next episode one `started`. Never writes a play queue.
    func playNextEpisode() {
        guard active, failure == nil, versionSwitchHold == nil, let next = upNext else { return }
        logSkip("nextEpisode ratingKey=\(next.ratingKey) from=\(item?.ratingKey ?? "?")")
        // Invalidate the affordance BEFORE the new session starts so a second
        // click (or `N`) in the same runloop cannot queue another `start()`
        // (which would end the just-created session and re-resolve Up Next).
        upNext = nil
        upNextTask?.cancel()
        upNextTask = nil
        cancelUpNextAutoplay()
        publishSkipDecision(.none)
        app?.playNextEpisode(ratingKey: next.ratingKey)
    }

    // MARK: - Up Next autoplay + playback speed/volume (gap increments #2/#3, 2026-12-30)

    /// Countdown length in seconds before Up Next autoplay fires
    /// (user decision 2026-12-30: default on, 10 s).
    static let upNextAutoplayCountdownSeconds = 10

    /// Starts the Up Next autoplay countdown when the preference is on and a
    /// next episode is resolved. The countdown ticks on the main actor and is
    /// cancelled by a user cancel, a new session/stop (`resetSnapshot`), a
    /// terminal failure (`clearSkipAffordances`), or consumption via
    /// `playNextEpisode()`. Firing goes through `playNextEpisode()`, so the
    /// replacement path still awaits the enqueued `.ended` report and the
    /// exactly-once completion invariant is unchanged.
    private func startUpNextAutoplayIfNeeded() {
        guard failure == nil,
              let app, app.playerPreferences.upNextAutoplayEnabled,
              upNext != nil, upNextAutoplayTask == nil else { return }
        let gen = generation
        upNextAutoplayEpoch += 1
        let epoch = upNextAutoplayEpoch
        upNextAutoplayCountdown = Self.upNextAutoplayCountdownSeconds
        upNextAutoplayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var remaining = Self.upNextAutoplayCountdownSeconds
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, self.upNextAutoplayEpoch == epoch,
                      self.generation == gen, self.ended,
                      self.upNext != nil, self.failure == nil,
                      self.app?.playerPreferences.upNextAutoplayEnabled == true else {
                    // Superseded (a newer run owns the state) or cancelled by
                    // an external path that already cleared the countdown.
                    if self.upNextAutoplayEpoch == epoch {
                        self.upNextAutoplayCountdown = nil
                    }
                    return
                }
                remaining -= 1
                self.upNextAutoplayCountdown = remaining
            }
            guard self.upNextAutoplayEpoch == epoch else { return }
            self.upNextAutoplayTask = nil
            self.upNextAutoplayCountdown = nil
            self.playNextEpisode()
        }
    }

    /// Stops a running Up Next autoplay countdown without consuming the
    /// suggestion; the Finished card stays manual until the user acts.
    /// Bumps the epoch so a cancelled run can never touch a newer countdown.
    func cancelUpNextAutoplay() {
        upNextAutoplayEpoch += 1
        upNextAutoplayTask?.cancel()
        upNextAutoplayTask = nil
        upNextAutoplayCountdown = nil
    }

    /// Sets playback speed (gap increment #3), clamped to the engine's current
    /// per-session cap. Per-session: the next load resets to Normal.
    func setPlaybackRate(_ rate: Float) {
        guard active else { return }
        let clamped = PlaybackRates.clamp(rate, maxRate: host.maxSupportedRate)
        host.setRate(clamped)
        playbackRate = clamped
        logEvent("rate=\(clamped)")
    }

    /// Sets playback volume 0...1 and persists it (`PlayerPreferences.volume`
    /// didSet writes the JSON). The engine additionally remembers
    /// `desiredVolume` across sessions.
    func setVolume(_ volume: Float) {
        let clamped = min(max(volume, 0), 1)
        host.volume = clamped
        self.volume = clamped
        guard let app else { return }
        var preferences = app.playerPreferences
        preferences.volume = Double(clamped)
        app.playerPreferences = preferences
    }

    /// Called when Settings changes skip policies: re-derives the decision
    /// immediately so pills appear/clear live.
    func skipPreferencesDidChange() {
        guard active else { return }
        evaluateSkip(force: true)
        // Gap increment #2 (Step 1 verifier Minor 1): keep an ended card's
        // autoplay countdown in step with the preference live — off cancels it
        // immediately, on starts it when a suggestion is already resolved on
        // an ended session. No-ops while the countdown already runs.
        if ended {
            if app?.playerPreferences.upNextAutoplayEnabled == true {
                startUpNextAutoplayIfNeeded()
            } else {
                cancelUpNextAutoplay()
            }
        }
    }

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Effective item duration in ms (engine duration, else metadata duration).
    private var skipDurationMs: Int {
        if duration > 0 { return Int(duration * 1000) }
        return item?.duration ?? 0
    }

    /// Auto-skip may only issue its seek while playback is actually advancing
    /// (never while paused, seeking or buffering).
    private var autoSkipAllowed: Bool {
        active && failure == nil && !ended && versionSwitchHold == nil
            && state == .playing && !isSeeking && !isBuffering
    }

    /// Builds the session skip state for a freshly resolved item. Auto-skip /
    /// undo bookkeeping never carries across items; markers come from the
    /// same `PlaybackMarkers.markers(from:)` projection the scrub bar uses.
    private func configureSkipSession(for item: PlexMetadata) {
        skipMarkers = PlaybackMarkers.markers(from: item)
        skipSession = SkipSession(
            markers: skipMarkers,
            durationMs: item.duration ?? 0,
            positionMs: Int(max(currentTime, 0) * 1000),
            introPolicy: app?.playerPreferences.skipIntro ?? .ask,
            creditsPolicy: app?.playerPreferences.skipCredits ?? .ask,
            canSkip: app?.account?.plexPass == true,
            hasNextEpisode: false
        )
        skipGate = SkipEvaluationGate()
        skipBannerTask?.cancel()
        skipBannerTask = nil
        skipBanner = nil
        skipDecision = .none
        skipAvailability = skipSession.availability
        logSkip("session markers=\(skipMarkers.count) availability=\(skipAvailability.logLabel)"
            + " introPolicy=\(skipSession.introPolicy.rawValue) creditsPolicy=\(skipSession.creditsPolicy.rawValue)"
            + " canSkip=\(skipSession.canSkip)")
    }

    /// Clears the in-playback skip surface (undo banner, pill decision,
    /// throttle gate) without touching `upNext`.
    private func clearSkipPresentation() {
        skipBannerTask?.cancel()
        skipBannerTask = nil
        // Drop the session banner too (not just the published copy) so a
        // failure + Retry (or a later ended card) cannot resurrect a stale
        // unexpired banner.
        skipSession.dismissBanner()
        skipBanner = nil
        publishSkipDecision(.none)
        skipGate.reset()
    }

    /// Failure path: clears the skip surface and the Up Next suggestion, and
    /// cancels any in-flight Up Next resolution (it must not land
    /// post-failure; the failure card offers no Next Episode action).
    private func clearSkipAffordances() {
        clearSkipPresentation()
        cancelUpNextAutoplay()
        upNextTask?.cancel()
        upNextTask = nil
        upNext = nil
    }

    /// Refreshes the session's live inputs (playhead, duration, policies,
    /// Plex Pass capability, resolved Up Next) before deriving a decision.
    private func refreshSkipContext(atMs ms: Int) {
        skipSession.markers = skipMarkers
        skipSession.durationMs = skipDurationMs
        skipSession.positionMs = max(0, ms)
        skipSession.introPolicy = app?.playerPreferences.skipIntro ?? .ask
        skipSession.creditsPolicy = app?.playerPreferences.skipCredits ?? .ask
        skipSession.canSkip = app?.account?.plexPass == true
        skipSession.hasNextEpisode = upNext != nil
    }

    /// Derives and publishes the skip affordances for the current playhead.
    /// Throttled via `SkipEvaluationGate` unless `force` (seek, policy change,
    /// Up Next resolution, resume). Auto policy performs at most one ordinary
    /// `seek(to:)` per marker; the marker is recorded before the seek so a
    /// re-tick at the old or new position can never loop.
    private func evaluateSkip(force: Bool, allowAutoSkip: Bool = true) {
        guard active, failure == nil, !ended, versionSwitchHold == nil else {
            publishSkipDecision(.none)
            return
        }
        let now = Self.monotonicNow
        let ms = Int(max(currentTime, 0) * 1000)
        refreshSkipContext(atMs: ms)

        // The undo banner can expire even while ticks are throttled.
        if skipSession.expireBanner(at: now) {
            skipBanner = nil
        }

        if !force, !skipGate.shouldEvaluate(atMs: ms, markers: skipMarkers) { return }
        skipGate.record(atMs: ms, markers: skipMarkers)

        skipAvailability = skipSession.availability
        let decision = skipSession.decision

        if case .autoSkip = decision {
            guard allowAutoSkip, autoSkipAllowed else {
                // Auto policy shows no pill; retry on the next allowed tick or
                // the `.playing` resume evaluation.
                publishSkipDecision(.none)
                return
            }
            guard let target = skipSession.autoSkipTarget(at: now) else {
                publishSkipDecision(.none)
                return
            }
            let kind = PlaybackMarkers.activeMarker(atMs: ms, in: skipMarkers)?.kind.logName ?? "marker"
            logSkip("auto kind=\(kind) fromMs=\(ms) targetMs=\(target)")
            publishSkipDecision(.none)
            publishSkipBanner()
            seek(to: Double(target) / 1000)
            return
        }
        if isSeeking {
            // Engine ticks can carry the pre-seek position while a seek is
            // in flight, which would flash a stale pill for a frame; hold
            // actionable decisions until the seek settles (the seeking path
            // re-evaluates with force).
            publishSkipDecision(.none)
            return
        }
        publishSkipDecision(decision)
    }

    private func publishSkipDecision(_ new: SkipDecision) {
        guard new != skipDecision else { return }
        let old = skipDecision
        skipDecision = new
        switch new {
        case .pill(let marker, let title):
            logSkip("pill title=\"\(title)\" kind=\(marker.kind.logName)"
                + " startMs=\(marker.startMs) endMs=\(marker.endMs)"
                + " atMs=\(Int(max(currentTime, 0) * 1000))")
        case .nextEpisodePill:
            logSkip("pill title=\"Next Episode\" atMs=\(Int(max(currentTime, 0) * 1000))"
                + " next=\(upNext?.ratingKey ?? "?")")
        case .none:
            if old != .none { logSkip("clear") }
        case .autoSkip:
            break
        }
    }

    private func publishSkipBanner() {
        skipBannerTask?.cancel()
        skipBannerTask = nil
        skipBanner = skipSession.banner
        guard let banner = skipSession.banner else { return }
        let remaining = max(0, banner.expiresAt - Self.monotonicNow)
        skipBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self else { return }
            self.dismissSkipBanner()
        }
    }

    private func logSkip(_ text: String) {
        let line = "skip: \(text)"
        Log.note(line)
        logEvent(line)
    }

    /// Resolves the next episode asynchronously for the credits pill: same
    /// season's lowest higher index first (one request), then the following
    /// season's first episode, then the On Deck / Continue Watching fallback
    /// already loaded on Home. Failures resolve to nil (pill falls back to
    /// "Skip Credits"); a suggestion only — no server play queue.
    private func resolveUpNext(for item: PlexMetadata, generation gen: Int) {
        upNextTask?.cancel()
        upNextTask = Task { @MainActor [weak self] in
            guard let self, let app = self.app else { return }
            let resolved = await Self.resolveUpNext(item: item, app: app)
            guard !Task.isCancelled, self.generation == gen, self.active,
                  self.item?.ratingKey == item.ratingKey else { return }
            self.upNext = resolved
            if let resolved {
                self.logSkip("upNext ratingKey=\(resolved.ratingKey) code=\(resolved.episodeCode ?? "—")")
            } else {
                self.logSkip("upNext none")
            }
            self.evaluateSkip(force: true)
            // Gap increment #2: Up Next often resolves AFTER the natural end
            // (the ended card deliberately keeps the suggestion); start the
            // autoplay countdown when it lands on an already-ended session.
            if self.ended {
                self.startUpNextAutoplayIfNeeded()
            }
        }
    }

    private static func resolveUpNext(item: PlexMetadata, app: AppState) async -> UpNextItem? {
        guard item.type == "episode", let showKey = item.grandparentRatingKey else { return nil }
        let seasonChildren: [PlexMetadata]
        if let seasonKey = item.parentRatingKey, let fetched = await fetchChildren(seasonKey, app: app) {
            seasonChildren = fetched
        } else {
            seasonChildren = []
        }
        // Same-season successor: one request path when the row is present.
        if !seasonChildren.isEmpty,
           let next = UpNextSelector.nextEpisode(after: item, seasonChildren: seasonChildren,
                                                 nextSeasonChildren: []) {
            return next
        }
        // Last episode of the season: following season's first episode.
        if let seasons = await fetchChildren(showKey, app: app),
           let nextSeason = UpNextSelector.nextSeason(after: item, seasons: seasons),
           let nextSeasonChildren = await fetchChildren(nextSeason.ratingKey, app: app),
           let next = UpNextSelector.nextEpisode(after: item, seasonChildren: seasonChildren,
                                                 nextSeasonChildren: nextSeasonChildren) {
            return next
        }
        // Fallback: same-show On Deck / Continue Watching rows on Home.
        let onDeck = app.homeHubs.flatMap { $0.items ?? [] } + app.continueWatching
        return UpNextSelector.fallbackFromOnDeck(showKey: showKey, items: onDeck,
                                                 excludingRatingKey: item.ratingKey)
    }

    private static func fetchChildren(_ ratingKey: String, app: AppState) async -> [PlexMetadata]? {
        do {
            let (items, _) = try await app.serverRequest { try await $0.children(ratingKey: ratingKey) }
            return items
        } catch {
            return nil
        }
    }

    func selectAudioTrack(id: Int) {
        guard active else { return }
        host.selectAudioTrack(index: id)
        selectedAudioTrackIndex = id
    }

    /// The Subtitles menu never labels a track "Burn-in" on a guess: no
    /// plan/decision/engine-mirror field reports subtitle burn-in today
    /// (`PlaybackWarning.burnInNotAvailable` exists but is never emitted, the
    /// planner requests a WebVTT subtitle profile rather than `subtitles=burn`,
    /// and `PlaybackDecisionContract` has no burn flag). When a real burn-in
    /// signal lands, derive it here; until then this stays false.
    var subtitlesBurnedIn: Bool { false }

    /// Activates a subtitle track by engine track id. Presentation-only:
    /// selection never reports timeline/sync events. Cue mirrors are cleared
    /// immediately so the old track's overlay can never linger while the new
    /// track's cues stream in.
    func selectSubtitleTrack(id: Int) {
        guard active else { return }
        clearSubtitleCueMirrors()
        host.selectSubtitleTrack(id: id)
        selectedSubtitleTrackIndex = id
    }

    /// Turns subtitles off (menu "Off"). Clears the overlay cue mirrors too.
    func clearSubtitles() {
        guard active else { return }
        clearSubtitleCueMirrors()
        host.clearSubtitle()
        selectedSubtitleTrackIndex = nil
    }

    // MARK: - Subtitle search actions (gap increment #1)

    /// Opens the search panel: seeds the language from the preferred subtitle
    /// language setting and runs the first search.
    func openSubtitleSearch() {
        subtitleSearchLanguage = PlexSubtitleSearchSupport.searchLanguage(
            preferred: app?.playerPreferences.preferredSubtitleLanguage)
        runSubtitleSearch()
    }

    /// Language picker change: re-runs the search immediately. Routed through
    /// the same 2-letter validation as the preference seed (single enforcement
    /// point for the route's language contract).
    func setSubtitleSearchLanguage(_ language: String) {
        subtitleSearchLanguage = PlexSubtitleSearchSupport.searchLanguage(preferred: language)
        runSubtitleSearch()
    }

    /// Runs the PMS OpenSubtitles search for the current item. A follow-up
    /// metadata scan marks rows the server already has installed (an earlier
    /// apply) so the panel offers re-activation without a new PUT.
    func runSubtitleSearch() {
        guard canSearchSubtitles, let app, let ratingKey = item?.ratingKey else { return }
        subtitleSearchTask?.cancel()
        subtitleApplyTask?.cancel()
        let gen = generation
        let language = subtitleSearchLanguage
        subtitleSearchPhase = .loading
        subtitleSearchResults = []
        subtitleApplyStates = [:]
        subtitleSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let results = try await app.serverRequest {
                    try await $0.searchSubtitles(ratingKey: ratingKey, language: language)
                }
                guard !Task.isCancelled, self.generation == gen else { return }
                var installed: [PlexStream] = []
                if let metadata = try? await app.serverRequest({
                    try await $0.itemWithExternalMedia(ratingKey: ratingKey)
                }) {
                    installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: metadata)
                }
                guard !Task.isCancelled, self.generation == gen,
                      self.item?.ratingKey == ratingKey else { return }
                var states: [Int: SubtitleApplyState] = [:]
                for result in results
                where PlexSubtitleSearchSupport.match(candidate: result, in: installed) != nil {
                    states[result.id] = .serverInstalled
                }
                self.subtitleApplyStates = states
                self.subtitleSearchResults = results
                self.subtitleSearchPhase = .loaded
            } catch {
                guard !Task.isCancelled, self.generation == gen else { return }
                self.subtitleSearchResults = []
                self.subtitleSearchPhase = .failed("Search failed — check the server connection.")
            }
        }
    }

    /// Applies a search result: attaches it server-side (PUT, skipped when the
    /// server already has it installed), polls for the async part-level
    /// install, downloads the sidecar bytes, and registers them as an engine
    /// external track — no playback reload. Selects the new track on success.
    func applySubtitle(_ result: PlexSubtitleSearchResult) {
        guard canSearchSubtitles, let app, let ratingKey = item?.ratingKey else { return }
        guard subtitleApplyStates[result.id] != .installed else { return }
        // A superseded apply must not leave its row stuck on a spinner: drop
        // the transient state so the row returns to "Get".
        if let previous = subtitleApplyInFlightID, previous != result.id,
           let state = subtitleApplyStates[previous],
           state == .applying || state == .installing {
            subtitleApplyStates.removeValue(forKey: previous)
        }
        subtitleApplyTask?.cancel()
        subtitleApplyInFlightID = result.id
        let gen = generation
        subtitleApplyStates[result.id] = .applying
        subtitleApplyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var metadata = try await app.serverRequest {
                    try await $0.itemWithExternalMedia(ratingKey: ratingKey)
                }
                guard !Task.isCancelled, self.generation == gen else { return }
                var installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: metadata)
                var stream = PlexSubtitleSearchSupport.match(candidate: result, in: installed)
                if stream == nil {
                    let streamIDsBefore = Set(installed.compactMap(\.id))
                    try await app.serverRequest {
                        try await $0.applySubtitle(ratingKey: ratingKey, key: result.key)
                    }
                    guard !Task.isCancelled, self.generation == gen else { return }
                    self.subtitleApplyStates[result.id] = .installing
                    // The server attaches asynchronously (~5 s observed); poll
                    // the part-level streams until the installed row appears.
                    // Only a stream that was NOT installed before the PUT may
                    // stand in for a drifted release name — a pre-existing
                    // unrelated transient must never be mistaken for this
                    // candidate's install.
                    for _ in 0..<18 {
                        try await Task.sleep(nanoseconds: 2_500_000_000)
                        guard !Task.isCancelled, self.generation == gen else { return }
                        metadata = try await app.serverRequest {
                            try await $0.itemWithExternalMedia(ratingKey: ratingKey)
                        }
                        installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: metadata)
                        stream = PlexSubtitleSearchSupport.matchAfterApply(
                            candidate: result, in: installed,
                            streamIDsInstalledBefore: streamIDsBefore)
                        if stream != nil { break }
                    }
                }
                guard !Task.isCancelled, self.generation == gen else { return }
                guard let stream,
                      let sidecarPath = PlexSubtitleSearchSupport.sidecarPath(for: stream) else {
                    self.subtitleApplyStates[result.id] =
                        .failed("The server did not finish installing this subtitle.")
                    return
                }
                // Already registered with this session's engine: select the
                // existing track instead of downloading and minting a
                // duplicate that would share (or shadow) the same file.
                let ownerStreamID = stream.id ?? result.id
                if let existingTrack = self.externalSubtitleTrackOwners[ownerStreamID],
                   self.subtitleTracks.contains(where: { $0.id == existingTrack }) {
                    self.selectSubtitleTrack(id: existingTrack)
                    self.subtitleApplyStates[result.id] = .installed
                    return
                }
                let bytes = try await app.serverRequest {
                    try await $0.fetchSubtitleSidecar(path: sidecarPath)
                }
                guard !Task.isCancelled, self.generation == gen else { return }
                guard !bytes.isEmpty else {
                    self.subtitleApplyStates[result.id] = .failed("The subtitle bytes came back empty.")
                    return
                }
                let format = PlexSubtitleSearchSupport.sidecarExtension(for: stream)
                let fileURL = try Self.writeExternalSubtitleFile(
                    bytes: bytes, streamID: ownerStreamID, format: format)
                guard let trackID = self.host.addExternalSubtitleTrack(
                    url: fileURL,
                    name: result.displayTitle ?? result.title,
                    language: result.languageCode,
                    isHearingImpaired: result.hearingImpaired == true,
                    formatHint: format) else {
                    // Registration failed: never leak the temp file.
                    try? FileManager.default.removeItem(at: fileURL)
                    self.subtitleApplyStates[result.id] =
                        .failed("The player could not register the subtitle.")
                    return
                }
                self.externalSubtitleFiles[trackID] = fileURL
                self.externalSubtitleTrackOwners[ownerStreamID] = trackID
                self.selectSubtitleTrack(id: trackID)
                self.subtitleApplyStates[result.id] = .installed
            } catch {
                guard !Task.isCancelled, self.generation == gen else { return }
                self.subtitleApplyStates[result.id] = .failed("Could not add this subtitle.")
            }
        }
    }

    /// Writes downloaded sidecar bytes to a sandbox temp file. The extension
    /// is filtered to alphanumerics so a server-provided string never reaches
    /// the path.
    private static func writeExternalSubtitleFile(bytes: Data, streamID: Int,
                                                  format: String) throws -> URL {
        let safeFormat = String(format.filter { $0.isLetter || $0.isNumber }.prefix(8)).lowercased()
        let ext = safeFormat.isEmpty ? "srt" : safeFormat
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("subtitle-\(streamID).\(ext)")
        try bytes.write(to: url, options: .atomic)
        return url
    }

    /// Removes a registered external subtitle track: engine deregistration
    /// (which clears the selection when it was active) + temp-file cleanup +
    /// best-effort server-side detach via the documented part-selection route
    /// (the `/library/streams` DELETE stays a 400).
    func removeExternalSubtitle(id: Int) {
        guard active else { return }
        if selectedSubtitleTrackIndex == id {
            clearSubtitleCueMirrors()
            selectedSubtitleTrackIndex = nil
        }
        host.removeExternalSubtitleTrack(id: id)
        if let file = externalSubtitleFiles.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: file)
        }
        externalSubtitleTrackOwners = externalSubtitleTrackOwners.filter { $0.value != id }
        guard let app, let media = item?.media,
              activeMediaIndex < media.count,
              let parts = media[activeMediaIndex].parts,
              activePartIndex < parts.count,
              let partID = parts[activePartIndex].id else { return }
        Task { @MainActor in
            _ = try? await app.serverRequest { try await $0.detachSubtitle(partId: partID) }
        }
    }

    private func clearSubtitleCueMirrors() {
        subtitleCues = []
        subtitleOverlayCues = []
        subtitleCueImages = [:]
    }

    /// Cycles subtitles Off → tracks in listing order → Off (`C` in Step 10).
    func cycleSubtitle() {
        guard active, !subtitleTracks.isEmpty else { return }
        let next = SubtitleTrackPresentation.nextSelection(
            trackIDs: subtitleTracks.map(\.id),
            selectedTrackID: selectedSubtitleTrackIndex
        )
        if let next {
            selectSubtitleTrack(id: next)
        } else {
            clearSubtitles()
        }
    }

    /// Cycles audio tracks (no "off" state: first → … → last → first). `A` in
    /// Step 10 — the plan's "opens audio menu" is not possible for a SwiftUI
    /// `Menu`, so the key cycles the same track list the Audio menu shows (the
    /// documented deviation).
    func cycleAudioTrack() {
        guard active, !audioTracks.isEmpty else { return }
        guard let next = TrackSelectionCycle.nextWrappingSelection(
            trackIDs: audioTracks.map(\.id),
            selectedTrackID: selectedAudioTrackIndex
        ) else { return }
        selectAudioTrack(id: next)
    }

    func togglePiP() {
        if isPiPActive { host.stopPiP() } else { host.startPiP() }
    }

    func startPiP() { host.startPiP() }
    func stopPiP() { host.stopPiP() }

    var onRestoreFromPiP: (() -> Void)? {
        get { host.onRestoreUserInterface }
        set { host.onRestoreUserInterface = newValue }
    }

    // MARK: - Watchdog

    private func startWatchdog(generation gen: Int) {
        watchdogTask?.cancel()
        watchdogLastTime = host.currentTime
        watchdogLastChangeAt = Date()
        recoveryStage = 0
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.generation == gen else { return }
                await self.watchdogTick(gen: gen)
            }
        }
    }

    private func watchdogTick(gen: Int) async {
        guard active, failure == nil, !isLoadingAttempt, state == .playing,
              !isBuffering, !isSeeking, phase == .playing, !ended else {
            watchdogLastTime = host.currentTime
            watchdogLastChangeAt = Date()
            return
        }
        let now = host.currentTime
        if now > watchdogLastTime + 0.05 {
            watchdogLastTime = now
            watchdogLastChangeAt = Date()
            if recoveryStage > 0 { recoveryStage = 0; isRecovering = false }
            return
        }
        guard Date().timeIntervalSince(watchdogLastChangeAt) >= 6 else { return }

        // Stalled while intending to play. Never report zero positions:
        // freeze heartbeats during recovery.
        isRecovering = true
        enqueueSync(.buffering(true, timeMs: Int(max(host.currentTime, currentTime) * 1000)))
        watchdogLastChangeAt = Date()
        switch recoveryStage {
        case 0:
            recoveryStage = 1
            logEvent("watchdog: reloadAtCurrentPosition")
            do {
                try await host.reloadAtCurrentPosition()
            } catch is CancellationError {
                // superseded
            } catch {
                logEvent("watchdog reload failed")
            }
        case 1:
            recoveryStage = 2
            logEvent("watchdog: fresh plan")
            await rebuildPlanAndLoad(generation: gen)
        default:
            terminalFailure(PlaybackFailure(kind: "stalled", message: "Playback stalled and could not recover."),
                            stage: "playback")
        }
    }

    private func rebuildPlanAndLoad(generation gen: Int) async {
        guard let app, var launch else { return }
        // Recovery is a fresh plan for the current version and playhead, not a
        // replay of the original launch (which may be at zero or an old part).
        launch.mediaIndex = activeMediaIndex
        launch.partIndex = activePartIndex
        launch.startFromBeginning = false
        launch.startAtMs = Int(max(currentTime, host.currentTime, 0) * 1000)
        guard let resolved = await resolvePlan(launch: launch, app: app, generation: gen) else { return }
        guard gen == generation, active else { return }
        plan = resolved.plan
        activeMediaIndex = resolved.plan.mediaIndex
        activePartIndex = resolved.plan.partIndex
        candidates = [resolved.plan.load] + resolved.plan.fallbacks
        recomputeBadges()
        await loadCandidate(0, generation: gen)
    }

    // MARK: - Stop

    /// Synchronous entry for UI Back/stop. Stops the engine immediately and
    /// flushes the final `stopped` timeline in the background.
    func stop(reason: StopReason) {
        guard active else { return }
        let timeMs = Int(max(currentTime, 0) * 1000)
        let planToClose = usedPlan
        let client = currentClient
        let token = syncToken
        syncToken = nil
        generation &+= 1
        active = false
        eventTask?.cancel(); eventTask = nil
        watchdogTask?.cancel(); watchdogTask = nil
        artworkTask?.cancel(); artworkTask = nil
        host.stop(finalTeardown: true)
        host.clearNowPlaying()
        if let session = planToClose?.transcodeSessionID, let client {
            Task { await client.stopTranscode(sessionID: session) }
        }
        let previous = syncChain
        let sync = self.sync
        let app = self.app
        let notify = reason == .userExited || reason == .terminated
        stopTask = Task {
            await previous?.value
            await sync.stop(timeMs: timeMs, token: token)
            if notify {
                app?.playbackDidFinish()
            }
        }
        syncChain = nil
        resetSnapshot()
    }

    /// Async variant used internally when replacing the current session.
    private func endCurrentSessionForReplacement() async {
        // A previous stop (Back / user exit) settles before the next session
        // starts so its engine `endSession` lands in order.
        await stopTask?.value
        stopTask = nil
        guard active else { return }
        let timeMs = Int(max(currentTime, 0) * 1000)
        let planToClose = usedPlan
        let client = currentClient
        let token = syncToken
        syncToken = nil
        generation &+= 1
        active = false
        eventTask?.cancel(); eventTask = nil
        watchdogTask?.cancel(); watchdogTask = nil
        artworkTask?.cancel(); artworkTask = nil
        host.stop(finalTeardown: true)
        host.clearNowPlaying()
        if let session = planToClose?.transcodeSessionID, let client {
            await client.stopTranscode(sessionID: session)
        }
        await previousSyncChain()
        await sync.stop(timeMs: timeMs, token: token)
        syncChain = nil
        resetSnapshot()
    }

    private func previousSyncChain() async {
        if let previous = syncChain { await previous.value }
    }

    /// Stops playback, then freezes/flushes the active scope with a bounded
    /// budget before the caller switches server/account (Step 6/10 seam).
    func stopForScopeChange() async {
        if active {
            stop(reason: .scopeChange)
            await stopTask?.value
        } else {
            await sync.scopeChanged()
        }
        guard let app else { return }
        let scope = app.sync.activeScope ?? app.playbackScope
        await app.sync.deactivate(scope: scope,
                                  timeout: SyncTiming.default.scopeSwitchFlushTimeout)
        await app.reloadMirrorOverrides()
    }

    /// Quit path driven by `AppDelegate.applicationShouldTerminate`: stops
    /// playback, persists the final `stopped` engine row and waits for it to
    /// land before the delegate runs prepareForTermination + bounded flush.
    func prepareForQuit() async {
        if active {
            stop(reason: .terminated)
            await stopTask?.value
        }
    }

    /// Fallback quit hook (the AppDelegate owns the real quit path).
    func terminating() {
        Task { await prepareForQuit() }
    }

    /// System sleep hook: records the paused playhead, pauses the host and
    /// feeds `.paused` through the ordered sync chain so session ticking
    /// stops (no phantom progress while the Mac sleeps).
    func systemWillSleep() async {
        guard active, failure == nil, state == .playing else {
            wasPlayingBeforeSleep = false
            return
        }
        wasPlayingBeforeSleep = true
        host.pause()
        enqueueSync(.paused(timeMs: Int(max(currentTime, 0) * 1000)))
        await syncChain?.value
    }

    /// System wake hook: reconciles remote state first (AppState does
    /// `sync.wake()` before calling this), then resumes playback if it was
    /// playing when the Mac slept. The `.playing` state event feeds `.resumed`.
    func systemDidWake() {
        guard wasPlayingBeforeSleep else { return }
        wasPlayingBeforeSleep = false
        guard active, failure == nil, !ended else { return }
        host.play()
    }

    private func resetSnapshot() {
        active = false
        syncSuppressed = false
        launch = nil
        item = nil
        plan = nil
        isLocalPlayback = false
        usedPlan = nil
        usedFallback = false
        state = .idle
        phase = .idle
        videoFormat = nil
        videoRoute = .none
        audioDelivery = .none
        firstFrameReady = false
        isSeeking = false
        wasSeeking = false
        isBuffering = false
        currentTime = 0
        duration = 0
        bufferedPosition = 0
        isPiPActive = false
        badges = []
        failure = nil
        failureStage = nil
        startupProgress = nil
        startupStage = nil
        audioTracks = []
        selectedAudioTrackIndex = nil
        subtitleTracks = []
        selectedSubtitleTrackIndex = nil
        subtitleCues = []
        subtitleOverlayCues = []
        subtitleCueImages = [:]
        chapters = []
        residentRanges = []
        rebufferProgress = nil
        eventLog = []
        ended = false
        isRecovering = false
        candidates = []
        candidateIndex = 0
        isLoadingAttempt = false
        syncStarted = false
        lastSyncedTime = 0
        bufferingSent = false
        previousState = .idle
        recoveryStage = 0
        currentClient = nil
        sessionScope = nil
        activeMediaIndex = 0
        activePartIndex = 0
        versionSwitchHold = nil
        versionSwitchFloor = nil
        skipMarkers = []
        skipDecision = .none
        skipAvailability = .noMarkers
        skipBanner = nil
        skipSession = SkipSession()
        skipGate = SkipEvaluationGate()
        upNext = nil
        upNextTask?.cancel(); upNextTask = nil
        cancelUpNextAutoplay()
        playbackRate = PlaybackRates.normal
        skipBannerTask?.cancel(); skipBannerTask = nil
        // Subtitle search (gap increment #1): cancel in-flight work, drop the
        // panel state, and delete any downloaded sidecar files. Engine track
        // registrations die with the load (a fresh item rebuilds the track
        // list; session-preserving reloads never reach resetSnapshot).
        subtitleSearchTask?.cancel(); subtitleSearchTask = nil
        subtitleApplyTask?.cancel(); subtitleApplyTask = nil
        subtitleApplyInFlightID = nil
        subtitleSearchPhase = .idle
        subtitleSearchResults = []
        subtitleSearchLanguage = "en"
        subtitleApplyStates = [:]
        for (_, file) in externalSubtitleFiles {
            try? FileManager.default.removeItem(at: file)
        }
        externalSubtitleFiles = [:]
        externalSubtitleTrackOwners = [:]
    }

    // MARK: - Presentation (Phase 5; logging + diagnostics only)

    /// Called by `PlayerPresentationController` when the phase changes.
    /// Presentation changes never touch the sync chain, the heartbeat, the
    /// engine session, or `resetSnapshot()`. Logs one line and records it in
    /// the diagnostics ring.
    func presentationDidChange(_ output: PlayerPresentationOutput) {
        presentationPhase = output.phase
        presentationGeometryDidChange(output)
        let line = Self.presentationEventLine(output)
        Log.note(line)
        presentationEvents.append(line)
        if presentationEvents.count > 8 {
            presentationEvents.removeFirst(presentationEvents.count - 8)
        }
    }

    /// Updates only the geometry facts the diagnostics PRESENTATION block
    /// reports as current (surface rect, shadow weight, backdrop opacity).
    /// Called for every published presentation output — mid-morph frames and
    /// resizes included — so diagnostics never show stale transition-time
    /// geometry; phase changes and the event ring stay on
    /// `presentationDidChange(_:)` (no log spam).
    func presentationGeometryDidChange(_ output: PlayerPresentationOutput) {
        let rect = output.surfaceRect?.rect
        if presentationSurfaceRect != rect { presentationSurfaceRect = rect }
        if presentationShadowWeight != output.shadowWeight {
            presentationShadowWeight = output.shadowWeight
        }
        if presentationBackdropOpacity != output.backdropOpacity {
            presentationBackdropOpacity = output.backdropOpacity
        }
    }

    static func presentationEventLine(_ output: PlayerPresentationOutput) -> String {
        let rect = output.surfaceRect.map { Self.rectText($0.rect) } ?? "—"
        return "presentation: phase=\(presentationPhaseLabel(output.phase))"
            + " rect=\(rect)"
            + " progress=\(String(format: "%.2f", output.transitionProgress))"
            + " opacity=\(String(format: "%.2f", output.surfaceOpacity))"
            + " shadow=\(String(format: "%.2f", output.shadowWeight))"
            + " backdrop=\(String(format: "%.2f", output.backdropOpacity))"
    }

    static func presentationPhaseLabel(_ phase: PlayerPresentationPhase) -> String {
        switch phase {
        case .hidden: return "hidden"
        case .inline: return "inline"
        case .mini: return "mini"
        case .fullscreen: return "fullscreen"
        case .tracking(let kind, let trigger): return "tracking(\(kind), \(trigger))"
        case .settling(let kind, let committed): return "settling(\(kind), committed: \(committed))"
        case .awaitingAnchor(let role): return "awaitingAnchor(\(role))"
        case .closing: return "closing"
        }
    }

    static func rectText(_ rect: CGRect) -> String {
        String(format: "x=%.1f y=%.1f w=%.1f h=%.1f", rect.minX, rect.minY, rect.width, rect.height)
    }

    private func presentationDiagnostics() -> PresentationDiagnostics {
        // Single source (Step 14): the same inputs/advisory rows that
        // Playback Info and the chrome status chip derive from, so
        // diagnostics can never disagree with the UI. Display/power facts
        // come from `DisplayEnvironment`; the static screen-recording note
        // is part of those shared inputs.
        let inputs = advisoryInputs
        let phaseLabel = Self.presentationPhaseLabel(presentationPhase)
        // Rows computed from THIS snapshot's inputs (not re-entered via
        // `advisories`), so the diagnostic fields and the advisory rows can
        // never disagree within one report.
        let advisoryTexts = PresentationAdvisory.compute(inputs).map(\.text)
        let subtitleLabel: String
        if let selected = selectedSubtitleTrackIndex {
            if let track = subtitleTracks.first(where: { $0.id == selected }) {
                subtitleLabel = "\(track.id) — \(track.title)"
            } else {
                subtitleLabel = "\(selected) (not in current track list)"
            }
        } else {
            subtitleLabel = "off"
        }
        return PresentationDiagnostics(
            phase: phaseLabel,
            surfaceRect: presentationSurfaceRect.map(Self.rectText) ?? "—",
            shadowWeight: presentationShadowWeight,
            backdropOpacity: presentationBackdropOpacity,
            edrHeadroom: inputs.edrHeadroom,
            displayEligible: inputs.displayEligible,
            lowPowerMode: inputs.lowPowerMode,
            pipActive: inputs.pipActive,
            advisories: advisoryTexts,
            subtitleTrack: subtitleLabel,
            skip: skipDiagnosticsLabel(),
            dynamicTheater: app?.dynamicTheater.diagnosticSummary ?? "unavailable",
            presentationEvents: presentationEvents
        )
    }

    /// One-line skip state for Playback Info / Copy Diagnostics (no tokens).
    private func skipDiagnosticsLabel() -> String {
        "availability=\(skipSession.availability.logLabel) canSkip=\(skipSession.canSkip)"
            + " markers=\(skipMarkers.count) decision=\(skipDecision.logLabel)"
            + " banner=\(skipBanner != nil ? "shown" : "none")"
            + " upNext=\(upNext?.ratingKey ?? "none")"
            + " intro=\(app?.playerPreferences.skipIntro.rawValue ?? "?")"
            + " credits=\(app?.playerPreferences.skipCredits.rawValue ?? "?")"
    }

    // MARK: - Diagnostics

    var diagosticsSnapshot: (PlaybackHost.Snapshot, String) {
        let snap = host.snapshot()
        let presentation = presentationDiagnostics()
        let text = PlaybackDiagnostics.text(
            plan: plan, item: item, host: snap, state: state, phase: phase, format: videoFormat,
            route: videoRoute, delivery: audioDelivery, badges: badges, failure: failure,
            sync: app?.sync.currentDiagnostics(), events: eventLog, usedFallback: usedFallback,
            presentation: presentation
        )
        return (snap, text)
    }

    func diagnosticsText() -> String { diagosticsSnapshot.1 }

    func copyDiagnostics() {
        let text = diagnosticsText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        app?.showToast("Playback diagnostics copied", style: .success)
    }
}
