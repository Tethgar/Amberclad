import AppKit
import Foundation
import Observation
import PlaybackKit

/// Owns the presentation phase machine for the single persistent player
/// surface (Phase 5, Option B: one engine view lives in a window-level stage;
/// only frame, corner radii, shadow and chrome opacities morph). Drives the
/// pure `PlayerPresentationModel` on the main actor, feeds it measured anchors
/// and stage bounds, and publishes the derived `PlayerPresentationOutput` for
/// the stage container and SwiftUI overlays.
///
/// Race-path sequencing (route intents arriving mid-morph, late anchor
/// measurements) is delegated to the pure `PresentationRouteQueue` and
/// `PlayerAnchorStorePolicy` values from PlaybackKit so it is unit-tested.
///
/// Side-effect boundary: this controller never touches the engine session,
/// the sync chain, the heartbeat, or `PlaybackCoordinator` session state. It
/// only reports presentation transitions/geometry to the coordinator for
/// logging and diagnostics.
@MainActor
@Observable
final class PlayerPresentationController {
    /// Latest derived output. The stage container applies geometry/shadow
    /// synchronously from `publish(_:)`; SwiftUI overlays observe this value.
    private(set) var output: PlayerPresentationOutput = PlayerPresentationOutput(phase: .hidden)

    /// Stage bounds size in top-left stage coordinates (the window-level stage
    /// container's bounds).
    private(set) var stageSize: CGSize = .zero

    // MARK: - Private state

    @ObservationIgnored private let playback: PlaybackCoordinator
    @ObservationIgnored private var model: PlayerPresentationModel
    /// The stage's AppKit container; weak because SwiftUI owns its lifetime.
    @ObservationIgnored private(set) weak var stageContainer: PlayerStageContainerView?
    /// The current inline placeholder view (player route), weak; used to
    /// re-measure synchronously when a restore/queued activation needs a fresh
    /// anchor while the page is already laid out.
    @ObservationIgnored private weak var inlineAnchorView: PlayerAnchorNSView?
    /// Latest measured inline anchor rect (stage top-left coordinates).
    @ObservationIgnored private var inlineAnchor: PlayerSurfaceRect?
    @ObservationIgnored private var ticker: Timer?
    /// Route intents that arrived while the model was mid-flight (newest wins).
    @ObservationIgnored private var routeQueue = PresentationRouteQueue()
    /// Model clock: always equal to `model.now`; kept on the same monotonic
    /// clock (`systemUptime`) passed to `handle(_:now:)` and `.gestureEnded`.
    @ObservationIgnored private var lastClock: TimeInterval = 0
    @ObservationIgnored private var lastReportedPhase: PlayerPresentationPhase?
    @ObservationIgnored private var reduceMotionObserver: NSObjectProtocol?
    @ObservationIgnored private var reduceMotionEnabled: Bool
    /// Spec of the gesture currently driving the model (for abort rewinds).
    @ObservationIgnored private var activeGestureSpec: PlayerGestureSpec?
    /// True when the page was scrolled away from the top and has not returned
    /// yet: the next arrival at the top records `model.topEntryTime` (sitting
    /// idle at the top keeps the previous entry time, so a deliberate pull
    /// from an idle top minimizes on the first try).
    @ObservationIgnored private var hasScrolledBelowTop = false
    /// Called when a scroll-down restore gesture commits and the model is
    /// awaiting the inline anchor: the app brings the player route back
    /// (`AppState.restorePlayer()`), which pushes the route if needed so the
    /// page's placeholder can be measured.
    @ObservationIgnored var onRestoreCommitted: (() -> Void)?
    /// Called when a pull-to-minimize gesture COMMITs (committed settling or
    /// the reduce-motion instant endpoint): the app pops the player route so
    /// the previous route shows beneath the docked mini (Q16, Back's rule).
    @ObservationIgnored var onMinimizeCommitted: (() -> Void)?
    /// Called at the top of every intent that can leave the steady inline
    /// phase (`beginMinimize`, `toggleFullscreenStage` from inline,
    /// `hideImmediately`, and a minimize `gestureBegan` from inline), BEFORE
    /// the model handles the event. Step 16 wires this to
    /// `DynamicTheaterWindowController.prepareForLeavingInline()` so a
    /// collapsed window is restored and the stage bounds re-synced before the
    /// morph captures its mini/fullscreen target rect. Nil by default and a
    /// no-op for every non-Step-16 flow.
    @ObservationIgnored var onWillLeaveInline: (() -> Void)?

