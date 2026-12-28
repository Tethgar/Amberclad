import CoreGraphics
import Foundation

// The presentation phase machine and its derived opacities are adapted from
// SwifTube's `PlayerPresentationCoordinator` (Copyright (c) 2026 Avaneesh
// Inamdar, MIT License), reduced to a pure, UI-free value type for Amberclad.
// Amberclad uses inline / mini / fullscreen / PiP states (no Shorts)
// and keeps all playback/sync side effects outside this model.

/// What a layout morph is moving toward (or away from on cancel).
public enum MorphKind: Sendable, Equatable, Hashable {
    /// inline / fullscreen → mini.
    case minimize
    /// mini → inline (peek, await inline anchor, flight).
    case restore
    /// inline → fullscreen stage (and back).
    case fullscreen
    /// mini → hidden (stop, with the shrink/fade close animation).
    case close
}

/// What initiated a transition. `.pull` is the only trigger that consults the
/// two-bump pull confirmation gate.
public enum PlayerTransitionTrigger: Sendable, Equatable, Hashable {
    case programmatic
    case navigation
    case pull
    case miniScroll
    case fullscreen
    case close
}

/// A measured anchor rect the surface is waiting for.
public enum AnchorRole: Sendable, Equatable, Hashable {
    case inline
    case fullscreen
}

/// Complete presentation phase of the single persistent player surface.
public enum PlayerPresentationPhase: Sendable, Equatable {
    /// No surface is shown and no playback surface is live.
    case hidden
    /// Docked in the page placeholder at 16:9.
    case inline
    /// Floating bottom-trailing mini player.
    case mini
    /// Full-screen stage filling the stage bounds.
    case fullscreen
    /// An interactive gesture is driving a morph 1:1.
    case tracking(MorphKind, PlayerTransitionTrigger)
    /// A spring is driving a morph to its endpoint. `committed == false`
    /// means the flight is bouncing back to where it came from.
    case settling(MorphKind, committed: Bool)
    /// Waiting for a destination anchor measurement (with a timeout).
    case awaitingAnchor(AnchorRole)
    /// Mini player shrinking/fading out to hidden.
    case closing
}

/// Events accepted by `PlayerPresentationModel`.
public enum PlayerPresentationEvent: Sendable, Equatable {
    /// Requests a phase-to-phase morph from the current live phase.
    case beginMorph(MorphKind, PlayerTransitionTrigger)
    /// Reports a measured anchor rect (resolves `awaitingAnchor`, or refreshes
    /// the live inline anchor while steady).
    case anchorMeasured(PlayerSurfaceRect)
    /// Reports that the awaiting-anchor deadline elapsed without a measurement.
    case anchorTimeout
    /// Begins a 1:1 interactive gesture driving `kind` from the current phase.
    case gestureBegan(MorphKind, PlayerTransitionTrigger, PlayerGestureSpec)
    /// Updates the active gesture with cumulative raw travel (points).
    case gestureMoved(rawDistance: CGFloat)
    /// Ends the active gesture at `now`. The model computes the release
    /// verdict from its own `PlayerGestureTracker` (the single source of truth
    /// for progress, velocity, and commit/cancel), so callers never supply
    /// release values.
    case gestureEnded(now: TimeInterval)
    /// Updates the Reduce Motion preference.
    case reduceMotionChanged(Bool)
    /// A pure time tick; checks the anchor deadline. `advance(by:)` integrates
    /// springs and advances the model clock.
    case tick
}

/// Opacities of the three chrome families at the current moment.
public struct PlayerChromeOpacities: Sendable, Equatable {
    public var inline: Double
    public var mini: Double
    public var fullscreen: Double

    public init(inline: Double = 0, mini: Double = 0, fullscreen: Double = 0) {
        self.inline = inline
        self.mini = mini
        self.fullscreen = fullscreen
    }

    public static let zero = PlayerChromeOpacities()
}

/// Hit-testing gates derived from the current phase. The stage view only
/// accepts pointer events for the rect/gates that are `true`.
public struct PlayerHitTesting: Sendable, Equatable {
    public var isInlineChromeHittable: Bool
    public var isMiniHittable: Bool
    public var isFullscreenBackdropHittable: Bool
    public var isFullscreenChromeHittable: Bool

