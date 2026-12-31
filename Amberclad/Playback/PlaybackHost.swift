import AppKit
import Combine
import Foundation
import AetherEngine
import PlaybackKit

/// Sole owner of the single long-lived `AetherEngine`, the one persistent
/// `AetherPlayerView`, and the `PictureInPictureSession` (PLAN.md §5.1).
/// Everything that leaves this class toward the coordinator is a Sendable
/// `PlaybackKit` value; no engine type crosses the boundary.
@MainActor
final class PlaybackHost: PlaybackEngineHost {
    // MARK: - Engine + surface

    private let engineStorage: AetherEngine?
    let initError: String?
    /// The one persistent surface. `engine.bind(view:)` is called once, here.
    let view: AetherPlayerView
    private let pipSession: PictureInPictureSession?
    /// App-side guard for programmatic PiP stop (see `PiPStopPolicy`):
    /// a stop requested while AVKit is still starting the window is deferred
    /// until `didStart`, and an unacknowledged stop is re-issued a bounded
    /// number of times.
    private var pipStopPolicy = PiPStopPolicy()
    private var pipStopRetryTask: Task<Void, Never>?

    private var engine: AetherEngine? { engineStorage }

    // MARK: - Events

    /// Per-session continuation, swapped by `beginSession()`. A cancelled
    /// consumer of an old session can therefore never terminate the event
    /// pipeline for the next one (`AsyncStream` is single-consumer and its
    /// iteration ends — and later yields are dropped — when the consuming
    /// task is cancelled).
    private var continuation: AsyncStream<PlaybackEvent>.Continuation?
    private var cancellables = Set<AnyCancellable>()
    private var loadGeneration: UInt64 = 0

    #if DEBUG
    /// DEBUG-only gate probe (Phase 5 Step 15): true once the current
    /// per-session event stream has terminated (its consumer task was
    /// cancelled, or the next `beginSession()` finished the previous stream).
    /// Read by `PresentationGate` to prove the session listener closes on
    /// teardown. Resets to false on every `beginSession()`; no behavior change
    /// outside DEBUG.
    private(set) var isSessionStreamClosed = false
    /// Bumped on every `beginSession()`; the termination probe only reports
    /// for the generation it was created in, so a previous session's late
    /// `onTermination` task can never flag the new live stream as closed.
    private var sessionGeneration: UInt64 = 0
    #endif

    /// Called when the system asks the app to restore its UI from the PiP
    /// window (the coordinator pushes the player route if it is not showing).
    var onRestoreUserInterface: (() -> Void)?

    private var sleepActivity: NSObjectProtocol?
    private var lastRoute: EngineVideoRoute = .none
    private var lastPhase: EnginePhase = .idle
    /// Source-coupled still extractor used only when the cache-backed scrub
    /// still is unavailable (positions outside the resident window). Owned
    /// here, dropped on every load/stop (FrameExtractor idle-cleanup backs it).
    private var scrubExtractor: FrameExtractor?

    init() {
        self.view = AetherPlayerView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        self.view.autoresizingMask = [.width, .height]

        var createdEngine: AetherEngine?
        var failure: String?
        do {
            createdEngine = try AetherEngine()
        } catch {
            failure = "AetherEngine could not start: \(error.localizedDescription)"
        }
        self.engineStorage = createdEngine
        self.initError = failure

        guard let engine = createdEngine else {
            // `beginSession()` yields `.engineUnavailable` for each session.
            self.pipSession = nil
            return
        }

        // Host-shape opt-ins must be set before the first `load` (the host
        // mounts a bare `AetherPlayerView`, so nothing else activates audio
        // and no AVKit controller owns Now Playing or PiP).
        engine.nativeAudioSessionActivationEnabled = true
        engine.ownsVideoNowPlayingSession = true
        engine.ownsVideoNowPlayingCommands = true
        engine.ownsSoftwareNowPlaying = true
        engine.bind(view: view)

        let pip = PictureInPictureSession(engine: engine)
        self.pipSession = pip
        pip.onRestoreUserInterface = { [weak self] completion in
            Task { @MainActor [weak self] in
                self?.onRestoreUserInterface?()
                completion(true)
            }
        }

        subscribe(engine: engine, pip: pip)
    }

    // MARK: - Subscriptions (engine truth → PlaybackKit events)