    init(playback: PlaybackCoordinator) {
        self.playback = playback
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        self.reduceMotionEnabled = reduceMotion
        self.model = PlayerPresentationModel(stage: .zero, reduceMotion: reduceMotion)
        observeReduceMotion()
    }

    // MARK: - Stage registration

    func registerStage(_ container: PlayerStageContainerView) {
        stageContainer = container
        stageBoundsChanged(container.bounds)
    }

    func unregisterStage(_ container: PlayerStageContainerView) {
        if stageContainer === container {
            stageContainer = nil
        }
    }

    /// Click anywhere on the video surface (full-screen stage / fallback mini)
    /// toggles play/pause like a standard player. Inline clicks are handled by
    /// `PlayerPage`'s fitted video click surface above the hit-test-transparent
    /// stage container.
    func togglePlaybackFromSurfaceClick() {
        guard playback.active, playback.failure == nil, !playback.ended else { return }
        playback.togglePlayPause()
    }

    /// Re-syncs the model's stage bounds to the hosting window's current
    /// content size. Called after Dynamic Theater restores the window frame
    /// (non-animated, before `onWillLeaveInline` returns) so the morph that
    /// follows captures its target rect from the restored window content
    /// rather than the collapsed one. A no-op when the window is unavailable
    /// or the bounds already match.
    func syncStageBoundsToWindowContent() {
        guard let content = stageContainer?.window?.contentView else { return }
        stageBoundsChanged(CGRect(origin: .zero, size: content.bounds.size))
    }

    /// Called from the stage container's `layout()` / `viewDidMoveToWindow()`.
    func stageBoundsChanged(_ bounds: CGRect) {
        guard bounds.width > 1, bounds.height > 1, bounds.size != stageSize else { return }
        stageSize = bounds.size
        model.stage = CGRect(origin: .zero, size: bounds.size)
        switch model.phase {
        case .mini, .fullscreen:
            // Stage-derived rects (mini/fullscreen) follow the new bounds.
            publish(model.output())
        case .awaitingAnchor(.inline):
            // An anchor measured before the stage bounds were known can now
            // be resolved against real stage geometry.
            resolveInlineAnchorIfWaiting()
        case .awaitingAnchor(.fullscreen):
            resolveFullscreenAnchorIfWaiting()
        default:
            // Inline rects come from measured anchors (the anchor view
            // re-measures on the same layout pass); transient flights keep
            // their captured source/target rects.
            break
        }
    }

    // MARK: - Measured anchors

    /// Registers the current inline placeholder view (called from the anchor
    /// view's `viewDidMoveToWindow()`). Weak; the page owns its lifetime.
    func registerInlineAnchor(_ view: PlayerAnchorNSView) {
        inlineAnchorView = view
    }

    func unregisterInlineAnchor(_ view: PlayerAnchorNSView) {
        if inlineAnchorView === view {
            inlineAnchorView = nil
        }
    }

    /// Reports a measured anchor rect in stage top-left coordinates. Called
    /// synchronously from the anchor view's `layout()` and scroll notifications.
    func anchorMeasured(_ rectInStage: CGRect, role: AnchorRole = .inline) {
        guard rectInStage.width > 1, rectInStage.height > 1 else { return }
        let visible: CGRect
        if stageSize.width > 1, stageSize.height > 1 {
            let stage = CGRect(origin: .zero, size: stageSize)
            visible = PlayerStageGeometry.visibleAnchorRect(rectInStage, in: stage)
        } else {
            // Stage not laid out yet: keep the raw measurement; it is resolved
            // when the stage reports its bounds or used for the next activation.
            visible = rectInStage
        }
        guard visible.width > 1, visible.height > 1 else { return }
        let surface: PlayerSurfaceRect
        switch role {
        case .inline:
            surface = PlayerSurfaceRect(rect: visible,
                                        corners: .uniform(PlayerStageGeometry.inlineCornerRadius))
        case .fullscreen:
            surface = PlayerSurfaceRect(rect: visible, corners: .zero)
        }

        // M2: gate BOTH the stored anchor and the model feed with the same
        // phase predicate. A late measurement from a departing page (e.g. one
        // arriving during the minimize flight, or any measure while docked in
        // mini) must never repopulate anchors that `minimize()` cleared, or
        // the next restore would settle at a stale geometry. A measurement
        // while `.hidden` is remembered for the imminent activation only.
        switch PlayerAnchorStorePolicy.disposition(phase: model.phase, role: role) {
        case .ignore:
            return
        case .storeOnly:
            storeAnchor(surface, role: role)
        case .storeAndFeed:
            storeAnchor(surface, role: role)
            let t = syncClock()
            publish(model.handle(.anchorMeasured(surface), now: t))
        }
    }