    public init(isInlineChromeHittable: Bool = false, isMiniHittable: Bool = false,
                isFullscreenBackdropHittable: Bool = false,
                isFullscreenChromeHittable: Bool = false) {
        self.isInlineChromeHittable = isInlineChromeHittable
        self.isMiniHittable = isMiniHittable
        self.isFullscreenBackdropHittable = isFullscreenBackdropHittable
        self.isFullscreenChromeHittable = isFullscreenChromeHittable
    }

    public static let none = PlayerHitTesting()
}

/// Derived presentation values for one moment of the phase machine. All
/// values are computed from the model; nothing here touches playback or sync.
public struct PlayerPresentationOutput: Sendable, Equatable {
    public var phase: PlayerPresentationPhase
    public var transitionProgress: Double
    public var surfaceRect: PlayerSurfaceRect?
    public var surfaceOpacity: Double
    public var chromeOpacities: PlayerChromeOpacities
    public var backdropOpacity: Double
    public var shadowWeight: Double
    public var hitTesting: PlayerHitTesting
    public var needsAnchor: AnchorRole?

    public init(phase: PlayerPresentationPhase,
                transitionProgress: Double = 0,
                surfaceRect: PlayerSurfaceRect? = nil,
                surfaceOpacity: Double = 0,
                chromeOpacities: PlayerChromeOpacities = .zero,
                backdropOpacity: Double = 0,
                shadowWeight: Double = 0,
                hitTesting: PlayerHitTesting = .none,
                needsAnchor: AnchorRole? = nil) {
        self.phase = phase
        self.transitionProgress = transitionProgress
        self.surfaceRect = surfaceRect
        self.surfaceOpacity = surfaceOpacity
        self.chromeOpacities = chromeOpacities
        self.backdropOpacity = backdropOpacity
        self.shadowWeight = shadowWeight
        self.hitTesting = hitTesting
        self.needsAnchor = needsAnchor
    }
}

/// Pure presentation state machine for the persistent player surface.
///
/// Feed events through `handle(_:now:)` and integrate time with
/// `advance(by:)`; both return the derived `PlayerPresentationOutput`.
/// Illegal transitions are ignored and leave the model untouched. The model
/// never pauses, seeks, or reports playback — it only describes geometry,
/// chrome, and hit-testing.
public struct PlayerPresentationModel: Sendable, Equatable {
    public private(set) var phase: PlayerPresentationPhase = .hidden

    /// Stage bounds in top-left stage coordinates. Update when the stage
    /// resizes; mini/fullscreen fallbacks are derived from it.
    public var stage: CGRect
    /// Current Reduce Motion preference: programmatic morphs and gesture
    /// releases cut to their endpoint while gesture tracking stays 1:1.
    /// Change it through `.reduceMotionChanged(_:)` so a flight already in
    /// progress is cut as well; direct assignment is intentionally unavailable.
    public private(set) var reduceMotion: Bool
    /// How long `awaitingAnchor` waits before falling back to proxy geometry.
    public var anchorTimeout: TimeInterval
    /// When the page most recently reached the top, if known. Drives
    /// `WatchPullTriggerPolicy` for pull gestures.
    public var topEntryTime: TimeInterval?
    /// Model clock: set by `handle(_:now:)` and advanced by `advance(by:)`.
    public private(set) var now: TimeInterval = 0
    public private(set) var transitionProgress: Double = 0

    public private(set) var pullGate = WatchPullConfirmationGate()
    public private(set) var tracker: PlayerGestureTracker?
    private var spring: PlayerSpringSolver?
    private var inlineAnchor: PlayerSurfaceRect?

    private var flightOrigin: PlayerPresentationPhase = .hidden
    private var destination: PlayerPresentationPhase = .hidden
    private var landingPhase: PlayerPresentationPhase = .hidden
    private var sourceRect: PlayerSurfaceRect?
    private var targetRect: PlayerSurfaceRect?
    private var landingRect: PlayerSurfaceRect?
    private var pendingMorphKind: MorphKind = .minimize
    private var pendingSpec: PlayerSpringSpec = .programmaticRestore
    private var pendingInitialVelocity: Double = 0
    private var pendingPeek: Double = 0
    private var anchorDeadline: TimeInterval?

    public init(stage: CGRect = .zero, reduceMotion: Bool = false, anchorTimeout: TimeInterval = 0.25) {
        self.stage = stage
        self.reduceMotion = reduceMotion
        self.anchorTimeout = anchorTimeout
    }

    // MARK: - Public API

