#if DEBUG
import AppKit
import Foundation
import PlaybackKit
import PlexKit

/// DEBUG-only Phase 5 Wave D Step 15 gate: set
/// `AMBERCLAD_PRESENTATION_GATE=<ratingKey>` (or `=1` for the canonical
/// ep 1142) in the environment to drive the **real** app playback session
/// through the persistent surface's presentation stack and verify it never
/// reloads, detaches, or changes format.
///
/// After the first frame it cycles the live session 50 times through the
/// presentation states that exist after Q14 (`inline → mini → inline` and
/// `inline → full-screen stage (⇧⌘F) → inline`; there is no theater mode),
/// sampling the engine snapshot after every steady transition, and runs 5
/// PiP start/stop rounds. It finishes with an ordinary quit-path teardown
/// (final `stopped`, bounded sync flush) and quits.
///
/// Design choice (documented in `docs/phase-5/gate-evidence/README.md`):
/// this gate drives the app's REAL `AppState` / `PlaybackCoordinator` /
/// `PlayerPresentationController` session (`app.play`, `app.minimizePlayer`,
/// `app.restorePlayer`, `presentation.toggleFullscreenStage`, PiP on the
/// coordinator) instead of a private host — the route push/pop, stage
/// controller, stage host and coordinator event pump are exactly the ones
/// the player uses. That means it is a real watch session: it starts at
/// position 0 with `startFromBeginning: true`, is hard-capped well below the
/// 95 % watched threshold (25 % of duration or 600 s, whichever is lower),
/// never reaches it and therefore never scrobbles; normal bounded timeline
/// progress and one final `stopped` are sent. Use ep 1142 with the
/// pre/post capture + restore protocol in
/// `docs/phase-2/scripts/smoke-watch-state.py`.
///
/// This is a developer smoke trigger, not a shipping feature: compiled out
/// of Release, and it refuses to run when the app already has a playback
/// session (it never creates a second concurrent session).
@MainActor
enum PresentationGate {
    /// `AMBERCLAD_PRESENTATION_GATE` rating key; nil when unset/zero or when
    /// the legacy `AMBERCLAD_PLAYBACK_GATE` is set (that gate owns the launch
    /// and terminates the app itself).
    static var requestedRatingKey: String? {
        let env = ProcessInfo.processInfo.environment
        if let legacy = env["AMBERCLAD_PLAYBACK_GATE"], !legacy.isEmpty, legacy != "0" { return nil }
        guard let raw = env["AMBERCLAD_PRESENTATION_GATE"], !raw.isEmpty, raw != "0" else { return nil }
        return raw == "1" ? "1142" : raw
    }

    static let presentationCycles = 50
    static let pipRounds = 5
    /// One PiP start/stop round after every `pipEvery`-th presentation cycle.
    static let pipEvery = 10
    /// Hard playhead safety cap (seconds): the gate starts at position 0 and
    /// aborts before the playhead can approach the server's watched threshold.
    static let playheadSafetyCap: Double = 600
    static let transitionTimeout: TimeInterval = 5
    static let startupTimeout: TimeInterval = 30
    static let pipTimeout: TimeInterval = 5
    static let listenerCloseTimeout: TimeInterval = 2.5

    private static var running = false

    static func runIfRequested(app: AppState) async {
        guard let ratingKey = requestedRatingKey, !running else { return }
        running = true
        defer { running = false }
        await run(app: app, ratingKey: ratingKey)
    }

    // MARK: - Run

    private static func run(app: AppState, ratingKey: String) async {
        Log.note("PRESENTATION GATE start ratingKey=\(ratingKey) sandboxed=\(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil) cycles=\(presentationCycles) pip=\(pipRounds) watchState=startFromBeginning(0)")
        guard app.phase == .ready, let playback = app.playback else {
            Log.note("PRESENTATION GATE FAIL cycles=0 pip=0 criterion=not-ready")
            NSApp.terminate(nil)
            return
        }
        // Never create a second concurrent session against the single host:
        // if the user already has playback running, refuse before touching it.
        guard !playback.active else {
            Log.note("PRESENTATION GATE FAIL cycles=0 pip=0 criterion=concurrent-session — app playback is already active; refusing to start a second session")
            NSApp.terminate(nil)
            return
        }

        let state = RunState(app: app, playback: playback)
        app.play(ratingKey: ratingKey, startFromBeginning: true)

        let started = await waitForStartup(state)
        if started {
            await runCycles(state)
        }
        await finish(state)
        NSApp.terminate(nil)
    }