    private func storeAnchor(_ surface: PlayerSurfaceRect, role: AnchorRole) {
        switch role {
        case .inline: inlineAnchor = surface
        case .fullscreen: break
        }
    }

    private func resolveFullscreenAnchorIfWaiting() {
        guard case .awaitingAnchor(.fullscreen) = model.phase,
              stageSize.width > 1, stageSize.height > 1 else { return }
        let t = syncClock()
        let surface = PlayerStageGeometry.fullscreenRect(
            in: CGRect(origin: .zero, size: stageSize)
        )
        publish(model.handle(.anchorMeasured(surface), now: t))
    }

    // MARK: - Intent methods

    /// The player route is showing (or about to show). Hidden → attach at the
    /// measured inline anchor; mini → measured restore flight. Idempotent. If
    /// a minimize flight is still running (route returned within the morph)
    /// the restore is queued and runs once the surface docks at mini.
    func activate() {
        switch routeQueue.record(.activate, in: model.phase) {
        case .perform:
            beginRestore()
        case .cancelCloseThenPerform:
            // A new activation arrived before a docked mini finished closing:
            // cancel the fade and attach at the fresh inline anchor.
            hideImmediately()
            beginRestore()
        case .deferIntent, .attachFallbackThenMinimize, .ignore:
            // A committed restore gesture leaves the model awaiting the inline
            // anchor; an activation request (route returned / restorePlayer)
            // resolves that anchor now when the page is already laid out. The
            // same immediate resolution applies to a full-screen-stage anchor
            // wait (stage bounds already known).
            switch model.phase {
            case .awaitingAnchor(.inline):
                resolveInlineAnchorIfWaiting()
            case .awaitingAnchor(.fullscreen):
                resolveFullscreenAnchorIfWaiting()
            default:
                break
            }
        }
    }

    /// The player route is leaving while playback continues (Back/⌘[ docks
    /// the mini player). Pure presentation. If the surface is mid-restore or
    /// still waiting for an inline anchor, the minimize is queued and runs as
    /// soon as the model lands at a steady phase (anchor waits are resolved
    /// immediately so a missing anchor can never strand the surface).
    func minimize() {
        switch routeQueue.record(.minimize, in: model.phase) {
        case .perform:
            beginMinimize()
        case .attachFallbackThenMinimize:
            // Session is active but the surface was never shown for the
            // leaving route: attach at the inline fallback first, then dock.
            attachFallbackThenMinimize()
        case .deferIntent(let pending):
            // The page is leaving mid-morph. Resolve a pending anchor wait now
            // (fresh measurement if the page is still laid out, else the
            // model's fallback rect) instead of waiting for its deadline; the
            // consume in `publish` docks once the model reaches inline/hidden.
            if pending == .minimizeToMini, case .awaitingAnchor(.inline) = model.phase {
                // Fresh synchronous measurement of the still-laid-out page.
                inlineAnchorView?.measure()
            }
            if pending == .minimizeToMini, case .awaitingAnchor(.fullscreen) = model.phase {
                resolveFullscreenAnchorIfWaiting()
            }
            if pending == .minimizeToMini, case .awaitingAnchor = model.phase {
                let t = syncClock()
                publish(model.handle(.anchorTimeout, now: t))
            }
        case .cancelCloseThenPerform, .ignore:
            break
        }
    }

    /// Playback stopped (Stop & Back / ⌘., scope change, session reset, or a
    /// stop while docked): shrink/fade a docked mini out (Reduce Motion cuts),
    /// otherwise hide the surface immediately. Clears any queued route intent.
    func stopAndHide() {
        routeQueue.clear()
        let t = syncClock()
        switch model.phase {
        case .mini:
            publish(model.handle(.beginMorph(.close, .close), now: t))
        default:
            hideImmediately()
        }
    }

    /// Inline ⇄ in-window full-screen stage (⇧⌘F). The stage fills the stage
    /// bounds with zero corners and a black backdrop; exit awaits the measured
    /// inline anchor. Never touches the route stack.
    func toggleFullscreenStage() {
        if model.phase == .inline { onWillLeaveInline?() }
        let t = syncClock()
        let out = model.handle(.beginMorph(.fullscreen, .fullscreen), now: t)
        publish(out)
        switch model.phase {
        case .awaitingAnchor(.fullscreen):
            resolveFullscreenAnchorIfWaiting()
        case .awaitingAnchor(.inline):
            resolveInlineAnchorIfWaiting()
        default:
            break
        }
    }

    // MARK: - Page scroll position & gestures (Step 8)