    /// Processes one event at clock time `now` and returns the derived output.
    @discardableResult
    public mutating func handle(_ event: PlayerPresentationEvent, now: TimeInterval) -> PlayerPresentationOutput {
        self.now = now
        switch event {
        case .beginMorph(let kind, let trigger):
            beginMorph(kind: kind, trigger: trigger, now: now)
        case .anchorMeasured(let rect):
            anchorMeasured(rect)
        case .anchorTimeout:
            if case .awaitingAnchor = phase {
                anchorTimedOut()
            }
        case .gestureBegan(let kind, let trigger, let spec):
            beginGesture(kind: kind, trigger: trigger, spec: spec, now: now)
        case .gestureMoved(let rawDistance):
            moveGesture(rawDistance: rawDistance, now: now)
        case .gestureEnded(let releaseTime):
            endGesture(at: releaseTime)
        case .reduceMotionChanged(let enabled):
            setReduceMotion(enabled)
        case .tick:
            _ = checkAnchorTimeout()
        }
        return output()
    }

    /// Advances the clock and any running spring by `dt` seconds.
    @discardableResult
    public mutating func advance(by dt: TimeInterval) -> PlayerPresentationOutput {
        guard dt > 0, dt.isFinite else { return output() }
        now += dt
        if checkAnchorTimeout() {
            return output()
        }
        if var solver = spring {
            let settled = solver.advance(by: dt)
            spring = solver
            transitionProgress = solver.position
            if settled {
                finishFlight()
            }
        }
        return output()
    }

    /// Current derived output without mutating the model.
    public func output() -> PlayerPresentationOutput {
        switch phase {
        case .hidden:
            return PlayerPresentationOutput(phase: .hidden)

        case .inline:
            guard let rect = liveRect(for: .inline) else {
                return PlayerPresentationOutput(phase: .inline)
            }
            return PlayerPresentationOutput(
                phase: .inline,
                transitionProgress: 1,
                surfaceRect: rect,
                surfaceOpacity: 1,
                chromeOpacities: PlayerChromeOpacities(inline: 1),
                backdropOpacity: 0,
                shadowWeight: 0,
                hitTesting: PlayerHitTesting(isInlineChromeHittable: true),
                needsAnchor: nil
            )

        case .mini:
            guard let rect = liveRect(for: .mini) else {
                return PlayerPresentationOutput(phase: .mini)
            }
            return PlayerPresentationOutput(
                phase: .mini,
                transitionProgress: 1,
                surfaceRect: rect,
                surfaceOpacity: 1,
                chromeOpacities: PlayerChromeOpacities(mini: 1),
                backdropOpacity: 0,
                shadowWeight: 1,
                hitTesting: PlayerHitTesting(isMiniHittable: true),
                needsAnchor: nil
            )

        case .fullscreen:
            guard let rect = liveRect(for: .fullscreen) else {
                return PlayerPresentationOutput(phase: .fullscreen)
            }
            return PlayerPresentationOutput(
                phase: .fullscreen,
                transitionProgress: 1,
                surfaceRect: rect,
                surfaceOpacity: 1,
                chromeOpacities: PlayerChromeOpacities(fullscreen: 1),
                backdropOpacity: 1,
                shadowWeight: 0,
                hitTesting: PlayerHitTesting(
                    isFullscreenBackdropHittable: true,
                    isFullscreenChromeHittable: true
                ),
                needsAnchor: nil
            )

        case .tracking(let kind, _):
            if kind == .restore {
                return peekOutput(progress: transitionProgress, needsAnchor: nil)
            }
            return flightOutput(progress: transitionProgress)

        case .settling(let kind, let committed):
            if kind == .restore && !committed {
                return peekOutput(progress: transitionProgress, needsAnchor: nil)
            }
            return flightOutput(progress: transitionProgress)

        case .closing:
            return closeOutput()

        case .awaitingAnchor(let role):
            if sourceRect == nil {
                return PlayerPresentationOutput(
                    phase: phase,
                    surfaceOpacity: 0,
                    needsAnchor: role
                )
            }
            if role == .inline, flightOrigin == .mini, liveRect(for: .mini) != nil {
                // Hold the peek preview at the same rect/chrome as the flight's
                // p = 0 output; only the reported flight progress resets to 0.
                return peekOutput(progress: pendingPeek, needsAnchor: .inline, reportedProgress: 0)
            }
            // Hold the pre-morph steady appearance (the flight's p = 0
            // values) while the destination anchor is being measured, so a
            // slow layout pass never pops chrome/backdrop/shadows 1 -> 0 -> 1.
            let chrome = derivedChrome(origin: flightOrigin, destination: destination, p: 0)
            let backdrop = derivedBackdrop(origin: flightOrigin, destination: destination, p: 0)
            let shadow = derivedShadow(origin: flightOrigin, destination: destination, p: 0)
            return PlayerPresentationOutput(
                phase: phase,
                transitionProgress: 0,
                surfaceRect: sourceRect,
                surfaceOpacity: 1,
                chromeOpacities: chrome,
                backdropOpacity: backdrop,
                shadowWeight: shadow,
                hitTesting: hitTesting(chrome: chrome, backdrop: backdrop),
                needsAnchor: role
            )
        }
    }