    private static func waitForStartup(_ state: RunState) async -> Bool {
        let playback = state.playback
        let deadline = Date().addingTimeInterval(startupTimeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if let failure = playback.failure {
                state.record("startup", "failure=\(PlexRedactor.redact(failure.message))")
                return false
            }
            if playback.active, playback.ended {
                state.record("startup", "session ended before the first frame")
                return false
            }
            if playback.active, playback.state == .playing,
               playback.firstFrameReady, playback.host.snapshot().firstFrameReady,
               state.presentation.output.phase == .inline {
                Log.note("PRESENTATION GATE ready state=\(playback.state) firstFrame=true phase=inline format=\(playback.host.snapshot().format.rawValue) duration=\(String(format: "%.1f", playback.duration)) cap=\(String(format: "%.0f", state.playheadCap))")
                _ = state.sample(cycle: 0, step: "start")
                return state.failure == nil
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        state.record("startup", "first frame / playing / inline not reached within \(Int(startupTimeout))s phase=\(phaseLabel(state.presentation.output.phase)) state=\(playback.state) active=\(playback.active)")
        return false
    }

    private static func runCycles(_ state: RunState) async {
        let app = state.app
        let playback = state.playback
        let presentation = state.presentation

        for cycle in 1...presentationCycles {
            state.cycle = cycle

            // --- inline → mini → inline (Back's minimize rule, Q16 pop) ---
            guard app.isPlayerOnTop else {
                state.record("route-mini", "cycle=\(cycle) player route not on top before minimize")
                return
            }
            app.minimizePlayer()
            guard await state.waitForPhase(.mini) else {
                state.record("phase-mini", "cycle=\(cycle) timeout=\(Int(transitionTimeout))s phase=\(phaseLabel(presentation.output.phase))")
                return
            }
            if app.isPlayerOnTop {
                state.record("route-mini", "cycle=\(cycle) player route still on top after minimize (Q16 pop missing)")
                return
            }
            guard state.sample(cycle: cycle, step: "mini") else { return }

            app.restorePlayer()
            guard await state.waitForPhase(.inline) else {
                state.record("phase-inline", "cycle=\(cycle) restore timeout=\(Int(transitionTimeout))s phase=\(phaseLabel(presentation.output.phase))")
                return
            }
            if !app.isPlayerOnTop {
                state.record("route-restore", "cycle=\(cycle) player route not pushed back by restore")
                return
            }
            guard state.sample(cycle: cycle, step: "inline") else { return }

            // --- inline → full-screen stage (⇧⌘F) → inline ---
            guard app.canToggleStagePresentation else {
                state.record("phase-fullscreen", "cycle=\(cycle) stage toggle unavailable phase=\(phaseLabel(presentation.output.phase))")
                return
            }
            presentation.toggleFullscreenStage()
            guard await state.waitForPhase(.fullscreen) else {
                state.record("phase-fullscreen", "cycle=\(cycle) timeout=\(Int(transitionTimeout))s phase=\(phaseLabel(presentation.output.phase))")
                return
            }
            guard state.sample(cycle: cycle, step: "fullscreen") else { return }

            presentation.toggleFullscreenStage()
            guard await state.waitForPhase(.inline) else {
                state.record("phase-inline", "cycle=\(cycle) fullscreen exit timeout=\(Int(transitionTimeout))s phase=\(phaseLabel(presentation.output.phase))")
                return
            }
            guard state.sample(cycle: cycle, step: "inline") else { return }

            state.completedCycles = cycle
            let snap = playback.host.snapshot()
            Log.note("PRESENTATION GATE cycle \(cycle)/\(presentationCycles) ok time=\(String(format: "%.2f", snap.currentTime)) state=\(snap.state) format=\(snap.format.rawValue) phase=\(phaseLabel(presentation.output.phase))")

            // --- 5× PiP start/stop rounds, every 10th cycle ---
            if cycle % pipEvery == 0 {
                let round = cycle / pipEvery
                guard await runPiPRound(state, cycle: cycle, round: round) else { return }
            }
        }
    }

    private static func runPiPRound(_ state: RunState, cycle: Int, round: Int) async -> Bool {
        let playback = state.playback
        let eventTail = { playback.eventLog.filter { $0.contains("pip") }.suffix(4).joined(separator: " | ") }

        playback.startPiP()
        guard await state.waitForPiP(active: true) else {
            state.record("pip-start", "cycle=\(cycle) round=\(round) isPiPPossible=\(playback.isPiPPossible) events=[\(eventTail())]")
            return false
        }
        guard state.sample(cycle: cycle, step: "pip-active") else { return false }

        playback.stopPiP()
        guard await state.waitForPiP(active: false) else {
            state.record("pip-stop", "cycle=\(cycle) round=\(round) isPiPPossible=\(playback.isPiPPossible) events=[\(eventTail())]")
            return false
        }
        state.pipCompleted = round
        guard state.sample(cycle: cycle, step: "pip-stopped") else { return false }
        Log.note("PRESENTATION GATE pip \(round)/\(pipRounds) ok cycle=\(cycle) piPActive=\(playback.isPiPActive)")
        return true
    }

    // MARK: - Teardown + verdict

    private static func finish(_ state: RunState) async {
        let app = state.app
        let playback = state.playback
        let finalSnap = playback.host.snapshot()
        let finalTime = finalSnap.currentTime
        let capAtStop = state.playheadCap
        let completed = state.completedCycles
        let pips = state.pipCompleted

        // Ordinary quit-path teardown: stops the session (one final `stopped`
        // through the existing sync chain, awaited), hides the surface, and
        // pops the player route. No engine detach/bind is issued by the gate.
        await playback.prepareForQuit()
        app.presentation.stopAndHide()
        if app.isPlayerOnTop { app.pop() }

        let listenerClosed = await waitForListenerClose(playback.host)
        if !listenerClosed {
            state.record("listener-closed", "session event stream consumer did not terminate within \(listenerCloseTimeout)s after teardown")
        }

        let passed = state.failure == nil
            && completed == presentationCycles
            && pips == pipRounds
            && listenerClosed
        let reason: String
        if let failure = state.failure {
            reason = failure
        } else if completed != presentationCycles {
            reason = "cycles-incomplete"
        } else if pips != pipRounds {
            reason = "pip-incomplete"
        } else {
            reason = "listener-closed"
        }

        Log.note("PRESENTATION GATE summary completedCycles=\(completed) pipRounds=\(pips) samples=\(state.samples) state=\(finalSnap.state) finalTime=\(String(format: "%.2f", finalTime)) playheadCap=\(String(format: "%.0f", capAtStop)) firstFormat=\(state.firstFormat ?? "nil") listenerClosed=\(listenerClosed)")
        Log.note("PRESENTATION GATE \(passed ? "PASS" : "FAIL") cycles=\(completed) pip=\(pips)\(passed ? "" : " criterion=\(reason)")")
    }

    private static func waitForListenerClose(_ host: PlaybackHost) async -> Bool {
        let deadline = Date().addingTimeInterval(listenerCloseTimeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if host.isSessionStreamClosed { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return host.isSessionStreamClosed
    }

    private static func phaseLabel(_ phase: PlayerPresentationPhase) -> String {
        PlaybackCoordinator.presentationPhaseLabel(phase)
    }

    // MARK: - Run state + criteria

    /// First-violation latch plus the per-sample PASS criteria. All sampling
    /// is on the main actor, driven from the gate task; no listener task of
    /// its own (the app's single coordinator event pump is the listener, and
    /// `PlaybackHost.isSessionStreamClosed` proves it closes on teardown).
    @MainActor
    final class RunState {
        let app: AppState
        let playback: PlaybackCoordinator
        let presentation: PlayerPresentationController

        /// First violated criterion (PASS reports none). Subsequent violations
        /// are ignored so the final line names the first one.
        private(set) var failure: String?
        private(set) var samples = 0
        var cycle = 0
        var completedCycles = 0
        var pipCompleted = 0

        private var baselineLoadLines: Set<String> = []
        private var baselineEstablished = false
        private(set) var firstFormat: String?
        private var firstCoordinatorFormat: String?
        private var lastTime: Double = 0
        private var surfaceContainerID: ObjectIdentifier?
        private var surfaceWindowID: ObjectIdentifier?

        init(app: AppState, playback: PlaybackCoordinator) {
            self.app = app
            self.playback = playback
            self.presentation = app.presentation
        }

        /// Hard watch-state safety cap: never beyond 25 % of the item or
        /// 600 s, whichever is lower (ep 1142 at 2573.6 s → 600 s ≈ 23.3 %,
        /// far below the server's 95 % watched threshold).
        var playheadCap: Double {
            let duration = playback.duration
            return duration > 0 ? min(PresentationGate.playheadSafetyCap, duration * 0.25)
                                : PresentationGate.playheadSafetyCap
        }

        func record(_ criterion: String, _ detail: String) {
            guard failure == nil else { return }
            failure = criterion
            Log.note("PRESENTATION GATE violation criterion=\(criterion) \(detail)")
        }

        /// Samples the engine snapshot once and checks every PASS criterion:
        /// `state == .playing`, `currentTime` monotonic non-decreasing,
        /// `videoFormat` never changes, `firstFrameReady` stays true, no new
        /// `load` event line, the persistent surface stays attached to the
        /// same window-level stage, and the playhead stays under the safety cap.
        @discardableResult
        func sample(cycle: Int, step: String) -> Bool {
            let host = playback.host
            let snap = host.snapshot()
            let time = snap.currentTime
            let engineFormat = snap.format.rawValue
            let coordinatorFormat = playback.videoFormat?.rawValue
            let hostReady = snap.firstFrameReady
            let coordinatorReady = playback.firstFrameReady
            let cap = playheadCap
            let loadLines = Set(playback.eventLog.filter { $0.contains("load[") })
            if !baselineEstablished {
                baselineLoadLines = loadLines
                baselineEstablished = true
            }
            let newLoadLines = loadLines.subtracting(baselineLoadLines)

            if snap.state != .playing || playback.state != .playing {
                record("state-playing", "cycle=\(cycle) step=\(step) host=\(snap.state) coordinator=\(playback.state) phase=\(PresentationGate.phaseLabel(presentation.output.phase))")
            }
            if time + 0.01 < lastTime {
                record("currentTime-monotonic", "cycle=\(cycle) step=\(step) previous=\(String(format: "%.2f", lastTime)) now=\(String(format: "%.2f", time))")
            }
            if time > lastTime { lastTime = time }
            if time > cap {
                record("playhead-safety-bound", "cycle=\(cycle) step=\(step) time=\(String(format: "%.2f", time)) cap=\(String(format: "%.0f", cap))")
            }

            if firstFormat == nil { firstFormat = engineFormat }
            if engineFormat != firstFormat {
                record("videoFormat-stable", "cycle=\(cycle) step=\(step) first=\(firstFormat ?? "nil") now=\(engineFormat)")
            }
            if firstCoordinatorFormat == nil, let coordinatorFormat {
                firstCoordinatorFormat = coordinatorFormat
            }
            if let first = firstCoordinatorFormat, let coordinatorFormat, coordinatorFormat != first {
                record("videoFormat-stable", "cycle=\(cycle) step=\(step) coordinator first=\(first) now=\(coordinatorFormat)")
            }

            if !(hostReady && coordinatorReady) {
                record("firstFrameReady", "cycle=\(cycle) step=\(step) host=\(hostReady) coordinator=\(coordinatorReady)")
            }

            if !newLoadLines.isEmpty {
                record("no-load-reemit", "cycle=\(cycle) step=\(step) new=\(newLoadLines.sorted().joined(separator: " | "))")
            }

            let containerID = host.view.superview.map(ObjectIdentifier.init)
            let windowID = host.view.window.map(ObjectIdentifier.init)
            if surfaceContainerID == nil {
                surfaceContainerID = containerID
                surfaceWindowID = windowID
                if containerID == nil || windowID == nil {
                    record("surface-attached", "cycle=\(cycle) step=\(step) persistent surface is not in a visible window")
                }
            } else if containerID != surfaceContainerID || windowID == nil || windowID != surfaceWindowID {
                record("surface-attached", "cycle=\(cycle) step=\(step) surface superview/window changed (reparented or detached)")
            }

            samples += 1
            Log.note("PRESENTATION GATE sample cycle=\(cycle) step=\(step) phase=\(PresentationGate.phaseLabel(presentation.output.phase)) state=\(snap.state) time=\(String(format: "%.2f", time)) format=\(engineFormat) coordinatorFormat=\(coordinatorFormat ?? "nil") firstFrame=\(hostReady) loads=\(loadLines.count) cap=\(String(format: "%.0f", cap))")
            return failure == nil
        }

        func waitForPhase(_ target: PlayerPresentationPhase, timeout: TimeInterval = PresentationGate.transitionTimeout) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if Task.isCancelled { return false }
                if presentation.output.phase == target { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return presentation.output.phase == target
        }

        func waitForPiP(active: Bool, timeout: TimeInterval = PresentationGate.pipTimeout) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if Task.isCancelled { return false }
                if playback.isPiPActive == active { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return playback.isPiPActive == active
        }
    }
}
#endif