    /// Reports the player page's top state from the pull monitor's scroll
    /// observation. Arriving at the top from below records `topEntryTime` on
    /// the shared model clock (so a pull within the policy's recent-top window
    /// requires the confirmation gesture); leaving the top clears it.
    func pageScrollDidChange(pageAtTop: Bool) {
        if pageAtTop {
            guard hasScrolledBelowTop else { return }
            hasScrolledBelowTop = false
            model.topEntryTime = syncClock()
        } else {
            hasScrolledBelowTop = true
            model.topEntryTime = nil
        }
    }

    /// Current docked-mini surface rect in window base coordinates, for the
    /// mini scroll-down monitor's pointer-inside test. Nil unless the surface
    /// is settled at `.mini` with its mini chrome gates live.
    func miniRestoreRectInWindow() -> CGRect? {
        guard model.phase == .mini, output.hitTesting.isMiniHittable,
              let stage = stageContainer, let rect = output.surfaceRect?.rect else { return nil }
        return stage.convert(rect, to: nil)
    }

    // MARK: - Gesture forwarding (Step 8 feeds these)

    /// Begins a 1:1 gesture-driven morph. Uses the same monotonic clock as
    /// every other model event.
    func gestureBegan(_ kind: MorphKind, trigger: PlayerTransitionTrigger, spec: PlayerGestureSpec) {
        if kind == .minimize, model.phase == .inline { onWillLeaveInline?() }
        let t = syncClock()
        let out = model.handle(.gestureBegan(kind, trigger, spec), now: t)
        // Only an accepted gesture can be moved/ended/cancelled; a begin that
        // the model ignored (e.g. a pull while already docked) stays inert.
        if case .tracking = model.phase {
            activeGestureSpec = spec
        } else {
            activeGestureSpec = nil
        }
        publish(out)
    }

    func gestureMoved(rawDistance: CGFloat) {
        let t = syncClock()
        publish(model.handle(.gestureMoved(rawDistance: rawDistance), now: t))
    }

    /// Ends the active gesture; the model computes the release verdict from
    /// its own tracker at the shared clock time. A committed scroll-down
    /// restore leaves the model awaiting the inline anchor: the app is asked
    /// to bring the player route back (`onRestoreCommitted`).
    func gestureEnded() {
        let wasRestoring: Bool
        if case .tracking(.restore, _) = model.phase { wasRestoring = true } else { wasRestoring = false }
        let wasMinimizing: Bool
        if case .tracking(.minimize, _) = model.phase { wasMinimizing = true } else { wasMinimizing = false }
        let t = syncClock()
        let out = model.handle(.gestureEnded(now: t), now: t)
        activeGestureSpec = nil
        publish(out)
        if wasRestoring, case .awaitingAnchor(.inline) = model.phase {
            resetPageTopState()
            onRestoreCommitted?()
        }
        if wasMinimizing {
            switch model.phase {
            case .settling(.minimize, committed: true), .mini:
                onMinimizeCommitted?()
            default:
                break
            }
        }
    }

    /// Cancels an in-flight gesture morph (eligibility invalidated mid-gesture:
    /// the page left the top, a nested scroll/horizontal gesture took over, the
    /// system cancelled, or the monitor tore down). Rewinds the model's own
    /// tracker to near-zero travel on the shared clock before ending, so the
    /// release verdict is always cancel (the model springs back to its origin)
    /// and stale progress can never commit.
    func gestureCancelled() {
        guard let spec = activeGestureSpec else { return }
        let t = syncClock()
        _ = model.handle(.gestureMoved(rawDistance: spec.fullTravel * 0.001), now: t)
        let out = model.handle(.gestureEnded(now: t), now: t)
        activeGestureSpec = nil
        publish(out)
    }

    // MARK: - Morph starters / model driving

    /// Hidden → inline (attach at the measured anchor) or mini → inline
    /// (measured restore flight). The model accepts `.restore` from both.
    private func beginRestore() {
        resetPageTopState()
        let t = syncClock()
        switch model.phase {
        case .hidden, .mini:
            publish(model.handle(.beginMorph(.restore, .navigation), now: t))
            resolveInlineAnchorIfWaiting()
        default:
            break
        }
    }

    /// Steady in-player phase → mini morph. Clears the stored anchors (the
    /// page and its anchor are going away; a later restore waits for a fresh
    /// inline measurement).
    private func beginMinimize() {
        onWillLeaveInline?()
        resetPageTopState()
        let t = syncClock()
        switch model.phase {
        case .inline, .fullscreen:
            let out = model.handle(.beginMorph(.minimize, .navigation), now: t)
            inlineAnchor = nil
            publish(out)
        default:
            break
        }
    }