    // MARK: - Live rects

    private var hasStage: Bool {
        stage.width > 1 && stage.height > 1
    }

    private func liveRect(for livePhase: PlayerPresentationPhase) -> PlayerSurfaceRect? {
        switch livePhase {
        case .inline:
            if let inlineAnchor { return inlineAnchor }
            guard hasStage else { return nil }
            return PlayerStageGeometry.inlineRect(fitting: stage, in: stage)
        case .mini:
            guard hasStage else { return nil }
            return PlayerStageGeometry.miniRect(in: stage)
        case .fullscreen:
            guard hasStage else { return nil }
            return PlayerStageGeometry.fullscreenRect(in: stage)
        default:
            return nil
        }
    }

    // MARK: - Morphs

    private mutating func beginMorph(kind: MorphKind, trigger: PlayerTransitionTrigger, now: TimeInterval) {
        switch (phase, kind) {
        case (.hidden, .restore):
            // Activation with no visible surface: wait for the measured
            // inline anchor and attach directly (no spatial flight).
            stopFlight()
            pullGate.cancel()
            pendingMorphKind = .restore
            flightOrigin = .hidden
            destination = .inline
            landingPhase = .inline
            sourceRect = nil
            targetRect = nil
            landingRect = nil
            pendingPeek = 0
            pendingSpec = .programmaticRestore
            anchorDeadline = now + anchorTimeout
            phase = .awaitingAnchor(.inline)

        case (.inline, .minimize):
            guard let source = liveRect(for: .inline), let mini = liveRect(for: .mini) else { return }
            pullGate.cancel()
            startFlight(
                kind: .minimize, origin: .inline, destination: .mini, landing: .mini,
                source: source, target: mini, spec: .programmaticMinimize,
                from: 0, velocity: 0
            )

        case (.fullscreen, .minimize):
            guard let source = liveRect(for: .fullscreen), let mini = liveRect(for: .mini) else { return }
            pullGate.cancel()
            startFlight(
                kind: .minimize, origin: .fullscreen, destination: .mini, landing: .mini,
                source: source, target: mini, spec: .programmaticMinimize,
                from: 0, velocity: 0
            )

        case (.mini, .restore):
            guard let mini = liveRect(for: .mini) else { return }
            pullGate.cancel()
            beginAwaiting(
                role: .inline, kind: .restore, origin: .mini, destination: .inline,
                source: mini, peek: 0, spec: .programmaticRestore, velocity: 0, now: now
            )

        case (.mini, .close):
            guard let mini = liveRect(for: .mini) else { return }
            pullGate.cancel()
            let target = PlayerStageGeometry.closeRect(from: mini, progress: 1)
            stopFlight()
            anchorDeadline = nil
            pendingMorphKind = .close
            flightOrigin = .mini
            destination = .hidden
            landingPhase = .hidden
            sourceRect = mini
            targetRect = target
            landingRect = nil
            pendingPeek = 0
            pendingSpec = .close
            transitionProgress = 0
            if reduceMotion {
                finishFlight()
                return
            }
            phase = .closing
            spring = PlayerSpringSolver(position: 0, velocity: 0, target: 1, spec: .close)

        case (.inline, .fullscreen):
            guard let source = liveRect(for: .inline), let target = liveRect(for: .fullscreen) else { return }
            pullGate.cancel()
            startFlight(
                kind: .fullscreen, origin: .inline, destination: .fullscreen, landing: .fullscreen,
                source: source, target: target, spec: .fullscreen,
                from: 0, velocity: 0
            )

        case (.fullscreen, .fullscreen):
            exitFullscreen(now: now)

        default:
            // Illegal transition: leave the model untouched.
            return
        }
    }

