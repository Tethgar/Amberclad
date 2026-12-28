import CoreGraphics
import XCTest
@testable import PlaybackKit

/// Pure sequencing tests for the Phase 5 Wave B presentation controller:
/// route intents arriving mid-morph (M1), stale anchor measurements (M2), and
/// stage pointer hit gating (m3). Uses the real `PlayerPresentationModel` to
/// produce outputs so the hit-gating assertions track Wave A's actual
/// opacity-derived `hitTesting` values.
final class PresentationRoutingTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // MARK: - Helpers

    private func inlineSurface(offset: CGFloat = 0) -> PlayerSurfaceRect {
        let bounds = CGRect(x: 220, y: 120 + offset, width: 1000, height: 600)
        return PlayerStageGeometry.inlineRect(fitting: bounds, in: stage)
    }

    private func isSettling(_ phase: PlayerPresentationPhase) -> Bool {
        if case .settling = phase { return true }
        return false
    }

    @discardableResult
    private func settle(_ model: inout PlayerPresentationModel,
                        maxFrames: Int = 600) -> PlayerPresentationOutput {
        var output = model.output()
        var frames = 0
        while frames < maxFrames {
            guard isSettling(output.phase) || output.phase == .closing else { break }
            output = model.advance(by: 1.0 / 60)
            frames += 1
        }
        return output
    }

    private func model(in phase: PlayerPresentationPhase) -> PlayerPresentationModel {
        var model = PlayerPresentationModel(stage: stage)
        model.handle(.beginMorph(.restore, .navigation), now: 0)
        model.handle(.anchorMeasured(inlineSurface()), now: 0.01)
        switch phase {
        case .inline:
            break
        case .mini:
            model.handle(.beginMorph(.minimize, .navigation), now: 0.02)
            settle(&model)
        case .fullscreen:
            model.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.02)
            settle(&model)
        default:
            XCTFail("unsupported helper phase: \(phase)")
        }
        return model
    }

    // MARK: - Route intent decisions

    func testActivateDecisionsByPhase() {
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .hidden), .perform)
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .mini), .perform)
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .closing), .cancelCloseThenPerform)
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .settling(.minimize, committed: true)),
                       .deferIntent(.restoreInline))
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .settling(.minimize, committed: false)),
                       .deferIntent(.restoreInline))
        XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: .tracking(.minimize, .navigation)),
                       .deferIntent(.restoreInline))

        let alreadyShowing: [PlayerPresentationPhase] = [
            .inline, .fullscreen,
            .awaitingAnchor(.inline), .awaitingAnchor(.fullscreen),
            .tracking(.restore, .miniScroll), .settling(.restore, committed: true),
            .settling(.restore, committed: false),
            .tracking(.fullscreen, .fullscreen), .settling(.fullscreen, committed: true),
        ]
        for phase in alreadyShowing {
            XCTAssertEqual(PresentationRouteQueue.action(for: .activate, in: phase), .ignore, "\(phase)")
        }
    }

    func testMinimizeDecisionsByPhase() {
        for phase in [PlayerPresentationPhase.inline, .fullscreen] {
            XCTAssertEqual(PresentationRouteQueue.action(for: .minimize, in: phase), .perform, "\(phase)")
        }
        XCTAssertEqual(PresentationRouteQueue.action(for: .minimize, in: .hidden), .attachFallbackThenMinimize)

        // Already docked / docking / closing: nothing to do.
        let inert: [PlayerPresentationPhase] = [
            .mini, .closing, .settling(.minimize, committed: true),
        ]
        for phase in inert {
            XCTAssertEqual(PresentationRouteQueue.action(for: .minimize, in: phase), .ignore, "\(phase)")
        }

        // Mid-morph: dock as soon as the model lands at a steady phase.
        let deferred: [PlayerPresentationPhase] = [
            .awaitingAnchor(.inline), .awaitingAnchor(.fullscreen),
            .tracking(.restore, .miniScroll), .settling(.restore, committed: true),
            .settling(.restore, committed: false),
            .tracking(.minimize, .pull), .settling(.minimize, committed: false),
            .tracking(.fullscreen, .fullscreen), .settling(.fullscreen, committed: true),
        ]
        for phase in deferred {
            XCTAssertEqual(PresentationRouteQueue.action(for: .minimize, in: phase),
                           .deferIntent(.minimizeToMini), "\(phase)")
        }
    }

    // MARK: - M1: queued intents across mid-morph phases

    func testMinimizeDuringRestoreAwaitOrFlightDocksAfterInline() {
        for landed in [PlayerPresentationPhase.awaitingAnchor(.inline),
                       .settling(.restore, committed: true)] {
            var queue = PresentationRouteQueue()
            XCTAssertEqual(queue.record(.minimize, in: landed), .deferIntent(.minimizeToMini))
            XCTAssertEqual(queue.pending, .minimizeToMini)
            // Still transient: keep waiting.
            XCTAssertEqual(queue.consume(in: landed), .wait)
            XCTAssertEqual(queue.pending, .minimizeToMini)
            // Model lands inline (measured anchor or timeout fallback): dock.
            XCTAssertEqual(queue.consume(in: .inline), .beginMinimize)
            XCTAssertNil(queue.pending)
            XCTAssertEqual(queue.consume(in: .inline), .none)
        }
    }

    func testMinimizeDuringRestoreLandsMiniOrHidden() {
        // A cancelled restore lands mini: pending minimize is simply satisfied.
        var queue = PresentationRouteQueue()
        queue.record(.minimize, in: .settling(.restore, committed: false))
        XCTAssertEqual(queue.consume(in: .mini), .clear)
        XCTAssertNil(queue.pending)

        // Hidden landing (no measurable anchor/stage): attach fallback, then dock.
        queue = PresentationRouteQueue()
        queue.record(.minimize, in: .awaitingAnchor(.inline))
        XCTAssertEqual(queue.consume(in: .hidden), .attachFallbackThenMinimize)
        XCTAssertNil(queue.pending, "must not loop back into the hidden fallback")
    }

    func testMinimizeDuringFullscreenMorphDocksAtSteadyEndpoint() {
        var queue = PresentationRouteQueue()
        queue.record(.minimize, in: .settling(.fullscreen, committed: true))
        XCTAssertEqual(queue.consume(in: .fullscreen), .beginMinimize)
    }

    func testActivateDuringMinimizeFlightRestoresAfterDock() {
        for flying in [PlayerPresentationPhase.settling(.minimize, committed: true),
                       .tracking(.minimize, .navigation)] {
            var queue = PresentationRouteQueue()
            XCTAssertEqual(queue.record(.activate, in: flying), .deferIntent(.restoreInline))
            XCTAssertEqual(queue.consume(in: flying), .wait)
            XCTAssertEqual(queue.consume(in: .mini), .beginRestore)
            XCTAssertNil(queue.pending)
        }
        // A cancelled minimize lands inline (or the origin): already restored.
        for landed in [PlayerPresentationPhase.inline, .fullscreen, .hidden] {
            var queue = PresentationRouteQueue()
            queue.record(.activate, in: .settling(.minimize, committed: false))
            XCTAssertEqual(queue.consume(in: landed), .clear, "\(landed)")
            XCTAssertNil(queue.pending)
        }
    }

    func testNewestIntentWinsAndNonDeferredDecisionsClearPending() {
        // Restore queued during a minimize flight; Back again keeps it docked.
        var queue = PresentationRouteQueue()
        XCTAssertEqual(queue.record(.activate, in: .settling(.minimize, committed: true)),
                       .deferIntent(.restoreInline))
        XCTAssertEqual(queue.record(.minimize, in: .settling(.minimize, committed: true)), .ignore)
        XCTAssertNil(queue.pending)

        // Minimize queued during a restore flight; the route returning keeps inline.
        XCTAssertEqual(queue.record(.minimize, in: .settling(.restore, committed: true)),
                       .deferIntent(.minimizeToMini))
        XCTAssertEqual(queue.record(.activate, in: .settling(.restore, committed: true)), .ignore)
        XCTAssertNil(queue.pending)

        // Direct perform / ignore decisions also clear stale pending intents.
        queue = PresentationRouteQueue(pending: .minimizeToMini)
        XCTAssertEqual(queue.record(.activate, in: .mini), .perform)
        XCTAssertNil(queue.pending)
        queue = PresentationRouteQueue(pending: .restoreInline)
        XCTAssertEqual(queue.record(.activate, in: .inline), .ignore)
        XCTAssertNil(queue.pending)

        // clear() drops pending (stop / hide / close paths); consume then no-ops.
        queue = PresentationRouteQueue(pending: .restoreInline)
        queue.clear()
        XCTAssertNil(queue.pending)
        XCTAssertEqual(queue.consume(in: .mini), .none)
    }

    func testCancelCloseThenPerformOnActivate() {
        // Activate while a mini close animation is running cancels it.
        var queue = PresentationRouteQueue()
        XCTAssertEqual(queue.record(.activate, in: .closing), .cancelCloseThenPerform)
        XCTAssertNil(queue.pending)
    }

    // MARK: - M2: anchor store policy

    func testAnchorStorePolicyGatesStaleMeasurements() {
        // Matching phase/role: store and feed the model.
        XCTAssertEqual(PlayerAnchorStorePolicy.disposition(phase: .inline, role: .inline), .storeAndFeed)
        XCTAssertEqual(PlayerAnchorStorePolicy.disposition(phase: .awaitingAnchor(.inline), role: .inline),
                       .storeAndFeed)

        // Hidden (layout before activate): remember without touching the model.
        XCTAssertEqual(PlayerAnchorStorePolicy.disposition(phase: .hidden, role: .inline), .storeOnly)
        XCTAssertEqual(PlayerAnchorStorePolicy.disposition(phase: .hidden, role: .fullscreen), .storeOnly)

        // A departing page's late measurement while docked/mid-minimize must
        // never repopulate anchors that minimize() cleared. Fullscreen rects
        // are stage-derived, so a fullscreen-role measurement is never stored
        // while visible.
        let ignored: [(PlayerPresentationPhase, AnchorRole)] = [
            (.mini, .inline), (.mini, .fullscreen),
            (.fullscreen, .inline), (.fullscreen, .fullscreen),
            (.settling(.minimize, committed: true), .inline),
            (.settling(.minimize, committed: false), .inline),
            (.tracking(.minimize, .pull), .inline),
            (.awaitingAnchor(.fullscreen), .inline),
            (.awaitingAnchor(.inline), .fullscreen),
            (.closing, .inline),
            (.settling(.restore, committed: true), .inline),
            (.inline, .fullscreen),
        ]
        for (phase, role) in ignored {
            XCTAssertEqual(PlayerAnchorStorePolicy.disposition(phase: phase, role: role), .ignore,
                           "\(phase) / \(role)")
        }
    }

    // MARK: - m3: stage pointer hit policy

    func testHitPolicyInlineMiniHiddenClosing() {
        let inline = self.model(in: .inline).output()
        XCTAssertTrue(inline.hitTesting.isInlineChromeHittable, "precondition: Wave A inline gate is live")
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(inline),
                       "inline stage stays transparent (page chrome/scroll underneath)")

        let mini = self.model(in: .mini).output()
        XCTAssertTrue(mini.hitTesting.isMiniHittable)
        XCTAssertTrue(PlayerSurfaceHitPolicy.acceptsPointerEvents(mini))

        var closingModel = self.model(in: .mini)
        let closing = closingModel.handle(.beginMorph(.close, .close), now: 1.0)
        XCTAssertEqual(closing.phase, .closing)
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(closing))
        let hidden = settle(&closingModel)
        XCTAssertEqual(hidden.phase, .hidden)
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(hidden))
    }

    func testHitPolicyNeverAcceptsDuringMinimizeFlight() {
        // Committed minimize flight: Wave A's mini gate goes live late in the
        // flight; the stage must still never swallow clicks (page is beneath).
        var model = self.model(in: .inline)
        model.handle(.beginMorph(.minimize, .navigation), now: 1.0)
        var output = model.output()
        XCTAssertEqual(output.phase, .settling(.minimize, committed: true))
        var frames = 0
        var sawMiniGateLive = false
        while frames < 600, case .settling(.minimize, true) = output.phase {
            XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(output),
                           "minimize flight must not accept hits (p=\(output.transitionProgress))")
            if output.hitTesting.isMiniHittable { sawMiniGateLive = true }
            output = model.advance(by: 1.0 / 60)
            frames += 1
        }
        XCTAssertTrue(sawMiniGateLive, "precondition: mini gate is live late in the minimize flight")
        XCTAssertEqual(output.phase, .mini)
        XCTAssertTrue(PlayerSurfaceHitPolicy.acceptsPointerEvents(output))

        // Pull gesture tracking toward mini: late in the gesture the mini gate
        // is live, yet the stage stays transparent so the page underneath wins.
        var drag = self.model(in: .inline)
        drag.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        let late = drag.handle(.gestureMoved(rawDistance: 450), now: 1.032)
        XCTAssertEqual(late.phase, .tracking(.minimize, .pull))
        XCTAssertTrue(late.hitTesting.isMiniHittable, "precondition: mini gate live at capped progress")
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(late))
    }

    func testHitPolicyFollowsOutputDuringRestore() {
        var model = self.model(in: .mini)
        let awaiting = model.handle(.beginMorph(.restore, .navigation), now: 1.0)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        XCTAssertTrue(awaiting.hitTesting.isMiniHittable, "docked mini appearance is held while awaiting")
        XCTAssertTrue(PlayerSurfaceHitPolicy.acceptsPointerEvents(awaiting))

        model.handle(.anchorMeasured(inlineSurface()), now: 1.02)
        var output = model.output()
        XCTAssertEqual(output.phase, .settling(.restore, committed: true))
        var frames = 0
        var sawAccepted = false
        var sawRejected = false
        while frames < 600, case .settling(.restore, true) = output.phase {
            let expected = output.hitTesting.isMiniHittable
            XCTAssertEqual(PlayerSurfaceHitPolicy.acceptsPointerEvents(output), expected,
                           "restore flight follows the output gate (p=\(output.transitionProgress))")
            if expected { sawAccepted = true } else { sawRejected = true }
            output = model.advance(by: 1.0 / 60)
            frames += 1
        }
        XCTAssertTrue(sawAccepted, "mini gate is live early in the restore flight")
        XCTAssertTrue(sawRejected, "inline gate is not a stage hit gate (chrome layer is above)")
        XCTAssertEqual(output.phase, .inline)
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(output))

        // Fresh activation from hidden awaits its anchor with no surface/chrome:
        // stay transparent.
        var fresh = PlayerPresentationModel(stage: stage)
        let activation = fresh.handle(.beginMorph(.restore, .navigation), now: 0)
        XCTAssertEqual(activation.phase, .awaitingAnchor(.inline))
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(activation))
    }

    func testHitPolicyFullscreenAndExitFlight() {
        var model = self.model(in: .fullscreen)
        let full = model.output()
        XCTAssertTrue(PlayerSurfaceHitPolicy.acceptsPointerEvents(full))

        // Exit fullscreen toward inline: follow the fullscreen gates only.
        model.handle(.beginMorph(.fullscreen, .programmatic), now: 1.0)
        model.handle(.anchorMeasured(inlineSurface()), now: 1.01)
        var output = model.output()
        XCTAssertEqual(output.phase, .settling(.fullscreen, committed: true))
        var frames = 0
        while frames < 600, case .settling(.fullscreen, true) = output.phase {
            let expected = output.hitTesting.isFullscreenBackdropHittable
                || output.hitTesting.isFullscreenChromeHittable
            XCTAssertEqual(PlayerSurfaceHitPolicy.acceptsPointerEvents(output), expected)
            output = model.advance(by: 1.0 / 60)
            frames += 1
        }
        XCTAssertEqual(output.phase, .inline)
        XCTAssertFalse(PlayerSurfaceHitPolicy.acceptsPointerEvents(output))
    }
}