    /// Clears the page-scroll top-entry state (page entered/left, teardown).
    private func resetPageTopState() {
        hasScrolledBelowTop = false
        model.topEntryTime = nil
    }

    /// Live session whose surface was never shown (hidden): attach at the
    /// measured or fallback inline rect, then dock so the mini stays reachable.
    private func attachFallbackThenMinimize() {
        let t = syncClock()
        _ = model.handle(.beginMorph(.restore, .navigation), now: t)
        if case .awaitingAnchor(.inline) = model.phase {
            if let anchor = inlineAnchor {
                _ = model.handle(.anchorMeasured(anchor), now: t)
            } else {
                _ = model.handle(.anchorTimeout, now: t)
            }
        }
        if case .inline = model.phase {
            beginMinimize()
        } else {
            publish(model.output())
        }
    }

    /// Resolves `.awaitingAnchor(.inline)` from the stored anchor, or asks the
    /// registered placeholder view for a fresh synchronous measurement first.
    /// If neither yields a rect, the stage ticker enforces the model's anchor
    /// deadline (fallback rect).
    private func resolveInlineAnchorIfWaiting() {
        guard case .awaitingAnchor(.inline) = model.phase else { return }
        // A page still laid out (the full-screen stage keeps the page mounted
        // behind the stage) can report its anchor synchronously; this also
        // refreshes a stale stored anchor if the page scrolled meanwhile.
        if let inlineAnchorView {
            inlineAnchorView.measure()
        }
        guard case .awaitingAnchor(.inline) = model.phase, let anchor = inlineAnchor else { return }
        let t = syncClock()
        publish(model.handle(.anchorMeasured(anchor), now: t))
    }

    /// Resets the model to `.hidden` (no animation) and drops queued intents
    /// and stored anchors. Only for stops/closes while not docked.
    private func hideImmediately() {
        onWillLeaveInline?()
        ticker?.invalidate()
        ticker = nil
        routeQueue.clear()
        activeGestureSpec = nil
        resetPageTopState()
        inlineAnchor = nil
        lastClock = 0
        model = PlayerPresentationModel(stage: CGRect(origin: .zero, size: stageSize),
                                        reduceMotion: reduceMotionEnabled)
        publish(model.output())
    }

    /// Single monotonic clock source. Every `handle(_:now:)` call passes the
    /// same value the model's `advance(by:)` accumulation tracks, so anchors
    /// never time out from clock divergence.
    private func syncClock() -> TimeInterval {
        let t = ProcessInfo.processInfo.systemUptime
        lastClock = t
        return t
    }

    private func publish(_ next: PlayerPresentationOutput) {
        output = next
        stageContainer?.apply(next)
        if next.phase != lastReportedPhase {
            lastReportedPhase = next.phase
            playback.presentationDidChange(next)
        } else {
            // m1: geometry reported as current by diagnostics follows every
            // published frame (morphs, resizes), without logging or ring spam.
            playback.presentationGeometryDidChange(next)
        }
        switch routeQueue.consume(in: model.phase) {
        case .beginRestore:
            beginRestore()
            return
        case .beginMinimize:
            beginMinimize()
            return
        case .attachFallbackThenMinimize:
            attachFallbackThenMinimize()
            return
        case .none, .wait, .clear:
            break
        }
        syncTicker()
    }

    /// True while the model needs time to advance (spring flight, gesture,
    /// anchor deadline, close). Steady phases and `.hidden` keep no timer.
    private var needsTicker: Bool {
        switch model.phase {
        case .tracking, .settling, .awaitingAnchor, .closing: return true
        default: return false
        }
    }

    private func syncTicker() {
        if needsTicker {
            guard ticker == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else if let ticker {
            ticker.invalidate()
            self.ticker = nil
        }
    }

    private func tick() {
        guard needsTicker else {
            syncTicker()
            return
        }
        let t = ProcessInfo.processInfo.systemUptime
        let dt = t - lastClock
        guard dt > 0 else { return }
        // `advance(by:)` adds `dt` to the model clock; advancing by the real
        // elapsed time keeps `model.now == lastClock` (spring solver clamps
        // its own step internally).
        lastClock = t
        publish(model.advance(by: dt))
    }

    // MARK: - Reduce Motion

    private func observeReduceMotion() {
        reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshReduceMotion() }
        }
    }

    private func refreshReduceMotion() {
        let enabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard enabled != reduceMotionEnabled else { return }
        reduceMotionEnabled = enabled
        let t = syncClock()
        publish(model.handle(.reduceMotionChanged(enabled), now: t))
    }
}