    private mutating func exitFullscreen(now: TimeInterval) {
        guard phase == .fullscreen,
              let source = liveRect(for: .fullscreen) else { return }
        pullGate.cancel()
        // Returns to inline by waiting for the measured destination anchor.
        beginAwaiting(
            role: .inline, kind: .fullscreen, origin: .fullscreen, destination: .inline,
            source: source, peek: 0, spec: .programmaticRestore, velocity: 0, now: now
        )
    }

    private mutating func beginAwaiting(role: AnchorRole, kind: MorphKind,
                                        origin: PlayerPresentationPhase,
                                        destination dest: PlayerPresentationPhase,
                                        source: PlayerSurfaceRect, peek: Double,
                                        spec: PlayerSpringSpec, velocity: Double,
                                        now: TimeInterval) {
        stopFlight()
        pendingMorphKind = kind
        flightOrigin = origin
        destination = dest
        landingPhase = dest
        sourceRect = source
        targetRect = nil
        landingRect = nil
        transitionProgress = 0
        pendingPeek = peek
        pendingSpec = spec
        pendingInitialVelocity = velocity
        anchorDeadline = now + anchorTimeout
        phase = .awaitingAnchor(role)
    }

    private mutating func startFlight(kind: MorphKind,
                                      origin: PlayerPresentationPhase,
                                      destination dest: PlayerPresentationPhase,
                                      landing: PlayerPresentationPhase,
                                      source: PlayerSurfaceRect,
                                      target: PlayerSurfaceRect,
                                      spec: PlayerSpringSpec,
                                      from progress: Double,
                                      velocity: Double) {
        stopFlight()
        anchorDeadline = nil
        pendingMorphKind = kind
        flightOrigin = origin
        destination = dest
        landingPhase = landing
        sourceRect = source
        targetRect = target
        landingRect = target
        pendingSpec = spec
        pendingPeek = 0
        pendingInitialVelocity = velocity

        if reduceMotion {
            transitionProgress = 1
            finishFlight()
            return
        }
        let start = min(max(progress, 0), 1)
        transitionProgress = start
        phase = .settling(kind, committed: true)
        spring = PlayerSpringSolver(position: start, velocity: velocity, target: 1, spec: spec)
    }

    private mutating func stopFlight() {
        spring = nil
        tracker = nil
        anchorDeadline = nil
        landingRect = nil
        pendingInitialVelocity = 0
    }

    /// Completes the current flight at `landingPhase`.
    private mutating func finishFlight() {
        let landed = landingPhase
        spring = nil
        tracker = nil
        anchorDeadline = nil
        pendingInitialVelocity = 0
        phase = landed
        let settledRect = landingRect ?? targetRect
        landingRect = nil
        switch landed {
        case .inline:
            if let target = settledRect { inlineAnchor = target }
            transitionProgress = 1
        case .fullscreen:
            transitionProgress = 1
        case .mini:
            transitionProgress = 1
        case .hidden:
            inlineAnchor = nil
            sourceRect = nil
            targetRect = nil
            transitionProgress = 0
            pullGate.cancel()
        default:
            transitionProgress = 0
        }
    }

    // MARK: - Anchors and timeout

    private mutating func anchorMeasured(_ rect: PlayerSurfaceRect) {
        guard rect.rect.width > 1, rect.rect.height > 1 else { return }
        switch phase {
        case .awaitingAnchor:
            resolveAnchor(rect)
        case .inline:
            inlineAnchor = rect
        default:
            break
        }
    }

    private mutating func checkAnchorTimeout() -> Bool {
        guard case .awaitingAnchor = phase,
              let deadline = anchorDeadline,
              now >= deadline else { return false }
        anchorTimedOut()
        return true
    }

    private mutating func anchorTimedOut() {
        guard case .awaitingAnchor(let role) = phase else { return }
        let fallback: PlayerSurfaceRect
        switch role {
        case .inline:
            fallback = PlayerStageGeometry.fallbackInlineRect(in: stage)
        case .fullscreen:
            fallback = PlayerStageGeometry.fullscreenRect(in: stage)
        }
        resolveAnchor(fallback)
    }