    private func subscribe(engine: AetherEngine, pip: PictureInPictureSession) {
        engine.$state
            .sink { [weak self] value in
                Task { @MainActor in self?.stateChanged(value) }
            }
            .store(in: &cancellables)

        engine.$playbackPhase
            .sink { [weak self] value in
                Task { @MainActor in
                    guard let self else { return }
                    let mapped = Self.mapPhase(value)
                    self.lastPhase = mapped
                    self.emit(.phase(mapped))
                }
            }
            .store(in: &cancellables)

        engine.$videoRoute
            .sink { [weak self] value in
                Task { @MainActor in
                    guard let self else { return }
                    let mapped = Self.mapRoute(value)
                    self.lastRoute = mapped
                    self.emit(.videoRoute(mapped))
                }
            }
            .store(in: &cancellables)

        engine.$videoFormat
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.videoFormat(Self.mapFormat(value))) }
            }
            .store(in: &cancellables)

        engine.$audioDelivery
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.audioDelivery(Self.mapDelivery(value))) }
            }
            .store(in: &cancellables)

        engine.$hasFirstFrameReadyForDisplay
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.firstFrameReady(value)) }
            }
            .store(in: &cancellables)

        engine.$duration
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.duration(value)) }
            }
            .store(in: &cancellables)

        engine.$startupProgress
            .sink { [weak self] value in
                Task { @MainActor in
                    self?.emit(.startup(progress: value?.fraction, stage: value?.stage.rawValue))
                }
            }
            .store(in: &cancellables)

        engine.$isSeeking
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.seeking(value)) }
            }
            .store(in: &cancellables)

        engine.$isBuffering
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.buffering(value)) }
            }
            .store(in: &cancellables)

        engine.$audioTracks
            .sink { [weak self] _ in
                Task { @MainActor in self?.emit(.audioTracksChanged) }
            }
            .store(in: &cancellables)

        engine.$activeAudioTrackIndex
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.audioTrackSelected(value)) }
            }
            .store(in: &cancellables)

        engine.$subtitleTracks
            .sink { [weak self] _ in
                Task { @MainActor in self?.emit(.subtitleTracksChanged) }
            }
            .store(in: &cancellables)

        engine.$activeSubtitleTrackIndex
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.subtitleTrackSelected(value)) }
            }
            .store(in: &cancellables)

        engine.$subtitleCues
            .sink { [weak self] _ in
                Task { @MainActor in self?.emit(.subtitleCuesChanged) }
            }
            .store(in: &cancellables)

        engine.$mediaChapters
            .sink { [weak self] _ in
                Task { @MainActor in self?.emit(.chaptersChanged) }
            }
            .store(in: &cancellables)

        engine.$residentRanges
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.residentRangesChanged(value)) }
            }
            .store(in: &cancellables)

        engine.$rebufferProgress
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.rebufferProgressChanged(value?.fraction)) }
            }
            .store(in: &cancellables)

        engine.$errorInfo
            .sink { [weak self] info in
                guard let info else { return }
                Task { @MainActor in self?.reportError(info) }
            }
            .store(in: &cancellables)

        engine.clock.$currentTime
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.time(value)) }
            }
            .store(in: &cancellables)

        pip.$isPossible
            .sink { [weak self] value in
                Task { @MainActor in self?.emit(.pipPossible(value)) }
            }
            .store(in: &cancellables)

        pip.$isActive
            .sink { [weak self] value in
                Task { @MainActor in
                    guard let self else { return }
                    self.pipStopPolicy.handleActive(value)
                    if !value { self.pipStopRetryTask?.cancel() }
                    self.emit(.pipActive(value))
                }
            }
            .store(in: &cancellables)

        pip.events
            .sink { [weak self] event in
                Task { @MainActor in
                    guard let self else { return }
                    self.applyPiPEvent(event)
                    self.emit(.pip(Self.mapPiPEvent(event)))
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Programmatic PiP stop

    /// Routes one engine PiP event through the stop policy. Engine
    /// replacement events do not change the stop state: their map onto
    /// `PiPEvent.willStop` is an event-log convention, not a window close.
    private func applyPiPEvent(_ event: PictureInPictureSession.Event) {
        let policyEvent: PiPEvent?
        switch event {
        case .willStart: policyEvent = .willStart
        case .didStart: policyEvent = .didStart
        case .failedToStart(let message): policyEvent = .failedToStart(message)
        case .willStop: policyEvent = .willStop
        case .didStop: policyEvent = .didStop
        case .replacementStarted, .replaced, .replacementFailed: policyEvent = nil
        }
        guard let policyEvent else { return }
        let action = pipStopPolicy.handle(policyEvent, at: Self.uptime())
        switch action {
        case .stop: issuePiPStop()
        case .none:
            if !pipStopPolicy.hasArmedRetry { pipStopRetryTask?.cancel() }
        }
    }

    private func issuePiPStop() {
        pipSession?.stop()
        guard pipStopPolicy.hasArmedRetry else { return }
        pipStopRetryTask?.cancel()
        pipStopRetryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
                guard let self, self.pipStopPolicy.hasArmedRetry else { return }
                if self.pipStopPolicy.retryIfDue(at: Self.uptime()) == .stop {
                    self.pipSession?.stop()
                }
            }
        }
    }

    private static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func stateChanged(_ value: PlaybackState) {
        let mapped = Self.mapState(value)
        updateSleepAssertion(playing: mapped == .playing)
        emit(.state(mapped))
        if mapped == .ended { emit(.ended) }
    }

    private func reportError(_ info: PlaybackErrorInfo) {
        let failure = PlaybackFailure(
            kind: info.kind.rawValue,
            message: info.message,
            underlyingDomain: info.underlyingDomain,
            underlyingCode: info.underlyingCode,
            videoRoute: lastRoute,
            phase: lastPhase
        )
        emit(.error(failure))
    }

    private func emit(_ event: PlaybackEvent) {
        continuation?.yield(event)
    }

    /// Begins a fresh per-session event stream and finishes the previous
    /// session's stream (terminating its consumer cleanly). The coordinator
    /// calls this once per logical playback session, before loading.
    func beginSession() -> AsyncStream<PlaybackEvent> {
        continuation?.finish()
        let (stream, next) = AsyncStream.makeStream(of: PlaybackEvent.self,
                                                    bufferingPolicy: .bufferingNewest(1024))
        continuation = next
        #if DEBUG
        isSessionStreamClosed = false
        sessionGeneration &+= 1
        let generation = sessionGeneration
        next.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.isSessionStreamClosed = true
            }
        }
        #endif
        if engineStorage == nil {
            next.yield(.engineUnavailable(initError ?? "AetherEngine unavailable"))
        }
        return stream
    }

    // MARK: - Engine facts

    var currentTime: Double { engine?.currentTime ?? 0 }
    var duration: Double { engine?.duration ?? 0 }
    var bufferedPosition: Double { engine?.clock.bufferedPosition ?? 0 }
    var isPlaying: Bool { engine?.state == .playing }
    var isPiPPossible: Bool { pipSession?.isPossible ?? false }
    var isPiPActive: Bool { pipSession?.isActive ?? false }
    var isSeeking: Bool { engine?.isSeeking ?? false }
    var isBuffering: Bool { engine?.isBuffering ?? false }

    /// Full current engine snapshot for Playback Info / diagnostics.
    struct Snapshot: Sendable {
        var hasSession: Bool = false
        var state: EnginePlaybackState = .idle
        var phase: EnginePhase = .idle
        var format: EngineVideoFormat = .sdr
        var route: EngineVideoRoute = .none
        var audioDelivery: EngineAudioDelivery = .none
        var firstFrameReady: Bool = false
        var awaitingDisplaySwitch: Bool = false
        var isSeeking: Bool = false
        var isBuffering: Bool = false
        var startupProgress: Double?
        var startupStage: String?
        var duration: Double = 0
        var currentTime: Double = 0
        var pipPossible: Bool = false
        var pipActive: Bool = false
        var audioTrackCount: Int = 0
        var subtitleTrackCount: Int = 0
        var activeAudioTrackIndex: Int?
        var activeSubtitleTrackIndex: Int?
        var subtitleCueCount: Int = 0
        var activeChapters: [EngineChapter] = []
        var residentRanges: [ClosedRange<Double>] = []
        var rebufferProgress: Double?
        var hasSoftwareNowPlaying: Bool = false
        var backend: String = "none"
    }

    func snapshot() -> Snapshot {
        guard let engine else { return Snapshot() }
        var snap = Snapshot()
        snap.hasSession = engine.state != .idle
        snap.state = Self.mapState(engine.state)
        snap.phase = lastPhase
        snap.format = Self.mapFormat(engine.videoFormat)
        snap.route = Self.mapRoute(engine.videoRoute)
        snap.audioDelivery = Self.mapDelivery(engine.audioDelivery)
        snap.firstFrameReady = engine.hasFirstFrameReadyForDisplay
        snap.awaitingDisplaySwitch = engine.isAwaitingDisplaySwitch
        snap.isSeeking = engine.isSeeking
        snap.isBuffering = engine.isBuffering
        snap.startupProgress = engine.startupProgress?.fraction
        snap.startupStage = engine.startupProgress?.stage.rawValue
        snap.duration = engine.duration
        snap.currentTime = engine.currentTime
        snap.pipPossible = pipSession?.isPossible ?? false
        snap.pipActive = pipSession?.isActive ?? false
        snap.audioTrackCount = engine.audioTracks.count
        snap.subtitleTrackCount = engine.subtitleTracks.count
        snap.activeAudioTrackIndex = engine.activeAudioTrackIndex
        snap.activeSubtitleTrackIndex = engine.activeSubtitleTrackIndex
        snap.subtitleCueCount = engine.subtitleCues.count
        snap.activeChapters = engine.mediaChapters.map(Self.mapChapter)
        snap.residentRanges = engine.residentRanges
        snap.rebufferProgress = engine.rebufferProgress?.fraction
        snap.hasSoftwareNowPlaying = engine.softwareNowPlayingActive
        snap.backend = String(describing: engine.playbackBackend)
        return snap
    }

    // MARK: - PlaybackEngineHost

    @discardableResult
    func load(_ plan: EngineLoadPlan) async throws -> Double? {
        guard let engine else {
            throw PlaybackHostError.engineUnavailable(initError ?? "AetherEngine unavailable")
        }
        loadGeneration &+= 1
        let generation = loadGeneration
        discardScrubExtractor()
        var options = LoadOptions(httpHeaders: plan.headers.forTransport())
        options.preferredAudioLanguages = plan.preferredAudioLanguages
        options.preferredSubtitleLanguages = plan.preferredSubtitleLanguages
        if plan.preferHDR10BaseLayer {
            options.dolbyVisionHandling = .baseLayerOnlyForProfile7
        }
        do {
            let probe = try await engine.load(
                url: plan.source.url,
                startPosition: plan.startPosition,
                options: options,
                audioSourceStreamIndex: plan.audioSourceStreamIndex
            )
            if generation != loadGeneration { return nil }
            return probe?.durationSeconds
        } catch is CancellationError {
            // A superseded load is not a failure.
            if generation != loadGeneration { return nil }
            throw CancellationError()
        }
    }

    /// Scrub preview still for the active session at an **item-axis** second
    /// (what `currentTime`/`seek(to:)` use). Nil means "time only".
    ///
    /// Contract (AetherEngine): only sessions where `supportsCacheBackedStills`
    /// is true may serve stills; false (e.g. Dolby Vision P5/P10 without the
    /// reshaping trait) returns nil rather than attempting a doomed decode.
    /// The cache-backed `scrubThumbnail` path decodes bytes the session already
    /// holds and never opens a second connection. If the position is outside
    /// the resident window, a session-owned `FrameExtractor` decodes the
    /// nearest keyframe from the source (second demuxer/reopen, using the
    /// presentation axis map to convert item → source seconds); it never seeks
    /// playback, is released when the scrub ends, and is dropped on load/stop.
    func scrubThumbnail(at seconds: Double, maxWidth: Int = 320) async -> CGImage? {
        guard let engine, engine.supportsCacheBackedStills else { return nil }
        let generation = loadGeneration
        if let cached = await engine.scrubThumbnail(atSeconds: seconds, maxWidth: maxWidth) {
            guard !Task.isCancelled, generation == loadGeneration else { return nil }
            return cached
        }
        guard !Task.isCancelled, generation == loadGeneration else { return nil }
        // Source extractor runs on source PTS; the scrubber passes item time.
        guard let sourceSeconds = engine.presentationAxisMap.sourceSeconds(forItemSeconds: seconds) else {
            return nil
        }
        if scrubExtractor == nil {
            scrubExtractor = engine.makeFrameExtractor()
        }
        guard let extractor = scrubExtractor else { return nil }
        let image = await extractor.thumbnail(at: sourceSeconds, maxWidth: maxWidth)
        guard !Task.isCancelled, generation == loadGeneration else { return nil }
        return image
    }

    func play() { engine?.play() }
    func pause() { engine?.pause() }
    func togglePlayPause() { engine?.togglePlayPause() }

    func seek(to seconds: Double) async {
        guard let engine else { return }
        await engine.seek(to: seconds)
    }

    func seek(to seconds: Double, exact: Bool) async {
        guard let engine else { return }
        await engine.seek(to: seconds, exact: exact)
    }

    func setRate(_ rate: Float) { engine?.setRate(rate) }

    /// Playback volume 0...1 routed to the engine. The engine remembers
    /// `desiredVolume` across sessions (a pre-session write is not a no-op);
    /// the app re-asserts the persisted `PlayerPreferences.volume` at every
    /// load (gap increment #3, 2026-12-30).
    var volume: Float {
        get { engine?.volume ?? 1.0 }
        set { engine?.volume = min(max(newValue, 0), 1) }
    }

    func reloadAtCurrentPosition() async throws {
        guard let engine else { throw PlaybackHostError.engineUnavailable(initError ?? "unavailable") }
        try await engine.reloadAtCurrentPosition()
    }

    func stop(finalTeardown: Bool) {
        loadGeneration &+= 1
        discardScrubExtractor()
        updateSleepAssertion(playing: false)
        engine?.stop(resetDisplayCriteria: finalTeardown, finalTeardown: finalTeardown)
    }

    private func discardScrubExtractor() {
        guard let extractor = scrubExtractor else { return }
        scrubExtractor = nil
        Task { await extractor.shutdown() }
    }

    /// Called when the scrub preview hide/ends: close the host-owned still
    /// decoder (if any) and the engine's resident scrub decoders so no
    /// scrub-preview decoder outlives the gesture. Cached stills stay.
    func releaseScrubPreview() async {
        let extractor = scrubExtractor
        scrubExtractor = nil
        if let extractor { await extractor.shutdown() }
        if let engine { await engine.releaseScrubPreviewDecoders() }
    }

    func startPiP() { pipSession?.start() }

    /// Programmatic PiP stop shared by the chrome button, the View-menu item
    /// and the gate. A stop requested while AVKit is still starting the
    /// window is deferred to `didStart`; an unacknowledged stop is re-issued
    /// by `issuePiPStop()` (see `PiPStopPolicy`).
    func stopPiP() {
        // Seed engine truth: `$isActive` can already be true while the
        // policy's cached flag is stale (the sink's Task has not run yet),
        // which would otherwise drop this stop as a no-op. The rising edge
        // marks the start in flight, so the stop is deferred to `didStart`
        // instead of being lost.
        if pipSession?.isActive == true, !pipStopPolicy.isActive {
            pipStopPolicy.handleActive(true)
        }
        if pipStopPolicy.requestStop(at: Self.uptime()) == .stop {
            issuePiPStop()
        }
    }

    func selectAudioTrack(index: Int) {
        engine?.selectAudioTrack(index: index)
    }

    // MARK: - Subtitles, chapters, buffer (PlaybackKit mirrors)

    func selectSubtitleTrack(id: Int) {
        // The engine's `index:` parameter is the track id (`TrackInfo.id`).
        engine?.selectSubtitleTrack(index: id)
    }

    func clearSubtitle() {
        engine?.clearSubtitle()
    }

    // MARK: - External subtitle registration (gap increment #1)

    /// Registers a downloaded sidecar subtitle file as an engine external
    /// track. The track appears in `subtitleTracks` (`isExternal == true`) and
    /// is selectable through the normal subtitle menu; explicit host selection
    /// keeps authority over preferred-language auto-selection. Returns the
    /// engine track id (synthetic id space, never collides with AVStream ids).
    func addExternalSubtitleTrack(url: URL, name: String?, language: String?,
                                  isHearingImpaired: Bool, formatHint: String?) -> Int? {
        guard let engine else { return nil }
        let track = ExternalSubtitleTrack(
            url: url, name: name, language: language,
            isForced: false, isHearingImpaired: isHearingImpaired,
            isDefault: false, httpHeaders: nil, formatHint: formatHint)
        return engine.addExternalSubtitleTrack(track).id
    }

    /// Removes a registered external track; the engine clears the selection
    /// when the removed track was the active one.
    func removeExternalSubtitleTrack(id: Int) {
        engine?.removeExternalSubtitleTrack(id: id)
    }

    var currentSubtitleCues: [EngineSubtitleCue] {
        // Inline closure keeps the engine's `SubtitleCue` inferred: the name
        // collides with PlaybackKit's overlay `SubtitleCue` in this file.
        (engine?.subtitleCues ?? []).map { cue in
            let startMs = Int((cue.startTime * 1000).rounded())
            let endMs = max(startMs, Int((cue.endTime * 1000).rounded()))
            let placement = cue.placement.map {
                EngineSubtitlePlacement(alignment: $0.alignment, position: $0.position)
            }
            switch cue.body {
            case .text(let text):
                return EngineSubtitleCue(
                    id: cue.id, startMs: startMs, endMs: endMs,
                    text: text, richRuns: nil, image: nil,
                    placement: placement, isForced: cue.isForced
                )
            case .richText(let runs):
                return EngineSubtitleCue(
                    id: cue.id, startMs: startMs, endMs: endMs,
                    text: runs.map(\.text).joined(),
                    richRuns: runs.map {
                        SubtitleRichRun(text: $0.text, isBold: $0.isBold, isItalic: $0.isItalic)
                    },
                    image: nil, placement: placement, isForced: cue.isForced
                )
            case .image(let image):
                return EngineSubtitleCue(
                    id: cue.id, startMs: startMs, endMs: endMs,
                    text: nil, richRuns: nil,
                    image: EngineSubtitleImage(
                        cgImage: image.cgImage,
                        position: image.position,
                        canvasSize: image.canvasSize,
                        isForced: image.isForced
                    ),
                    placement: nil, isForced: cue.isForced
                )
            }
        }
    }

    var currentSubtitleTracks: [EngineSubtitleTrack] {
        (engine?.subtitleTracks ?? []).map(Self.mapSubtitleTrack)
    }

    func clearNowPlaying() {
        engine?.setNowPlayingInfo([:])
    }

    func setNowPlayingInfo(_ info: [String: Any]) {
        engine?.setNowPlayingInfo(info)
    }

    var maxSupportedRate: Float { engine?.maxSupportedRate ?? 2 }

    /// Attaches the one persistent surface to the window-level stage's hero
    /// container (Phase 5, Option B). Called exactly once, from the stage
    /// container's init; idempotent and never recreates the view. No engine
    /// `bind(view:)` / `unbind(view:)` is ever issued here or later.
    func attachSurface(to container: NSView) {
        if view.superview !== container {
            view.removeFromSuperview()
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
    }

    // MARK: - Sleep assertion

    private func updateSleepAssertion(playing: Bool) {
        if playing {
            guard sleepActivity == nil else { return }
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .userInitiated],
                reason: "Amberclad is playing video"
            )
        } else if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }

    // MARK: - Mapping

    static func mapState(_ value: PlaybackState) -> EnginePlaybackState {
        switch value {
        case .idle: return .idle
        case .loading: return .loading
        case .playing: return .playing
        case .paused: return .paused
        case .seeking: return .seeking
        case .ended: return .ended
        case .error(let message): return .error(message)
        }
    }

    static func mapPhase(_ value: PlaybackPhase) -> EnginePhase {
        switch value {
        case .idle: return .idle
        case .loading: return .loading
        case .playing: return .playing
        case .paused: return .paused
        case .seeking: return .seeking
        case .rebuffering: return .rebuffering
        case .stalled(let reconnecting): return .stalled(reconnecting: reconnecting)
        case .ended: return .ended
        case .error(let message): return .error(message)
        }
    }

    static func mapFormat(_ value: VideoFormat) -> EngineVideoFormat {
        switch value {
        case .sdr: return .sdr
        case .hdr10: return .hdr10
        case .hdr10Plus: return .hdr10Plus
        case .dolbyVision: return .dolbyVision
        case .hlg: return .hlg
        }
    }

    static func mapRoute(_ value: VideoRoute) -> EngineVideoRoute {
        switch value {
        case .none: return .none
        case .remoteBypass: return .remoteBypass
        case .loopback: return .loopback
        case .software: return .software
        case .audio: return .audio
        }
    }

    static func mapDelivery(_ value: AudioDelivery) -> EngineAudioDelivery {
        switch value {
        case .none: return .none
        case .noAudioInSource: return .noAudioInSource
        case .streamCopy: return .streamCopy
        case .bridged: return .bridged
        case .decoded: return .decoded
        case .droppedNoPipeline: return .droppedNoPipeline
        case .playerManaged: return .playerManaged
        }
    }

    static func mapPiPEvent(_ event: PictureInPictureSession.Event) -> PiPEvent {
        switch event {
        case .willStart: return .willStart
        case .didStart: return .didStart
        case .failedToStart(let message): return .failedToStart(message)
        case .willStop: return .willStop
        case .didStop: return .didStop
        case .replacementStarted, .replaced, .replacementFailed: return .willStop
        }
    }

    static func mapSubtitleTrack(_ track: TrackInfo) -> EngineSubtitleTrack {
        EngineSubtitleTrack(
            id: track.id,
            name: track.name,
            codec: track.codec,
            language: track.language,
            isDefault: track.isDefault,
            isForced: track.isForced,
            isHearingImpaired: track.isHearingImpaired,
            isCommentary: track.isCommentary,
            isExternal: track.isExternal,
            isNativelyRenderedSubtitle: track.isNativelyRenderedSubtitle
        )
    }

    static func mapChapter(_ chapter: ChapterInfo) -> EngineChapter {
        EngineChapter(
            id: chapter.id,
            name: chapter.name,
            startSeconds: chapter.startSeconds,
            durationSeconds: chapter.durationSeconds
        )
    }

    // MARK: - Track listings for the Audio menu

    struct AudioTrackOption: Sendable, Identifiable, Equatable {
        var id: Int
        var title: String
        var isAtmos: Bool
    }

    func audioTrackOptions() -> [AudioTrackOption] {
        guard let tracks = engine?.audioTracks else { return [] }
        return tracks.map { track in
            var title = track.name
            if let language = track.language, !language.isEmpty, track.name.isEmpty { title = language }
            if track.channels > 0 { title += " · \(track.channels) ch" }
            if track.isAtmos { title += " · Atmos" }
            return AudioTrackOption(id: track.id, title: title, isAtmos: track.isAtmos)
        }
    }

    // MARK: - Track listings for the Subtitles menu

    struct SubtitleTrackOption: Sendable, Identifiable, Equatable {
        /// Engine track id (`EngineSubtitleTrack.id`).
        var id: Int
        /// Honest menu label: language, codec, Forced / SDH / Commentary /
        /// External flags, then the presentation mode.
        var title: String
        var language: String?
        var codec: String
        var isForced: Bool
        var isHearingImpaired: Bool
        var isCommentary: Bool
        var isExternal: Bool
        var isNativelyRendered: Bool
        /// "Engine native" when the backend renders the track itself, else "Overlay".
        var modeLabel: String
    }

    /// Track options for the Subtitles menu. `burnedIn` is true only when the
    /// live route is known to burn subtitles into the video pixels; the app
    /// passes false today (no plan/decision field reports burn-in) so rows are
    /// labelled "Engine native" / "Overlay" honestly and never "Burn-in" on a
    /// guess.
    func subtitleTrackOptions(burnedIn: Bool = false) -> [SubtitleTrackOption] {
        currentSubtitleTracks.map { track in
            let label = SubtitleTrackPresentation.label(for: track, isBurnedIn: burnedIn)
            return SubtitleTrackOption(
                id: track.id,
                title: label.title,
                language: track.language,
                codec: track.codec.trimmingCharacters(in: .whitespacesAndNewlines),
                isForced: track.isForced,
                isHearingImpaired: track.isHearingImpaired,
                isCommentary: track.isCommentary,
                isExternal: track.isExternal,
                isNativelyRendered: label.isNativelyRendered,
                modeLabel: label.modeLabel
            )
        }
    }
}

enum PlaybackHostError: Error, LocalizedError {
    case engineUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .engineUnavailable(let message): return message
        }
    }
}
