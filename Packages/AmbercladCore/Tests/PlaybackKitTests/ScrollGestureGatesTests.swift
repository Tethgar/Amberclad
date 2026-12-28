import CoreGraphics
import XCTest
@testable import PlaybackKit

/// Pure tests for the Step 8 scroll-gesture gates plus model-driven
/// integration checks of the exact sequences the monitors/controller perform
/// (pull → minimize, page-leaves-top abort → bounce back, mini scroll →
/// restore).
final class ScrollGestureGatesTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func inlineSurface() -> PlayerSurfaceRect {
        PlayerStageGeometry.inlineRect(fitting: CGRect(x: 220, y: 120, width: 1000, height: 600),
                                       in: stage)
    }

    private func isSettling(_ phase: PlayerPresentationPhase) -> Bool {
        if case .settling = phase { return true }
        return false
    }

    private func settle(_ model: inout PlayerPresentationModel,
                        maxFrames: Int = 600) -> PlayerPresentationOutput {
        var output = model.output()
        var frames = 0
        while frames < maxFrames {
            guard isSettling(output.phase) || output.phase == .closing
                || output.phase == .awaitingAnchor(.inline) else { break }
            output = model.advance(by: 1.0 / 60)
            frames += 1
        }
        return output
    }

    private func inlineModel() -> PlayerPresentationModel {
        var model = PlayerPresentationModel(stage: stage)
        model.handle(.beginMorph(.restore, .navigation), now: 0)
        model.handle(.anchorMeasured(PlayerSurfaceRect(
            rect: PlayerStageGeometry.inlineRect(fitting: CGRect(x: 220, y: 120, width: 1000, height: 600),
                                                 in: stage).rect,
            corners: .uniform(PlayerStageGeometry.inlineCornerRadius))), now: 0.01)
        return model
    }

    private func miniModel() -> PlayerPresentationModel {
        var model = inlineModel()
        model.handle(.beginMorph(.minimize, .navigation), now: 0.02)
        _ = settle(&model)
        return model
    }

    // MARK: - PullToMinimizeGate

    func testPullEligibilityIsLatchedAtGestureStart() {
        var outside = PullToMinimizeGate()
        XCTAssertFalse(outside.begin(pointerInside: false, pageAtTop: true))
        XCTAssertFalse(outside.isEligible)
        XCTAssertEqual(outside.sample(deltaY: 200, pageAtTop: true), .ignore)
        XCTAssertEqual(outside.end(), .ignore)

        var offTop = PullToMinimizeGate()
        XCTAssertFalse(offTop.begin(pointerInside: true, pageAtTop: false))
        XCTAssertEqual(offTop.sample(deltaY: 200, pageAtTop: true), .ignore,
                       "a gesture that began off the top never becomes a pull when it reaches the top")

        var nested = PullToMinimizeGate()
        XCTAssertFalse(nested.begin(pointerInside: true, pageAtTop: true, overNestedScroll: true))
        XCTAssertEqual(nested.sample(deltaY: 200, pageAtTop: true), .ignore)

        // Momentum never starts a gesture.
        var momentum = PullToMinimizeGate()
        XCTAssertFalse(momentum.begin(pointerInside: true, pageAtTop: true, isMomentum: true))
        XCTAssertEqual(momentum.sample(deltaY: 200, pageAtTop: true), .ignore)

        var eligible = PullToMinimizeGate()
        XCTAssertTrue(eligible.begin(pointerInside: true, pageAtTop: true))
        XCTAssertTrue(eligible.isEligible)
        XCTAssertFalse(eligible.didBeginTransition)
    }

    func testPullAccumulatesUpToActivationThenMovesAndEnds() {
        var gate = PullToMinimizeGate(activationDistance: PlayerGestureSpec.pull.activationDistance)
        gate.begin(pointerInside: true, pageAtTop: true)

        // Drag from the spec's activation distance (6 pt).
        XCTAssertEqual(gate.sample(deltaY: 2, pageAtTop: true), .accumulate(rawDistance: 2))
        XCTAssertFalse(gate.didBeginTransition)
        XCTAssertEqual(gate.sample(deltaY: 3, pageAtTop: true), .accumulate(rawDistance: 5))
        XCTAssertEqual(gate.sample(deltaY: 1, pageAtTop: true), .begin(rawDistance: 6))
        XCTAssertTrue(gate.didBeginTransition)
        XCTAssertEqual(gate.sample(deltaY: 30, pageAtTop: true), .move(rawDistance: 36))
        XCTAssertEqual(gate.sample(deltaY: -10, pageAtTop: true), .move(rawDistance: 26),
                       "a reverse sample only reduces cumulative travel; it does not abort a live pull")

        XCTAssertEqual(gate.end(pageAtTop: true), .end)
        XCTAssertFalse(gate.isEligible)
        XCTAssertEqual(gate.rawDistance, 0)
        XCTAssertEqual(gate.sample(deltaY: 30, pageAtTop: true), .ignore, "state is cleared after end")
    }

    func testPullEndBeforeActivationNeverBegins() {
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(gate.sample(deltaY: 4, pageAtTop: true), .accumulate(rawDistance: 4))
        XCTAssertEqual(gate.end(), .ignore)
        XCTAssertFalse(gate.didBeginTransition)
    }

    func testPullReleasingAtTopRequiresConfirmationOnlyViaPolicy() {
        // The gate is independent of the confirmation policy: it reports
        // begin/end decisions; the model applies WatchPullTriggerPolicy +
        // WatchPullConfirmationGate from topEntryTime.
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(gate.sample(deltaY: 20, pageAtTop: true), .begin(rawDistance: 20))
        XCTAssertEqual(gate.end(pageAtTop: true), .end)
    }

    func testPullLeavingTopBeforeActivationPermanentlyInvalidates() {
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(gate.sample(deltaY: 3, pageAtTop: true), .accumulate(rawDistance: 3))
        // The page scrolls away from the top mid-gesture.
        XCTAssertEqual(gate.sample(deltaY: 3, pageAtTop: false), .dead)
        XCTAssertFalse(gate.isEligible)
        // Reversing back to the top in the same gesture must not start a pull.
        XCTAssertEqual(gate.sample(deltaY: 300, pageAtTop: true), .ignore)
        XCTAssertEqual(gate.end(pageAtTop: true), .ignore)
        XCTAssertFalse(gate.didBeginTransition)
    }

    func testPullLeavingTopAfterActivationCancelsTransition() {
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(gate.sample(deltaY: 60, pageAtTop: true), .begin(rawDistance: 60))
        XCTAssertEqual(gate.sample(deltaY: 60, pageAtTop: true), .move(rawDistance: 120))
        XCTAssertEqual(gate.sample(deltaY: -20, pageAtTop: false), .cancel)
        XCTAssertFalse(gate.isEligible)
        XCTAssertFalse(gate.didBeginTransition)
        XCTAssertEqual(gate.sample(deltaY: 60, pageAtTop: true), .ignore)
    }

    func testPullHorizontalTakeoverAndCancelledPhase() {
        // Horizontal dominates before activation: gesture is no longer a pull.
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(gate.sample(deltaY: 20, pageAtTop: true, horizontal: true), .ignore)
        XCTAssertFalse(gate.isEligible)
        XCTAssertEqual(gate.sample(deltaY: 40, pageAtTop: true), .ignore)

        // Horizontal dominates after activation: abort the live morph.
        var active = PullToMinimizeGate()
        active.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(active.sample(deltaY: 40, pageAtTop: true), .begin(rawDistance: 40))
        XCTAssertEqual(active.sample(deltaY: 40, pageAtTop: true, horizontal: true), .cancel)

        // System cancellation aborts an active gesture, ignores an inactive one.
        var cancelActive = PullToMinimizeGate()
        cancelActive.begin(pointerInside: true, pageAtTop: true)
        _ = cancelActive.sample(deltaY: 40, pageAtTop: true)
        XCTAssertEqual(cancelActive.cancel(), .cancel)
        XCTAssertFalse(cancelActive.isEligible)

        var cancelIdle = PullToMinimizeGate()
        cancelIdle.begin(pointerInside: true, pageAtTop: true)
        XCTAssertEqual(cancelIdle.cancel(), .ignore)

        // Ending with the page off top or horizontally dominated cancels.
        var endOffTop = PullToMinimizeGate()
        endOffTop.begin(pointerInside: true, pageAtTop: true)
        _ = endOffTop.sample(deltaY: 40, pageAtTop: true)
        XCTAssertEqual(endOffTop.end(pageAtTop: false), .cancel)

        var endHorizontal = PullToMinimizeGate()
        endHorizontal.begin(pointerInside: true, pageAtTop: true)
        _ = endHorizontal.sample(deltaY: 40, pageAtTop: true)
        XCTAssertEqual(endHorizontal.end(horizontal: true), .cancel)
    }

    // MARK: - MiniRestoreScrollGate

    func testMiniRestoreEligibilityAndDirection() {
        var outside = MiniRestoreScrollGate()
        XCTAssertFalse(outside.begin(pointerInside: false))
        XCTAssertEqual(outside.sample(deltaY: -40), .ignore)

        var momentum = MiniRestoreScrollGate()
        XCTAssertFalse(momentum.begin(pointerInside: true, isMomentum: true))
        XCTAssertEqual(momentum.sample(deltaY: -40), .ignore)

        var gate = MiniRestoreScrollGate()
        XCTAssertTrue(gate.begin(pointerInside: true))
        // Downward scroll is negative; travel accumulates -deltaY.
        XCTAssertEqual(gate.sample(deltaY: 12), .ignore,
                       "scrolling the other way never starts a restore")
        XCTAssertFalse(gate.isEligible)
        XCTAssertEqual(gate.sample(deltaY: -12), .ignore,
                       "after an invalidating sample the same gesture stays disqualified")

        gate.begin(pointerInside: true)
        XCTAssertEqual(gate.sample(deltaY: -2), .accumulate(rawDistance: 2))
        XCTAssertEqual(gate.sample(deltaY: -2), .begin(rawDistance: 4))
        XCTAssertTrue(gate.didBeginTransition)
        XCTAssertEqual(gate.sample(deltaY: -30), .move(rawDistance: 34))
        XCTAssertEqual(gate.end(), .end)
        XCTAssertEqual(gate.rawDistance, 0)
    }

    func testMiniRestoreReverseOrHorizontalAbortsActiveGesture() {
        var reverse = MiniRestoreScrollGate()
        reverse.begin(pointerInside: true)
        XCTAssertEqual(reverse.sample(deltaY: -30), .begin(rawDistance: 30))
        XCTAssertEqual(reverse.sample(deltaY: 5), .cancel)
        XCTAssertFalse(reverse.isEligible)
        XCTAssertEqual(reverse.sample(deltaY: -30), .ignore)

        var horizontal = MiniRestoreScrollGate()
        horizontal.begin(pointerInside: true)
        XCTAssertEqual(horizontal.sample(deltaY: -30), .begin(rawDistance: 30))
        XCTAssertEqual(horizontal.sample(deltaY: -30, horizontal: true), .cancel)

        var endHorizontal = MiniRestoreScrollGate()
        endHorizontal.begin(pointerInside: true)
        _ = endHorizontal.sample(deltaY: -30)
        XCTAssertEqual(endHorizontal.end(horizontal: true), .cancel)

        var cancelActive = MiniRestoreScrollGate()
        cancelActive.begin(pointerInside: true)
        _ = cancelActive.sample(deltaY: -30)
        XCTAssertEqual(cancelActive.cancel(), .cancel)

        var cancelIdle = MiniRestoreScrollGate()
        cancelIdle.begin(pointerInside: true)
        XCTAssertEqual(cancelIdle.cancel(), .ignore)
    }

    // MARK: - Model-driven sequences (what the controller actually runs)

    func testPullGateSequenceDrivesModelFromInlineToMini() {
        var model = inlineModel()
        XCTAssertEqual(model.phase, .inline)
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        var now: TimeInterval = 1.0
        var began = false
        for _ in 0..<10 {
            now += 0.016
            switch gate.sample(deltaY: 30, pageAtTop: true) {
            case .begin(let raw):
                XCTAssertFalse(began)
                began = true
                model.handle(.gestureBegan(.minimize, .pull, .pull), now: now)
                model.handle(.gestureMoved(rawDistance: raw), now: now)
            case .move(let raw):
                XCTAssertTrue(began)
                model.handle(.gestureMoved(rawDistance: raw), now: now)
            case .accumulate, .ignore, .dead, .end, .cancel:
                XCTFail("unexpected decision during a steady pull")
            }
        }
        XCTAssertTrue(began)
        XCTAssertEqual(model.phase, .tracking(.minimize, .pull))
        now += 0.016
        XCTAssertEqual(gate.end(pageAtTop: true), .end)
        let ended = model.handle(.gestureEnded(now: now), now: now)
        XCTAssertEqual(ended.phase, .settling(.minimize, committed: true),
                       "a committed pull minimizes without popping the route")
        let settled = settle(&model)
        XCTAssertEqual(settled.phase, .mini)
        XCTAssertTrue(settled.hitTesting.isMiniHittable)
    }

    func testPullAbortRewindBouncesBackInlineInsteadOfMinimizing() {
        var model = inlineModel()
        var gate = PullToMinimizeGate()
        gate.begin(pointerInside: true, pageAtTop: true)
        var now: TimeInterval = 1.0
        now += 0.016
        guard case .begin(let raw) = gate.sample(deltaY: 150, pageAtTop: true) else {
            return XCTFail("expected begin")
        }
        model.handle(.gestureBegan(.minimize, .pull, .pull), now: now)
        model.handle(.gestureMoved(rawDistance: raw), now: now)
        XCTAssertEqual(model.phase, .tracking(.minimize, .pull))
        XCTAssertGreaterThan(model.transitionProgress, 0.5, "progress is past the commit threshold")

        // The page leaves the top: the gate reports .cancel. The controller's
        // cancel path rewinds the model's own tracker to ~zero travel on the
        // shared clock before ending, so the release verdict can never commit.
        now += 0.016
        XCTAssertEqual(gate.sample(deltaY: -5, pageAtTop: false), .cancel)
        let spec = PlayerGestureSpec.pull
        model.handle(.gestureMoved(rawDistance: spec.fullTravel * 0.001), now: now)
        let ended = model.handle(.gestureEnded(now: now), now: now)
        XCTAssertEqual(ended.phase, .settling(.minimize, committed: false))
        let settled = settle(&model)
        XCTAssertEqual(settled.phase, .inline, "an aborted pull must bounce back inline, never dock")
        XCTAssertTrue(settled.hitTesting.isInlineChromeHittable)
    }

    func testMiniRestoreGateSequenceDrivesModelFromMiniToAwaitingInline() {
        var model = miniModel()
        XCTAssertEqual(model.phase, .mini)
        var gate = MiniRestoreScrollGate()
        gate.begin(pointerInside: true)
        var now: TimeInterval = 2.0
        for _ in 0..<5 {
            now += 0.016
            switch gate.sample(deltaY: -30) {
            case .begin(let raw):
                model.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: now)
                model.handle(.gestureMoved(rawDistance: raw), now: now)
            case .move(let raw):
                model.handle(.gestureMoved(rawDistance: raw), now: now)
            case .accumulate, .ignore, .end, .cancel:
                XCTFail("unexpected decision during a steady scroll-down")
            }
        }
        XCTAssertEqual(model.phase, .tracking(.restore, .miniScroll))
        // Tracking still follows the gesture 1:1 (shadow stays, peek grows).
        let tracking = model.output()
        XCTAssertEqual(tracking.shadowWeight, 1)
        XCTAssertTrue(tracking.hitTesting.isMiniHittable)

        now += 0.016
        XCTAssertEqual(gate.end(), .end)
        let ended = model.handle(.gestureEnded(now: now), now: now)
        XCTAssertEqual(ended.phase, .awaitingAnchor(.inline),
                       "a committed restore waits for the inline anchor; the app pushes the player route")

        // The controller asks for a fresh anchor measurement against the page
        // that the restore route push mounts.
        let anchor = PlayerSurfaceRect(
            rect: PlayerStageGeometry.inlineRect(fitting: CGRect(x: 100, y: 80, width: 1100, height: 620),
                                                 in: stage).rect,
            corners: .uniform(PlayerStageGeometry.inlineCornerRadius)
        )
        let resolved = model.handle(.anchorMeasured(anchor), now: now + 0.016)
        XCTAssertEqual(resolved.phase, .settling(.restore, committed: true))
        let settled = settle(&model)
        XCTAssertEqual(settled.phase, .inline)
        XCTAssertEqual(settled.surfaceRect, anchor)
    }

    func testMiniRestoreAbortBouncesBackToMini() {
        var model = miniModel()
        var gate = MiniRestoreScrollGate()
        gate.begin(pointerInside: true)
        let start: TimeInterval = 3.0
        guard case .begin(let raw) = gate.sample(deltaY: -40) else { return XCTFail("expected begin") }
        model.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: start)
        model.handle(.gestureMoved(rawDistance: raw), now: start)
        XCTAssertEqual(model.phase, .tracking(.restore, .miniScroll))

        // Horizontal takeover: gate cancels; controller rewinds and ends.
        let t = start + 0.016
        XCTAssertEqual(gate.sample(deltaY: 0, horizontal: true), .cancel)
        model.handle(.gestureMoved(rawDistance: PlayerGestureSpec.miniRestore.fullTravel * 0.001), now: t)
        let ended = model.handle(.gestureEnded(now: t), now: t)
        XCTAssertEqual(ended.phase, .settling(.restore, committed: false))
        let settled = settle(&model)
        XCTAssertEqual(settled.phase, .mini, "an aborted restore bounces back to the docked mini")
    }
}