    private mutating func resolveAnchor(_ rect: PlayerSurfaceRect) {
        guard case .awaitingAnchor(let role) = phase else { return }
        guard rect.rect.width > 1, rect.rect.height > 1 else {
            // Nothing measurable (e.g. a zero stage): hand back to the origin.
            anchorDeadline = nil
            targetRect = nil
            landingRect = nil
            landingPhase = flightOrigin == .hidden ? .hidden : flightOrigin
            finishFlight()
            return
        }
        anchorDeadline = nil
        switch role {
        case .inline: inlineAnchor = rect
        case .fullscreen: break
        }

        // Activation from hidden: attach directly at the measured anchor.
        if sourceRect == nil {
            targetRect = rect
            landingRect = rect
            transitionProgress = 1
            finishFlight()
            return
        }

        targetRect = rect
        landingRect = rect
        if reduceMotion {
            transitionProgress = 1
            finishFlight()
            return
        }
        transitionProgress = 0
        phase = .settling(pendingMorphKind, committed: true)
        spring = PlayerSpringSolver(
            position: 0,
            velocity: pendingInitialVelocity,
            target: 1,
            spec: pendingSpec
        )
    }

    // MARK: - Gestures

    private mutating func beginGesture(kind: MorphKind,
                                       trigger: PlayerTransitionTrigger,
                                       spec: PlayerGestureSpec,
                                       now: TimeInterval) {
        switch (phase, kind) {
        case (.inline, .minimize), (.fullscreen, .minimize):
            let origin = livePhase(phase)
            guard origin != .hidden,
                  let source = liveRect(for: origin),
                  let mini = liveRect(for: .mini) else { return }
            stopFlight()
            pendingMorphKind = .minimize
            flightOrigin = origin
            destination = .mini
            landingPhase = origin
            sourceRect = source
            targetRect = mini
            pendingPeek = 0
            pendingSpec = .minimizeRelease
            transitionProgress = 0
            var gesture = spec.makeTracker()
            gesture.begin(at: now)
            tracker = gesture
            phase = .tracking(.minimize, trigger)

        case (.mini, .restore):
            guard let mini = liveRect(for: .mini) else { return }
            stopFlight()
            pendingMorphKind = .restore
            flightOrigin = .mini
            destination = .inline
            landingPhase = .mini
            sourceRect = mini
            targetRect = nil
            pendingPeek = 0
            pendingSpec = .restoreRelease
            transitionProgress = 0
            var gesture = spec.makeTracker()
            gesture.begin(at: now)
            tracker = gesture
            phase = .tracking(.restore, trigger)

        default:
            return
        }
    }

    private func livePhase(_ phase: PlayerPresentationPhase) -> PlayerPresentationPhase {
        switch phase {
        case .inline, .fullscreen, .mini:
            return phase
        default:
            return .hidden
        }
    }

    private mutating func moveGesture(rawDistance: CGFloat, now: TimeInterval) {
        guard case .tracking = phase, var gesture = tracker else { return }
        gesture.update(rawDistance: rawDistance, at: now)
        tracker = gesture
        transitionProgress = Double(min(
            max(gesture.progress, 0),
            PlayerStageGeometry.progressLimit
        ))
    }

    /// Ends the active gesture at `time`. The release verdict comes from the
    /// model's own tracker (`PlayerGestureTracker.end(at:)`), which has been
    /// accumulating the same samples that drove the preview — there is no
    /// second, caller-supplied release value.
    private mutating func endGesture(at time: TimeInterval) {
        guard case .tracking(let kind, let trigger) = phase, var gesture = tracker else { return }
        let release = gesture.end(at: time)
        tracker = nil
        let progress = min(
            max(Double(release.progress), 0),
            Double(PlayerStageGeometry.progressLimit)
        )
        let velocity = Double(release.velocity)
        transitionProgress = progress

        switch kind {
        case .minimize:
            guard let source = sourceRect, let target = targetRect else { return }
            let origin = flightOrigin
            guard release.shouldCommit else {
                cancelMinimize(origin: origin, source: source, target: target,
                               progress: progress, velocity: velocity)
                return
            }
            if trigger == .pull {
                let requiresConfirmation = WatchPullTriggerPolicy.requiresConfirmation(
                    topEntryTime: topEntryTime, now: time
                )
                if !pullGate.shouldMinimize(at: time, requiresConfirmation: requiresConfirmation) {
                    // First deliberate pull right after reaching the top: arm
                    // the gate and bounce back; a second pull confirms.
                    cancelMinimize(origin: origin, source: source, target: target,
                                   progress: progress, velocity: velocity)
                    return
                }
            }
            pendingMorphKind = .minimize
            destination = .mini
            landingPhase = .mini
            stopFlight()
            if reduceMotion {
                transitionProgress = 1
                finishFlight()
                return
            }
            phase = .settling(.minimize, committed: true)
            transitionProgress = progress
            spring = PlayerSpringSolver(position: progress, velocity: velocity, target: 1, spec: .minimizeRelease)

        case .restore:
            guard let mini = sourceRect else { return }
            guard release.shouldCommit else {
                cancelRestore(progress: progress, velocity: velocity)
                return
            }
            let peekAmount = min(progress, 1)
            let peek = PlayerStageGeometry.peekRect(from: mini, amount: peekAmount)
            stopFlight()
            pendingMorphKind = .restore
            flightOrigin = .mini
            destination = .inline
            landingPhase = .inline
            sourceRect = peek
            targetRect = nil
            pendingPeek = peekAmount
            pendingSpec = .restoreRelease
            pendingInitialVelocity = velocity
            anchorDeadline = time + anchorTimeout
            phase = .awaitingAnchor(.inline)

        default:
            break
        }
    }

    private mutating func cancelMinimize(origin: PlayerPresentationPhase,
                                         source: PlayerSurfaceRect,
                                         target: PlayerSurfaceRect,
                                         progress: Double,
                                         velocity: Double) {
        stopFlight()
        pendingMorphKind = .minimize
        flightOrigin = origin
        destination = .mini
        landingPhase = origin
        sourceRect = source
        targetRect = target
        landingRect = source
        pendingPeek = 0
        if reduceMotion || progress <= 0.0005 {
            transitionProgress = 0
            finishFlight()
            return
        }
        let start = min(progress, 1)
        phase = .settling(.minimize, committed: false)
        transitionProgress = start
        spring = PlayerSpringSolver(position: start, velocity: velocity, target: 0, spec: .cancel)
    }

    private mutating func cancelRestore(progress: Double, velocity: Double) {
        stopFlight()
        pendingMorphKind = .restore
        flightOrigin = .mini
        destination = .inline
        landingPhase = .mini
        targetRect = nil
        landingRect = nil
        pendingPeek = 0
        if reduceMotion || progress <= 0.0005 {
            transitionProgress = 0
            finishFlight()
            return
        }
        let start = min(progress, 1)
        phase = .settling(.restore, committed: false)
        transitionProgress = start
        spring = PlayerSpringSolver(position: start, velocity: velocity, target: 0, spec: .cancel)
    }

    // MARK: - Reduce Motion

    private mutating func setReduceMotion(_ enabled: Bool) {
        reduceMotion = enabled
        guard enabled else { return }
        switch phase {
        case .settling:
            transitionProgress = landingPhase == .hidden ? 0 : 1
            finishFlight()
        case .closing:
            finishFlight()
        case .tracking, .awaitingAnchor:
            // Tracking stays 1:1; awaiting anchors resolve instantly when the
            // measurement (or timeout) arrives.
            break
        default:
            break
        }
    }

    // MARK: - Output derivation

    private static func smoothstep(_ value: Double) -> Double {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func smoothstep(_ value: Double) -> Double {
        Self.smoothstep(value)
    }

    /// Hit-testing follows the same opacity curves as rendering: a control is
    /// hittable only while its chrome (or the fullscreen backdrop) is
    /// actually visible, so faded-out chrome never swallows pointer events.
    private func hitTesting(chrome: PlayerChromeOpacities, backdrop: Double) -> PlayerHitTesting {
        let threshold = 0.01
        return PlayerHitTesting(
            isInlineChromeHittable: chrome.inline > threshold,
            isMiniHittable: chrome.mini > threshold,
            isFullscreenBackdropHittable: backdrop > threshold,
            isFullscreenChromeHittable: chrome.fullscreen > threshold
        )
    }

    private func flightOutput(progress: Double) -> PlayerPresentationOutput {
        guard let source = sourceRect, let target = targetRect else {
            return PlayerPresentationOutput(phase: phase)
        }
        let p = min(max(progress, 0), Double(PlayerStageGeometry.progressLimit))
        let rect = PlayerStageGeometry.interpolate(source, target, progress: p)
        let clamped = min(max(p, 0), 1)
        let chrome = derivedChrome(origin: flightOrigin, destination: destination, p: clamped)
        let shadow = derivedShadow(origin: flightOrigin, destination: destination, p: clamped)
        let backdrop = derivedBackdrop(origin: flightOrigin, destination: destination, p: clamped)
        return PlayerPresentationOutput(
            phase: phase,
            transitionProgress: p,
            surfaceRect: rect,
            surfaceOpacity: 1,
            chromeOpacities: chrome,
            backdropOpacity: backdrop,
            shadowWeight: shadow,
            hitTesting: hitTesting(chrome: chrome, backdrop: backdrop),
            needsAnchor: nil
        )
    }

    private func peekOutput(progress: Double,
                            needsAnchor: AnchorRole?,
                            reportedProgress: Double? = nil) -> PlayerPresentationOutput {
        guard let mini = liveRect(for: .mini) else {
            return PlayerPresentationOutput(phase: phase, needsAnchor: needsAnchor)
        }
        let boundedProgress = min(max(progress, 0), Double(PlayerStageGeometry.progressLimit))
        let amount = min(max(boundedProgress, 0), 1)
        let rect = PlayerStageGeometry.peekRect(from: mini, amount: amount)
        let chrome = PlayerChromeOpacities(mini: 1)
        return PlayerPresentationOutput(
            phase: phase,
            transitionProgress: reportedProgress ?? boundedProgress,
            surfaceRect: rect,
            surfaceOpacity: 1,
            chromeOpacities: chrome,
            backdropOpacity: 0,
            shadowWeight: 1,
            hitTesting: hitTesting(chrome: chrome, backdrop: 0),
            needsAnchor: needsAnchor
        )
    }

    private func closeOutput() -> PlayerPresentationOutput {
        let p = min(max(transitionProgress, 0), 1)
        let fallbackMini = liveRect(for: .mini)
        let source = sourceRect ?? fallbackMini
        let target = targetRect ?? source.map { PlayerStageGeometry.closeRect(from: $0, progress: 1) }
        guard let source, let target else {
            return PlayerPresentationOutput(phase: .closing)
        }
        let rect = PlayerStageGeometry.interpolate(source, target, progress: p)
        return PlayerPresentationOutput(
            phase: .closing,
            transitionProgress: p,
            surfaceRect: rect,
            surfaceOpacity: max(0, 1 - p),
            chromeOpacities: PlayerChromeOpacities(mini: min(max(1 - p * 1.4, 0), 1)),
            backdropOpacity: 0,
            shadowWeight: max(0, 1 - p),
            hitTesting: .none,
            needsAnchor: nil
        )
    }

    private func derivedChrome(origin: PlayerPresentationPhase,
                               destination: PlayerPresentationPhase,
                               p: Double) -> PlayerChromeOpacities {
        var chrome = PlayerChromeOpacities.zero
        switch (origin, destination) {
        case (.mini, .hidden):
            chrome.mini = min(max(1 - p * 1.4, 0), 1)

        case (_, .mini):
            let early = 1 - smoothstep(p / 0.20)
            let late = smoothstep((p - 0.78) / 0.22)
            switch origin {
            case .inline: chrome.inline = early
            case .fullscreen: chrome.fullscreen = early
            default: break
            }
            chrome.mini = late

        case (.mini, _):
            chrome.mini = 1 - smoothstep(p / 0.22)
            let late = smoothstep((p - 0.78) / 0.22)
            switch destination {
            case .inline: chrome.inline = late
            case .fullscreen: chrome.fullscreen = late
            default: break
            }

        case (.fullscreen, _):
            let early = 1 - smoothstep(p / 0.30)
            let late = smoothstep((p - 0.70) / 0.30)
            chrome.fullscreen = early
            switch destination {
            case .inline: chrome.inline = late
            default: break
            }

        case (_, .fullscreen):
            let early = 1 - smoothstep(p / 0.30)
            switch origin {
            case .inline: chrome.inline = early
            default: break
            }
            chrome.fullscreen = smoothstep((p - 0.55) / 0.45)

        default:
            break
        }
        return chrome
    }

    private func derivedBackdrop(origin: PlayerPresentationPhase,
                                 destination: PlayerPresentationPhase,
                                 p: Double) -> Double {
        switch (origin, destination) {
        case (.fullscreen, .mini):
            return 1 - smoothstep(p / 0.20)
        case (.fullscreen, _):
            return 1 - smoothstep(p / 0.30)
        case (_, .fullscreen):
            return smoothstep(p / 0.6)
        default:
            return 0
        }
    }

    private func derivedShadow(origin: PlayerPresentationPhase,
                               destination: PlayerPresentationPhase,
                               p: Double) -> Double {
        switch (origin, destination) {
        case (_, .mini):
            return smoothstep((p - 0.55) / 0.45)
        case (.mini, .inline):
            return 1 - smoothstep(p / 0.45)
        case (.mini, .hidden):
            return max(0, 1 - p)
        case (.fullscreen, .inline):
            return sin(Double.pi * min(max(p, 0), 1)) * 0.55
        default:
            return 0
        }
    }
}
