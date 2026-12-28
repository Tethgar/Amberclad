import CoreGraphics
import XCTest
@testable import PlaybackKit

final class PlayerPresentationModelTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // MARK: - Helpers

    private func inlineSurface(offset: CGFloat = 0) -> PlayerSurfaceRect {
        let bounds = CGRect(x: 220, y: 120 + offset, width: 1000, height: 600)
        return PlayerStageGeometry.inlineRect(fitting: bounds, in: stage)
    }

    private func miniSurface() -> PlayerSurfaceRect {
        PlayerStageGeometry.miniRect(in: stage)
    }

    private func isSettling(_ phase: PlayerPresentationPhase) -> Bool {
        if case .settling = phase { return true }
        return false
    }

    /// Advances at 60 fps until the model leaves `settling` (or `closing`).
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

    /// Builds a model in a steady live phase using only the public event API.
    private func model(in phase: PlayerPresentationPhase,
                       reduceMotion: Bool = false) -> PlayerPresentationModel {
        var model = PlayerPresentationModel(stage: stage, reduceMotion: reduceMotion)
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

    private func assertBounded(_ output: PlayerPresentationOutput,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(output.transitionProgress.isFinite, "progress not finite", file: file, line: line)
        XCTAssertGreaterThanOrEqual(output.transitionProgress, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(output.transitionProgress,
                                 Double(PlayerStageGeometry.progressLimit) + 1e-9,
                                 file: file, line: line)
        XCTAssertGreaterThanOrEqual(output.surfaceOpacity, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(output.surfaceOpacity, 1, file: file, line: line)
        let values = [
            output.chromeOpacities.inline, output.chromeOpacities.mini,
            output.chromeOpacities.fullscreen,
            output.backdropOpacity, output.shadowWeight,
        ]
        for value in values {
            XCTAssertTrue(value.isFinite, "derived value not finite", file: file, line: line)
            XCTAssertGreaterThanOrEqual(value, -1e-9, file: file, line: line)
            XCTAssertLessThanOrEqual(value, 1 + 1e-9, file: file, line: line)
        }
        if let rect = output.surfaceRect {
            XCTAssertTrue(rect.rect.width.isFinite && rect.rect.height.isFinite,
                          file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.rect.width, 0, file: file, line: line)
            XCTAssertGreaterThanOrEqual(rect.rect.height, 0, file: file, line: line)
        }
    }

    /// The awaiting-anchor output must match the p = 0 output of the flight
    /// it hands off to (only `phase` and `needsAnchor` differ), so a slow
    /// layout pass never pops geometry, chrome, backdrop, shadow, or hit-testing.
    private func assertAwaitingContinuity(_ awaiting: PlayerPresentationOutput,
                                          _ flight: PlayerPresentationOutput,
                                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(awaiting.surfaceRect, flight.surfaceRect, "rect popped", file: file, line: line)
        XCTAssertEqual(awaiting.surfaceOpacity, flight.surfaceOpacity, "opacity popped", file: file, line: line)
        XCTAssertEqual(awaiting.chromeOpacities, flight.chromeOpacities, "chrome popped", file: file, line: line)
        XCTAssertEqual(awaiting.backdropOpacity, flight.backdropOpacity, "backdrop popped", file: file, line: line)
        XCTAssertEqual(awaiting.shadowWeight, flight.shadowWeight, "shadow popped", file: file, line: line)
        XCTAssertEqual(awaiting.hitTesting, flight.hitTesting, "hit-testing popped", file: file, line: line)
        XCTAssertEqual(awaiting.transitionProgress, flight.transitionProgress, "progress popped", file: file, line: line)
        XCTAssertNotNil(awaiting.needsAnchor, file: file, line: line)
        XCTAssertNil(flight.needsAnchor, file: file, line: line)
        XCTAssertNotEqual(awaiting.phase, flight.phase, file: file, line: line)
    }

    // MARK: - Tests

    func testInitialHiddenOutputAndIllegalEventsFromHidden() {
        var model = PlayerPresentationModel(stage: stage)
        let out = model.output()
        XCTAssertEqual(out.phase, .hidden)
        XCTAssertNil(out.surfaceRect)
        XCTAssertEqual(out.surfaceOpacity, 0)
        XCTAssertEqual(out.chromeOpacities, .zero)
        XCTAssertEqual(out.backdropOpacity, 0)
        XCTAssertEqual(out.shadowWeight, 0)
        XCTAssertFalse(out.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(out.hitTesting.isMiniHittable)
        XCTAssertFalse(out.hitTesting.isFullscreenBackdropHittable)
        XCTAssertFalse(out.hitTesting.isFullscreenChromeHittable)
        XCTAssertNil(out.needsAnchor)

        for kind in [MorphKind.minimize, .fullscreen, .close] {
            let result = model.handle(.beginMorph(kind, .programmatic), now: 1)
            XCTAssertEqual(result.phase, .hidden, "\(kind) must be ignored from hidden")
            XCTAssertEqual(model.phase, .hidden)
        }
        XCTAssertEqual(model.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.1).phase, .hidden)
        XCTAssertEqual(model.handle(.gestureMoved(rawDistance: 100), now: 1.2).phase, .hidden)
        XCTAssertEqual(model.handle(.gestureEnded(now: 1.23), now: 1.3).phase, .hidden)
        XCTAssertEqual(model.handle(.anchorTimeout, now: 1.4).phase, .hidden)
        XCTAssertEqual(model.handle(.anchorMeasured(inlineSurface()), now: 1.5).phase, .hidden)
    }

    func testHiddenRestoreActivatesInlineOnMeasuredAnchor() {
        var model = PlayerPresentationModel(stage: stage)
        let started = model.handle(.beginMorph(.restore, .navigation), now: 0)
        XCTAssertEqual(started.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(started.needsAnchor, .inline)
        XCTAssertNil(started.surfaceRect)
        XCTAssertEqual(started.surfaceOpacity, 0)

        // A degenerate measurement is ignored while waiting.
        let ignored = model.handle(.anchorMeasured(.uniform(.zero, cornerRadius: 14)), now: 0.01)
        XCTAssertEqual(ignored.phase, .awaitingAnchor(.inline))

        let anchor = inlineSurface()
        let inline = model.handle(.anchorMeasured(anchor), now: 0.02)
        XCTAssertEqual(inline.phase, .inline)
        XCTAssertNil(inline.needsAnchor)
        XCTAssertEqual(inline.surfaceRect, anchor)
        XCTAssertEqual(inline.surfaceOpacity, 1)
        XCTAssertEqual(inline.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(inline.shadowWeight, 0)
        XCTAssertTrue(inline.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(inline.hitTesting.isMiniHittable)

        // While inline, anchor updates refresh the live rect (scroll / resize).
        let scrolled = inlineSurface(offset: 40)
        let updated = model.handle(.anchorMeasured(scrolled), now: 0.04)
        XCTAssertEqual(updated.phase, .inline)
        XCTAssertEqual(updated.surfaceRect, scrolled)
    }

    func testIllegalTransitionTableLeavesModelUntouched() {
        let cases: [(PlayerPresentationPhase, MorphKind)] = [
            (.inline, .restore), (.inline, .close),
            (.mini, .minimize), (.mini, .fullscreen),
            (.fullscreen, .restore), (.fullscreen, .close),
        ]
        for (phase, kind) in cases {
            var model = self.model(in: phase)
            let before = model.output()
            let after = model.handle(.beginMorph(kind, .programmatic), now: model.now + 1)
            XCTAssertEqual(after.phase, phase, "\(kind) from \(phase) must be ignored")
            XCTAssertEqual(after, before, "\(kind) from \(phase) must not mutate output")
        }

        // Any morph while awaiting an anchor is ignored.
        var awaiting = PlayerPresentationModel(stage: stage)
        awaiting.handle(.beginMorph(.restore, .navigation), now: 0)
        let awaitingBefore = awaiting.output()
        XCTAssertEqual(awaiting.handle(.beginMorph(.minimize, .navigation), now: 0.01), awaitingBefore)
        XCTAssertEqual(awaiting.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.01).phase,
                       .awaitingAnchor(.inline))

        // Any morph while closing is ignored.
        var closing = self.model(in: .mini)
        closing.handle(.beginMorph(.close, .close), now: 1)
        let closingBefore = closing.output()
        XCTAssertEqual(closing.handle(.beginMorph(.restore, .programmatic), now: 1.01), closingBefore)
        XCTAssertEqual(closing.handle(.beginMorph(.minimize, .navigation), now: 1.01).phase, .closing)

        // Gestures are ignored in the wrong phases.
        var steady = self.model(in: .inline)
        XCTAssertEqual(steady.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: 2).phase, .inline)
        steady.handle(.beginMorph(.minimize, .navigation), now: 2.1)
        XCTAssertEqual(steady.handle(.gestureEnded(now: 2.2), now: 2.2).phase,
                       .settling(.minimize, committed: true))
    }

    func testInlineToMiniToRestoreCycle() {
        var model = self.model(in: .inline)
        let initial = model.output()
        let miniRect = miniSurface()

        let started = model.handle(.beginMorph(.minimize, .navigation), now: 0.1)
        XCTAssertEqual(started.phase, .settling(.minimize, committed: true))
        XCTAssertEqual(started.transitionProgress, 0)
        XCTAssertEqual(started.surfaceRect, initial.surfaceRect)

        var output = started
        var frames = 0
        var sawInlineFade = false
        var sawMidFlight = false
        var sawMiniChrome = false
        var sawShadow = false
        while frames < 600 {
            output = model.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.minimize, true) = output.phase else { break }
            assertBounded(output)
            if output.transitionProgress > 0.05, output.transitionProgress < 0.2,
               output.chromeOpacities.inline < 0.99 {
                sawInlineFade = true
            }
            if let width = output.surfaceRect?.rect.width, width < 600 {
                sawMidFlight = true
            }
            if output.chromeOpacities.mini > 0.9 { sawMiniChrome = true }
            if output.shadowWeight > 0.5 { sawShadow = true }
        }
        XCTAssertTrue(sawInlineFade, "inline chrome should fade out early in the flight")
        XCTAssertTrue(sawMidFlight, "surface should shrink with the flight")
        XCTAssertTrue(sawMiniChrome)
        XCTAssertTrue(sawShadow)
        XCTAssertLessThan(frames, 180, "spring should settle within three seconds")

        let mini = model.output()
        XCTAssertEqual(mini.phase, .mini)
        XCTAssertEqual(mini.surfaceRect, miniRect)
        XCTAssertEqual(mini.chromeOpacities, PlayerChromeOpacities(mini: 1))
        XCTAssertEqual(mini.shadowWeight, 1)
        XCTAssertTrue(mini.hitTesting.isMiniHittable)
        XCTAssertFalse(mini.hitTesting.isInlineChromeHittable)
        XCTAssertNil(mini.needsAnchor)

        // Restore waits for the measured inline anchor and previews from mini.
        let awaiting = model.handle(.beginMorph(.restore, .programmatic), now: model.now + 0.1)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaiting.needsAnchor, .inline)
        XCTAssertEqual(awaiting.surfaceRect, miniRect)
        XCTAssertEqual(awaiting.chromeOpacities, PlayerChromeOpacities(mini: 1))
        XCTAssertEqual(awaiting.shadowWeight, 1)

        let anchor = inlineSurface(offset: -30)
        let flight = model.handle(.anchorMeasured(anchor), now: model.now + 0.2)
        XCTAssertEqual(flight.phase, .settling(.restore, committed: true))
        XCTAssertNil(flight.needsAnchor)
        XCTAssertEqual(flight.shadowWeight, 1)

        let restored = settle(&model)
        XCTAssertEqual(restored.phase, .inline)
        XCTAssertEqual(restored.surfaceRect, anchor)
        XCTAssertEqual(restored.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(restored.shadowWeight, 0)
        XCTAssertTrue(restored.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(restored.hitTesting.isMiniHittable)
    }

    func testInlineToFullscreenToInlineMorphsThroughMeasuredInlineAnchor() throws {
        var model = self.model(in: .inline)
        let inlineRect = try XCTUnwrap(model.output().surfaceRect)
        let fullRect = PlayerStageGeometry.fullscreenRect(in: stage)

        // Inline -> fullscreen starts its flight directly from the inline rect.
        let enter = model.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.1)
        XCTAssertEqual(enter.phase, .settling(.fullscreen, committed: true))
        XCTAssertNil(enter.needsAnchor)
        XCTAssertEqual(enter.surfaceRect, inlineRect)
        XCTAssertEqual(enter.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(enter.backdropOpacity, 0)

        var output = enter
        var frames = 0
        var sawInlineFade = false
        var sawFullscreenFadeIn = false
        var sawBackdrop = false
        while frames < 600 {
            output = model.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.fullscreen, true) = output.phase else { break }
            assertBounded(output)
            let inlineOpacity = output.chromeOpacities.inline
            let fullscreenOpacity = output.chromeOpacities.fullscreen
            // Inline chrome fades out first, then fullscreen chrome fades in;
            // the two families never overlap.
            XCTAssertEqual(min(inlineOpacity, fullscreenOpacity), 0, accuracy: 1e-9)
            XCTAssertEqual(output.chromeOpacities.mini, 0)
            if inlineOpacity > 0.05, inlineOpacity < 0.95 { sawInlineFade = true }
            if fullscreenOpacity > 0.05, fullscreenOpacity < 0.95 { sawFullscreenFadeIn = true }
            if output.backdropOpacity > 0.05, output.backdropOpacity < 0.95 { sawBackdrop = true }
        }
        XCTAssertTrue(sawInlineFade, "inline chrome should fade out first")
        XCTAssertTrue(sawFullscreenFadeIn, "fullscreen chrome should fade in later")
        XCTAssertTrue(sawBackdrop, "the fullscreen backdrop should fade in")
        XCTAssertLessThan(frames, 180, "spring should settle within three seconds")

        let full = model.output()
        XCTAssertEqual(full.phase, .fullscreen)
        XCTAssertEqual(full.surfaceRect, fullRect)
        XCTAssertEqual(full.chromeOpacities, PlayerChromeOpacities(fullscreen: 1))
        XCTAssertEqual(full.backdropOpacity, 1)
        XCTAssertEqual(full.shadowWeight, 0)
        XCTAssertEqual(full.surfaceRect?.corners, .zero)
        XCTAssertTrue(full.hitTesting.isFullscreenBackdropHittable)
        XCTAssertTrue(full.hitTesting.isFullscreenChromeHittable)
        XCTAssertFalse(full.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(full.hitTesting.isMiniHittable)

        // Toggling fullscreen again exits through the measured inline anchor.
        let back = model.handle(.beginMorph(.fullscreen, .fullscreen), now: model.now + 0.5)
        XCTAssertEqual(back.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(back.needsAnchor, .inline)
        XCTAssertEqual(back.surfaceRect, fullRect)
        // Holds the fullscreen steady appearance while the inline anchor is measured.
        XCTAssertEqual(back.chromeOpacities, PlayerChromeOpacities(fullscreen: 1))
        XCTAssertEqual(back.backdropOpacity, 1)
        XCTAssertEqual(back.shadowWeight, 0)
        XCTAssertTrue(back.hitTesting.isFullscreenBackdropHittable)
        XCTAssertTrue(back.hitTesting.isFullscreenChromeHittable)
        XCTAssertFalse(back.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(back.hitTesting.isMiniHittable)

        let returnAnchor = inlineSurface(offset: 30)
        let returning = model.handle(.anchorMeasured(returnAnchor), now: model.now + 0.51)
        XCTAssertEqual(returning.phase, .settling(.fullscreen, committed: true))
        var sawExitShadow = false
        var exitFrames = 0
        var exitOutput = returning
        while exitFrames < 600 {
            exitOutput = model.advance(by: 1.0 / 60)
            exitFrames += 1
            guard case .settling(.fullscreen, true) = exitOutput.phase else { break }
            assertBounded(exitOutput)
            if exitOutput.shadowWeight > 0.45 { sawExitShadow = true }
        }
        XCTAssertTrue(sawExitShadow, "fullscreen exit elevates the surface briefly")
        let done = model.output()
        XCTAssertEqual(done.phase, .inline)
        XCTAssertEqual(done.surfaceRect, returnAnchor)
        XCTAssertEqual(done.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(done.backdropOpacity, 0)
        XCTAssertEqual(done.shadowWeight, 0)
    }

    func testFullscreenToMiniMinimizesThroughFlight() throws {
        var model = self.model(in: .fullscreen)
        let fullRect = try XCTUnwrap(model.output().surfaceRect)
        XCTAssertEqual(fullRect, PlayerStageGeometry.fullscreenRect(in: stage))

        let minimize = model.handle(.beginMorph(.minimize, .navigation), now: 0.1)
        XCTAssertEqual(minimize.phase, .settling(.minimize, committed: true))
        XCTAssertEqual(minimize.surfaceRect, fullRect)

        var output = minimize
        var frames = 0
        var sawFullscreenChromeFade = false
        var sawBackdropFade = false
        while frames < 600 {
            output = model.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.minimize, true) = output.phase else { break }
            assertBounded(output)
            XCTAssertEqual(output.chromeOpacities.inline, 0)
            if output.chromeOpacities.fullscreen > 0.05, output.chromeOpacities.fullscreen < 0.95 {
                sawFullscreenChromeFade = true
            }
            if output.backdropOpacity > 0.05, output.backdropOpacity < 0.95 {
                sawBackdropFade = true
            }
        }
        XCTAssertTrue(sawFullscreenChromeFade, "fullscreen chrome should fade out early")
        XCTAssertTrue(sawBackdropFade, "the fullscreen backdrop should fade out")
        XCTAssertLessThan(frames, 180)

        let mini = model.output()
        XCTAssertEqual(mini.phase, .mini)
        XCTAssertEqual(mini.surfaceRect, miniSurface())
        XCTAssertEqual(mini.chromeOpacities, PlayerChromeOpacities(mini: 1))
        XCTAssertEqual(mini.backdropOpacity, 0)
        XCTAssertEqual(mini.shadowWeight, 1)
        XCTAssertTrue(mini.hitTesting.isMiniHittable)
    }

    func testFullscreenExitToInlineAwaitsMeasuredInlineAnchor() {
        var model = self.model(in: .fullscreen)
        let fullRect = PlayerStageGeometry.fullscreenRect(in: stage)

        let exit = model.handle(.beginMorph(.fullscreen, .programmatic), now: 0.1)
        XCTAssertEqual(exit.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(exit.needsAnchor, .inline)
        XCTAssertEqual(exit.surfaceRect, fullRect)
        // Holds fullscreen chrome/backdrop while the inline anchor is measured.
        XCTAssertEqual(exit.chromeOpacities, PlayerChromeOpacities(fullscreen: 1))
        XCTAssertEqual(exit.backdropOpacity, 1)
        XCTAssertEqual(exit.shadowWeight, 0)
        XCTAssertTrue(exit.hitTesting.isFullscreenBackdropHittable)
        XCTAssertTrue(exit.hitTesting.isFullscreenChromeHittable)
        XCTAssertFalse(exit.hitTesting.isInlineChromeHittable)

        let anchor = inlineSurface(offset: 20)
        let flight = model.handle(.anchorMeasured(anchor), now: 0.12)
        XCTAssertEqual(flight.phase, .settling(.fullscreen, committed: true))
        XCTAssertNil(flight.needsAnchor)

        let output = settle(&model)
        XCTAssertEqual(output.phase, .inline)
        XCTAssertEqual(output.surfaceRect, anchor)
        XCTAssertEqual(output.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertTrue(output.hitTesting.isInlineChromeHittable)
    }

    func testPullFromIdleTopMinimizesOnFirstPull() throws {
        var model = self.model(in: .inline)
        XCTAssertNil(model.topEntryTime)
        let inline = try XCTUnwrap(model.output().surfaceRect)

        let begin = model.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        XCTAssertEqual(begin.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(begin.transitionProgress, 0)
        XCTAssertTrue(begin.hitTesting.isInlineChromeHittable)

        // p = 0.125: inline chrome is still partly visible, so still hittable.
        let early = model.handle(.gestureMoved(rawDistance: 30), now: 1.016)
        XCTAssertEqual(early.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(early.transitionProgress, 30.0 / 240.0, accuracy: 1e-6)
        XCTAssertGreaterThan(early.chromeOpacities.inline, 0.01)
        XCTAssertTrue(early.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(early.hitTesting.isMiniHittable)

        // p = 0.583: inline chrome has faded out and is no longer hittable.
        let moved = model.handle(.gestureMoved(rawDistance: 140), now: 1.032)
        XCTAssertEqual(moved.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(moved.transitionProgress, 140.0 / 240.0, accuracy: 1e-6)
        let movedHeight = try XCTUnwrap(moved.surfaceRect).rect.height
        XCTAssertLessThan(movedHeight, inline.rect.height)
        XCTAssertGreaterThan(movedHeight, miniSurface().rect.height)
        XCTAssertEqual(moved.chromeOpacities.inline, 0, accuracy: 1e-9)
        XCTAssertFalse(moved.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(moved.hitTesting.isMiniHittable)

        // p = 0.833: mini chrome is visible and hittable, inline chrome is gone.
        let late = model.handle(.gestureMoved(rawDistance: 200), now: 1.048)
        XCTAssertEqual(late.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(late.transitionProgress, 200.0 / 240.0, accuracy: 1e-6)
        XCTAssertGreaterThan(late.chromeOpacities.mini, 0.01)
        XCTAssertTrue(late.hitTesting.isMiniHittable)
        XCTAssertFalse(late.hitTesting.isInlineChromeHittable)

        // The release verdict comes from the model's tracker (fast pull → commit).
        let ended = model.handle(.gestureEnded(now: 1.06), now: 1.06)
        XCTAssertEqual(ended.phase, .settling(.minimize, committed: true))
        XCTAssertEqual(ended.transitionProgress, late.transitionProgress, accuracy: 1e-9)
        XCTAssertEqual(ended.surfaceRect, late.surfaceRect)
        XCTAssertFalse(model.pullGate.isArmed)
        XCTAssertNil(model.tracker)

        let mini = settle(&model)
        XCTAssertEqual(mini.phase, .mini)
        XCTAssertEqual(mini.surfaceRect, miniSurface())
        XCTAssertEqual(mini.chromeOpacities, PlayerChromeOpacities(mini: 1))
    }

    func testPullGateArmsOnRecentTopAndSecondPullConfirms() throws {
        var model = self.model(in: .inline)
        let inlineRect = try XCTUnwrap(model.output().surfaceRect)
        model.topEntryTime = 10.0

        // First deliberate pull right after reaching the top: the tracker
        // commits, the gate arms and the surface bounces back.
        model.handle(.gestureBegan(.minimize, .pull, .pull), now: 10.2)
        model.handle(.gestureMoved(rawDistance: 150), now: 10.216)
        let bounce = model.handle(.gestureEnded(now: 10.23), now: 10.23)
        XCTAssertEqual(bounce.phase, .settling(.minimize, committed: false))
        XCTAssertTrue(model.pullGate.isArmed)
        XCTAssertEqual(model.pullGate.armedUntil, 13.23)

        let backInline = settle(&model)
        XCTAssertEqual(backInline.phase, .inline)
        XCTAssertEqual(backInline.surfaceRect, inlineRect)
        XCTAssertEqual(backInline.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertTrue(model.pullGate.isArmed, "the arm must survive the bounce-back settle")

        // Second pull inside the 3 s arm window confirms and docks to mini.
        let secondStart = model.now + 0.1
        model.handle(.gestureBegan(.minimize, .pull, .pull), now: secondStart)
        model.handle(.gestureMoved(rawDistance: 150), now: secondStart + 0.016)
        let second = model.handle(.gestureEnded(now: secondStart + 0.03), now: secondStart + 0.03)
        XCTAssertEqual(second.phase, .settling(.minimize, committed: true))
        XCTAssertFalse(model.pullGate.isArmed)
        XCTAssertEqual(model.pullGate.armedUntil, nil)

        let mini = settle(&model)
        XCTAssertEqual(mini.phase, .mini)
    }

    func testGesturePullCancelReturnsToInline() throws {
        var model = self.model(in: .inline)
        let origin = try XCTUnwrap(model.output().surfaceRect)

        model.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        let moved = model.handle(.gestureMoved(rawDistance: 80), now: 1.016)
        XCTAssertEqual(moved.transitionProgress, 80.0 / 240.0, accuracy: 1e-6)
        // Released after the 0.12 s velocity window: projected == progress < 0.5.
        let cancel = model.handle(.gestureEnded(now: 1.2), now: 1.2)
        XCTAssertEqual(cancel.phase, .settling(.minimize, committed: false))
        XCTAssertEqual(cancel.transitionProgress, 80.0 / 240.0, accuracy: 1e-6)
        XCTAssertEqual(cancel.surfaceRect, moved.surfaceRect)

        var output = cancel
        var frames = 0
        var sawInlineChromeReturn = false
        while frames < 600 {
            output = model.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.minimize, false) = output.phase else { break }
            assertBounded(output)
            if output.chromeOpacities.inline > 0.05, output.chromeOpacities.inline < 0.95 {
                sawInlineChromeReturn = true
            }
        }
        XCTAssertTrue(sawInlineChromeReturn)
        XCTAssertLessThan(frames, 180)

        let restored = model.output()
        XCTAssertEqual(restored.phase, .inline)
        XCTAssertEqual(restored.surfaceRect, origin)
        XCTAssertEqual(restored.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(restored.shadowWeight, 0)
        XCTAssertTrue(restored.hitTesting.isInlineChromeHittable)
    }

    func testGestureTrackingFollowsOneToOneUnderReduceMotion() throws {
        var model = self.model(in: .inline, reduceMotion: true)
        let origin = try XCTUnwrap(model.output().surfaceRect)
        let mini = miniSurface()

        model.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        // Tracking is never cut: it follows the pointer 1:1.
        let half = model.handle(.gestureMoved(rawDistance: 120), now: 1.016)
        XCTAssertEqual(half.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(half.transitionProgress, 0.5, accuracy: 0.001)
        XCTAssertNotEqual(half.surfaceRect, origin)
        XCTAssertNotEqual(half.surfaceRect, mini)
        XCTAssertEqual(half.surfaceRect, PlayerStageGeometry.interpolate(origin, mini, progress: 0.5))

        let maxed = model.handle(.gestureMoved(rawDistance: 600), now: 1.032)
        XCTAssertEqual(maxed.phase, .tracking(.minimize, .pull))
        XCTAssertEqual(maxed.transitionProgress, 1.08, accuracy: 1e-6)

        // Release commit under Reduce Motion cuts straight to mini.
        let cut = model.handle(.gestureEnded(now: 1.04), now: 1.04)
        XCTAssertEqual(cut.phase, .mini)
        XCTAssertEqual(cut.surfaceRect, mini)
        XCTAssertEqual(cut.chromeOpacities, PlayerChromeOpacities(mini: 1))

        // Restore gesture: 1:1 peek, release awaits the anchor, then cuts inline.
        let restoreBegin = model.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: 2.0)
        XCTAssertEqual(restoreBegin.phase, .tracking(.restore, .miniScroll))
        let peek = model.handle(.gestureMoved(rawDistance: 90), now: 2.016)
        XCTAssertEqual(peek.phase, .tracking(.restore, .miniScroll))
        XCTAssertEqual(peek.transitionProgress, 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(peek.surfaceRect).rect.width, mini.rect.width * 1.03, accuracy: 0.001)
        XCTAssertEqual(peek.shadowWeight, 1)
        XCTAssertTrue(peek.hitTesting.isMiniHittable)

        let release = model.handle(.gestureEnded(now: 2.03), now: 2.03)
        XCTAssertEqual(release.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(release.needsAnchor, .inline)
        let restored = model.handle(.anchorMeasured(origin), now: 2.04)
        XCTAssertEqual(restored.phase, .inline)
        XCTAssertEqual(restored.surfaceRect, origin)

        // A canceled release under Reduce Motion cuts back to inline instantly.
        model.handle(.gestureBegan(.minimize, .pull, .pull), now: 3.0)
        model.handle(.gestureMoved(rawDistance: 100), now: 3.016)
        let cancelled = model.handle(.gestureEnded(now: 3.05), now: 3.05)
        XCTAssertEqual(cancelled.phase, .inline)
        XCTAssertEqual(cancelled.surfaceRect, origin)
    }

    func testReduceMotionCutsProgrammaticMorphs() {
        var model = PlayerPresentationModel(stage: stage, reduceMotion: true)
        XCTAssertEqual(model.handle(.beginMorph(.restore, .navigation), now: 0).phase,
                       .awaitingAnchor(.inline))
        let inline = inlineSurface()
        XCTAssertEqual(model.handle(.anchorMeasured(inline), now: 0.01).phase, .inline)

        let mini = model.handle(.beginMorph(.minimize, .navigation), now: 0.02)
        XCTAssertEqual(mini.phase, .mini)
        XCTAssertEqual(mini.surfaceRect, miniSurface())

        // Restore still waits for its measured anchor, then lands instantly.
        let awaitingRestore = model.handle(.beginMorph(.restore, .programmatic), now: 0.03)
        XCTAssertEqual(awaitingRestore.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaitingRestore.needsAnchor, .inline)
        let restored = model.handle(.anchorMeasured(inline), now: 0.04)
        XCTAssertEqual(restored.phase, .inline)
        XCTAssertEqual(restored.surfaceRect, inline)

        // Fullscreen cuts directly from inline.
        let full = model.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.05)
        XCTAssertEqual(full.phase, .fullscreen)
        XCTAssertEqual(full.surfaceRect, PlayerStageGeometry.fullscreenRect(in: stage))

        // Leaving fullscreen awaits the inline anchor, then lands instantly.
        XCTAssertEqual(model.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.06).phase,
                       .awaitingAnchor(.inline))
        let landed = model.handle(.anchorMeasured(inline), now: 0.07)
        XCTAssertEqual(landed.phase, .inline)
        XCTAssertEqual(landed.surfaceRect, inline)

        // Turning Reduce Motion on mid-flight cuts the running morph to its end.
        var flying = self.model(in: .inline)
        flying.handle(.beginMorph(.minimize, .navigation), now: 0.1)
        flying.advance(by: 0.05)
        XCTAssertEqual(flying.phase, .settling(.minimize, committed: true))
        let cut = flying.handle(.reduceMotionChanged(true), now: 0.16)
        XCTAssertEqual(cut.phase, .mini)
        XCTAssertEqual(cut.surfaceRect, miniSurface())
        XCTAssertTrue(flying.reduceMotion)
    }

    func testAnchorTimeoutFallsBackToProxyGeometry() {
        var model = self.model(in: .mini)
        let mini = miniSurface()

        let awaiting = model.handle(.beginMorph(.restore, .programmatic), now: 0.5)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaiting.needsAnchor, .inline)

        // Just before the 0.25 s deadline the model keeps waiting at the peek.
        let stillWaiting = model.advance(by: 0.20)
        XCTAssertEqual(stillWaiting.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(stillWaiting.surfaceRect, mini)
        XCTAssertEqual(stillWaiting.needsAnchor, .inline)

        // Crossing the deadline starts the restore flight to the fallback rect.
        let timedOut = model.advance(by: 0.06)
        XCTAssertEqual(timedOut.phase, .settling(.restore, committed: true))
        XCTAssertNil(timedOut.needsAnchor)
        let settled = settle(&model)
        let fallback = PlayerStageGeometry.fallbackInlineRect(in: stage)
        XCTAssertEqual(settled.phase, .inline)
        XCTAssertEqual(settled.surfaceRect, fallback)
        XCTAssertEqual(settled.surfaceRect?.corners, .uniform(14))

        // A tick past the deadline resolves through the same fallback path.
        var tickModel = self.model(in: .mini)
        tickModel.handle(.beginMorph(.restore, .programmatic), now: 0)
        let tick = tickModel.advance(by: 0.3)
        XCTAssertEqual(tick.phase, .settling(.restore, committed: true))
        let tickSettled = settle(&tickModel)
        XCTAssertEqual(tickSettled.phase, .inline)
        XCTAssertEqual(tickSettled.surfaceRect, fallback)
    }

    func testClosingMiniShrinksFadesAndHides() {
        var model = self.model(in: .mini)
        let miniRect = miniSurface()

        let closing = model.handle(.beginMorph(.close, .close), now: 1.0)
        XCTAssertEqual(closing.phase, .closing)
        XCTAssertEqual(closing.surfaceRect, miniRect)
        XCTAssertEqual(closing.surfaceOpacity, 1)
        XCTAssertEqual(closing.chromeOpacities, PlayerChromeOpacities(mini: 1))
        XCTAssertEqual(closing.shadowWeight, 1)
        XCTAssertFalse(closing.hitTesting.isMiniHittable)
        XCTAssertFalse(closing.hitTesting.isInlineChromeHittable)

        var output = closing
        var frames = 0
        var sawShrunk = false
        var sawFade = false
        while frames < 600 {
            output = model.advance(by: 1.0 / 60)
            frames += 1
            guard case .closing = output.phase else { break }
            assertBounded(output)
            if let width = output.surfaceRect?.rect.width,
               width < miniRect.rect.width * 0.97, width > miniRect.rect.width * 0.88 {
                sawShrunk = true
            }
            if output.surfaceOpacity > 0.2, output.surfaceOpacity < 0.8 {
                sawFade = true
            }
            XCTAssertEqual(output.shadowWeight, max(0, 1 - output.transitionProgress), accuracy: 0.001)
        }
        XCTAssertTrue(sawShrunk, "close animation shrinks toward the bottom-trailing corner")
        XCTAssertTrue(sawFade, "close animation fades the surface out")
        XCTAssertLessThan(frames, 120)

        let hidden = model.output()
        XCTAssertEqual(hidden.phase, .hidden)
        XCTAssertNil(hidden.surfaceRect)
        XCTAssertEqual(hidden.surfaceOpacity, 0)
        XCTAssertEqual(hidden.chromeOpacities, .zero)
        XCTAssertEqual(hidden.shadowWeight, 0)
        XCTAssertFalse(hidden.hitTesting.isMiniHittable)

        // After hiding, a fresh activation awaits an inline anchor again.
        let reopen = model.handle(.beginMorph(.restore, .navigation), now: model.now + 1)
        XCTAssertEqual(reopen.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(reopen.needsAnchor, .inline)

        // Reduce Motion hides immediately with no closing phase.
        var fast = self.model(in: .mini, reduceMotion: true)
        let fastClose = fast.handle(.beginMorph(.close, .close), now: 1.0)
        XCTAssertEqual(fastClose.phase, .hidden)
        XCTAssertNil(fastClose.surfaceRect)
        XCTAssertEqual(fastClose.surfaceOpacity, 0)
    }

    func testSeededFiftyCycleSequenceStaysLiveWithBoundedProgress() {
        struct LCG {
            var state: UInt64
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state
            }
            mutating func unit() -> Double {
                Double(next() >> 11) / Double(UInt64(1) << 53)
            }
            mutating func range(_ lower: Double, _ upper: Double) -> Double {
                lower + (upper - lower) * unit()
            }
        }

        var rng = LCG(state: 0x5EED_2026)
        var clock = 0.0
        var model = PlayerPresentationModel(stage: stage, anchorTimeout: 0.25)
        model.topEntryTime = nil

        func send(_ event: PlayerPresentationEvent) -> PlayerPresentationOutput {
            let out = model.handle(event, now: clock)
            assertBounded(out)
            return out
        }

        func pump(until predicate: (PlayerPresentationPhase) -> Bool) -> PlayerPresentationOutput {
            var out = model.output()
            assertBounded(out)
            var frames = 0
            while frames < 1500, !predicate(out.phase) {
                let dt = rng.range(1.0 / 120, 1.0 / 30)
                out = model.advance(by: dt)
                clock += dt
                assertBounded(out)
                frames += 1
            }
            XCTAssertTrue(predicate(out.phase),
                          "pump did not reach expected phase; stopped at \(out.phase)")
            return out
        }

        func anchorRect(jitter: Double) -> PlayerSurfaceRect {
            let bounds = CGRect(x: 240, y: 140 + jitter, width: 960, height: 540)
            return PlayerStageGeometry.inlineRect(fitting: bounds, in: stage)
        }

        // Activate inline.
        XCTAssertEqual(send(.beginMorph(.restore, .navigation)).phase, .awaitingAnchor(.inline))
        let initialAnchor = anchorRect(jitter: 0)
        XCTAssertEqual(send(.anchorMeasured(initialAnchor)).phase, .inline)

        var measuredAnchors = 0
        var timeoutFallbacks = 0
        var completedCycles = 0

        for cycle in 0..<50 {
            // 1. inline -> mini, alternating pull gesture and programmatic minimize.
            if cycle % 2 == 0 {
                XCTAssertEqual(send(.gestureBegan(.minimize, .pull, .pull)).phase,
                               .tracking(.minimize, .pull))
                let moved = send(.gestureMoved(rawDistance: CGFloat(rng.range(140, 260))))
                XCTAssertEqual(moved.phase, .tracking(.minimize, .pull))
                // The model's own tracker decides commit/cancel.
                let ended = send(.gestureEnded(now: clock))
                XCTAssertEqual(ended.phase, .settling(.minimize, committed: true))
                XCTAssertEqual(ended.transitionProgress, moved.transitionProgress, accuracy: 1e-9)
            } else {
                XCTAssertEqual(send(.beginMorph(.minimize, .navigation)).phase,
                               .settling(.minimize, committed: true))
            }
            let atMini = pump { $0 == .mini }
            XCTAssertEqual(atMini.surfaceRect, miniSurface())
            XCTAssertEqual(atMini.chromeOpacities, PlayerChromeOpacities(mini: 1))

            // 2. mini -> inline; every 10th cycle lets the anchor deadline fall back.
            XCTAssertEqual(send(.beginMorph(.restore, .navigation)).phase, .awaitingAnchor(.inline))
            let restored: PlayerPresentationOutput
            if cycle % 10 == 9 {
                restored = pump { $0 == .inline }
                timeoutFallbacks += 1
                XCTAssertEqual(restored.surfaceRect, PlayerStageGeometry.fallbackInlineRect(in: stage))
            } else {
                let anchor = anchorRect(jitter: rng.range(-12, 12))
                XCTAssertEqual(send(.anchorMeasured(anchor)).phase, .settling(.restore, committed: true))
                restored = pump { $0 == .inline }
                measuredAnchors += 1
                XCTAssertEqual(restored.surfaceRect, anchor)
            }
            XCTAssertEqual(restored.phase, .inline)
            XCTAssertEqual(restored.chromeOpacities, PlayerChromeOpacities(inline: 1))

            // 3. inline -> fullscreen stage (direct flight from the inline rect).
            XCTAssertEqual(send(.beginMorph(.fullscreen, .fullscreen)).phase,
                           .settling(.fullscreen, committed: true))
            let atFull = pump { $0 == .fullscreen }
            XCTAssertEqual(atFull.surfaceRect, PlayerStageGeometry.fullscreenRect(in: stage))
            XCTAssertEqual(atFull.chromeOpacities, PlayerChromeOpacities(fullscreen: 1))
            XCTAssertEqual(atFull.backdropOpacity, 1)
            XCTAssertEqual(atFull.shadowWeight, 0)

            // 4. fullscreen -> inline; every 15th cycle lets the anchor deadline fall back.
            XCTAssertEqual(send(.beginMorph(.fullscreen, .fullscreen)).phase, .awaitingAnchor(.inline))
            let afterFullscreen: PlayerPresentationOutput
            if cycle % 15 == 14 {
                afterFullscreen = pump { $0 == .inline }
                timeoutFallbacks += 1
                XCTAssertEqual(afterFullscreen.surfaceRect, PlayerStageGeometry.fallbackInlineRect(in: stage))
            } else {
                let anchor = anchorRect(jitter: rng.range(-12, 12))
                XCTAssertEqual(send(.anchorMeasured(anchor)).phase, .settling(.fullscreen, committed: true))
                afterFullscreen = pump { $0 == .inline }
                measuredAnchors += 1
                XCTAssertEqual(afterFullscreen.surfaceRect, anchor)
            }
            XCTAssertEqual(afterFullscreen.phase, .inline)
            XCTAssertEqual(afterFullscreen.chromeOpacities, PlayerChromeOpacities(inline: 1))
            XCTAssertEqual(afterFullscreen.backdropOpacity, 0)
            XCTAssertTrue(afterFullscreen.hitTesting.isInlineChromeHittable)
            XCTAssertFalse(afterFullscreen.hitTesting.isMiniHittable)
            XCTAssertFalse(afterFullscreen.hitTesting.isFullscreenChromeHittable)
            XCTAssertNil(afterFullscreen.needsAnchor)
            completedCycles += 1
        }

        XCTAssertEqual(completedCycles, 50)
        // Restore measured on 45/50 cycles; fullscreen exit measured on 47/50 cycles.
        XCTAssertEqual(measuredAnchors, 45 + 47)
        XCTAssertEqual(timeoutFallbacks, 5 + 3)
        XCTAssertEqual(model.phase, .inline)
        XCTAssertGreaterThan(clock, 50, "each cycle should consume real animation time")
    }

    // MARK: - Round-2 regression tests

    func testAwaitingAnchorOutputMatchesFlightStartForEveryMorph() throws {
        let inlineAnchor = inlineSurface(offset: 12)
        let mini = miniSurface()

        // mini -> inline (programmatic restore: peek amount 0)
        var miniModel = self.model(in: .mini)
        let awaitingRestore = miniModel.handle(.beginMorph(.restore, .programmatic), now: 1)
        XCTAssertEqual(awaitingRestore.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaitingRestore.surfaceRect, mini)
        XCTAssertEqual(awaitingRestore.chromeOpacities, PlayerChromeOpacities(mini: 1))
        let restoreFlight = miniModel.handle(.anchorMeasured(inlineAnchor), now: 1.01)
        XCTAssertEqual(restoreFlight.phase, .settling(.restore, committed: true))
        assertAwaitingContinuity(awaitingRestore, restoreFlight)

        // mini -> inline from a committed restore gesture (peek amount > 0)
        var gestureModel = self.model(in: .mini)
        gestureModel.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: 1)
        let peek = gestureModel.handle(.gestureMoved(rawDistance: 72), now: 1.016) // 72/180 = 0.4
        XCTAssertEqual(peek.transitionProgress, 0.4, accuracy: 1e-6)
        let gestureAwaiting = gestureModel.handle(.gestureEnded(now: 1.03), now: 1.03)
        XCTAssertEqual(gestureAwaiting.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(gestureAwaiting.surfaceRect, peek.surfaceRect, "peek rect held across release")
        XCTAssertNotEqual(gestureAwaiting.surfaceRect, mini)
        let gestureFlight = gestureModel.handle(.anchorMeasured(inlineAnchor), now: 1.04)
        XCTAssertEqual(gestureFlight.phase, .settling(.restore, committed: true))
        assertAwaitingContinuity(gestureAwaiting, gestureFlight)

        // fullscreen -> inline (entered from inline)
        var fullscreenModel = self.model(in: .fullscreen)
        let awaitingFullToInline = fullscreenModel.handle(.beginMorph(.fullscreen, .programmatic), now: 1)
        XCTAssertEqual(awaitingFullToInline.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaitingFullToInline.chromeOpacities, PlayerChromeOpacities(fullscreen: 1))
        XCTAssertEqual(awaitingFullToInline.backdropOpacity, 1)
        XCTAssertTrue(awaitingFullToInline.hitTesting.isFullscreenChromeHittable)
        XCTAssertTrue(awaitingFullToInline.hitTesting.isFullscreenBackdropHittable)
        let fullToInlineFlight = fullscreenModel.handle(.anchorMeasured(inlineAnchor), now: 1.01)
        XCTAssertEqual(fullToInlineFlight.phase, .settling(.fullscreen, committed: true))
        assertAwaitingContinuity(awaitingFullToInline, fullToInlineFlight)
    }

    func testHiddenActivationAnchorTimeoutAttachesInlineAtFallback() {
        let fallback = PlayerStageGeometry.fallbackInlineRect(in: stage)

        var model = PlayerPresentationModel(stage: stage)
        let awaiting = model.handle(.beginMorph(.restore, .navigation), now: 0)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        XCTAssertNil(awaiting.surfaceRect)
        XCTAssertEqual(awaiting.surfaceOpacity, 0)
        // Still waiting just before the deadline.
        XCTAssertEqual(model.advance(by: 0.24).phase, .awaitingAnchor(.inline))
        // Past the deadline the fallback attaches inline directly (no flight).
        let attached = model.advance(by: 0.02)
        XCTAssertEqual(attached.phase, .inline)
        XCTAssertEqual(attached.surfaceRect, fallback)
        XCTAssertEqual(attached.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertNil(attached.needsAnchor)
        XCTAssertTrue(attached.hitTesting.isInlineChromeHittable)

        // The explicit anchorTimeout event takes the same path.
        var eventModel = PlayerPresentationModel(stage: stage)
        eventModel.handle(.beginMorph(.restore, .navigation), now: 0)
        let timedOut = eventModel.handle(.anchorTimeout, now: 0.01)
        XCTAssertEqual(timedOut.phase, .inline)
        XCTAssertEqual(timedOut.surfaceRect, fallback)
        XCTAssertEqual(timedOut.chromeOpacities, PlayerChromeOpacities(inline: 1))
    }

    func testHitTestingFollowsChromeOpacityCurves() {
        // Inline -> mini drag: inline chrome stops being hittable once it fades
        // out, and mini chrome becomes hittable only once it is visible.
        var dragModel = self.model(in: .inline)
        dragModel.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        let early = dragModel.handle(.gestureMoved(rawDistance: 30), now: 1.016) // p = 0.125
        XCTAssertEqual(early.transitionProgress, 0.125, accuracy: 1e-6)
        XCTAssertGreaterThan(early.chromeOpacities.inline, 0.01)
        XCTAssertTrue(early.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(early.hitTesting.isMiniHittable)

        let mid = dragModel.handle(.gestureMoved(rawDistance: 110), now: 1.032) // p ≈ 0.458
        XCTAssertEqual(mid.chromeOpacities.inline, 0, accuracy: 1e-9)
        XCTAssertEqual(mid.chromeOpacities.mini, 0, accuracy: 1e-9)
        XCTAssertFalse(mid.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(mid.hitTesting.isMiniHittable)

        let late = dragModel.handle(.gestureMoved(rawDistance: 450), now: 1.048) // capped p = 1.08
        XCTAssertEqual(late.transitionProgress, 1.08, accuracy: 1e-9)
        XCTAssertEqual(late.chromeOpacities.mini, 1, accuracy: 1e-9)
        XCTAssertEqual(late.chromeOpacities.inline, 0, accuracy: 1e-9)
        XCTAssertTrue(late.hitTesting.isMiniHittable)
        XCTAssertFalse(late.hitTesting.isInlineChromeHittable)

        // Fullscreen exit flight: fullscreen chrome/backdrop stop being hittable
        // once their opacities reach zero, and inline chrome gates on its fade-in.
        var fullModel = self.model(in: .fullscreen)
        let exit = fullModel.handle(.beginMorph(.fullscreen, .programmatic), now: 1.0)
        XCTAssertTrue(exit.hitTesting.isFullscreenChromeHittable)
        XCTAssertTrue(exit.hitTesting.isFullscreenBackdropHittable)
        fullModel.handle(.anchorMeasured(inlineSurface()), now: 1.01)
        var output = fullModel.output()
        var frames = 0
        var sawFullscreenFadedOut = false
        var sawInlineVisibleAgain = false
        while frames < 600 {
            output = fullModel.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.fullscreen, true) = output.phase else { break }
            XCTAssertEqual(output.hitTesting.isFullscreenChromeHittable,
                           output.chromeOpacities.fullscreen > 0.01)
            XCTAssertEqual(output.hitTesting.isFullscreenBackdropHittable,
                           output.backdropOpacity > 0.01)
            XCTAssertEqual(output.hitTesting.isInlineChromeHittable,
                           output.chromeOpacities.inline > 0.01)
            if output.chromeOpacities.fullscreen == 0, output.backdropOpacity == 0 {
                XCTAssertFalse(output.hitTesting.isFullscreenChromeHittable)
                XCTAssertFalse(output.hitTesting.isFullscreenBackdropHittable)
                sawFullscreenFadedOut = true
            }
            if output.chromeOpacities.inline > 0.5, output.hitTesting.isInlineChromeHittable {
                XCTAssertFalse(output.hitTesting.isFullscreenChromeHittable)
                sawInlineVisibleAgain = true
            }
        }
        XCTAssertTrue(sawFullscreenFadedOut, "fullscreen chrome/backdrop should be non-hittable after fading out")
        XCTAssertTrue(sawInlineVisibleAgain, "inline chrome should become hittable once visible")
        XCTAssertEqual(output.phase, .inline)
        XCTAssertTrue(output.hitTesting.isInlineChromeHittable)
        XCTAssertFalse(output.hitTesting.isFullscreenChromeHittable)
    }

    func testMinimumGestureReleaseComesFromModelTrackerWithoutProgressJump() throws {
        let mini = miniSurface()

        // --- Commit path: begin -> moved frames -> ended -> settled mini.
        var commitModel = self.model(in: .inline)
        let inline = try XCTUnwrap(commitModel.output().surfaceRect)
        let begun = commitModel.handle(.gestureBegan(.minimize, .pull, .pull), now: 1.0)
        XCTAssertEqual(begun.phase, .tracking(.minimize, .pull))
        XCTAssertNotNil(commitModel.tracker)

        var last = begun
        var previousProgress = begun.transitionProgress
        for (distance, time) in [(CGFloat(40), 1.016), (90, 1.032), (150, 1.048)] {
            last = commitModel.handle(.gestureMoved(rawDistance: distance), now: time)
            XCTAssertEqual(last.phase, .tracking(.minimize, .pull))
            XCTAssertLessThan(abs(last.transitionProgress - previousProgress), 0.3)
            XCTAssertEqual(last.transitionProgress, Double(distance) / 240.0, accuracy: 1e-6)
            XCTAssertEqual(last.surfaceRect,
                           PlayerStageGeometry.interpolate(inline, mini, progress: last.transitionProgress))
            previousProgress = last.transitionProgress
        }

        // The model's tracker confirms the release; progress and geometry hand off exactly.
        let ended = commitModel.handle(.gestureEnded(now: 1.06), now: 1.06)
        XCTAssertEqual(ended.phase, .settling(.minimize, committed: true))
        XCTAssertEqual(ended.transitionProgress, last.transitionProgress, accuracy: 1e-9)
        XCTAssertEqual(ended.transitionProgress, 0.625, accuracy: 1e-6)
        XCTAssertEqual(ended.surfaceRect, last.surfaceRect)
        XCTAssertEqual(ended.chromeOpacities, last.chromeOpacities)
        XCTAssertEqual(ended.shadowWeight, last.shadowWeight)
        XCTAssertNil(commitModel.tracker)

        var output = ended
        var frames = 0
        while frames < 600 {
            let before = output
            output = commitModel.advance(by: 1.0 / 60)
            frames += 1
            guard case .settling(.minimize, true) = output.phase else { break }
            XCTAssertLessThan(abs(output.transitionProgress - before.transitionProgress), 0.25)
            let width = try XCTUnwrap(output.surfaceRect).rect.width
            let priorWidth = try XCTUnwrap(before.surfaceRect).rect.width
            XCTAssertLessThanOrEqual(width, priorWidth + 0.001, "committed flight must not move backwards")
            XCTAssertGreaterThanOrEqual(width, mini.rect.width - 0.001)
        }
        XCTAssertLessThan(frames, 180)
        XCTAssertEqual(commitModel.phase, .mini)
        XCTAssertEqual(output.surfaceRect, mini)
        XCTAssertEqual(output.chromeOpacities, PlayerChromeOpacities(mini: 1))

        // --- Cancel path: a slow pull released after the velocity window bounces back.
        var cancelModel = self.model(in: .inline)
        let origin = try XCTUnwrap(cancelModel.output().surfaceRect)
        let cancelBegin = cancelModel.handle(.gestureBegan(.minimize, .pull, .pull), now: 2.0)
        XCTAssertEqual(cancelBegin.phase, .tracking(.minimize, .pull))
        let cancelMoved = cancelModel.handle(.gestureMoved(rawDistance: 96), now: 2.016)
        XCTAssertEqual(cancelMoved.transitionProgress, 0.4, accuracy: 1e-6)
        // Stale sample (2.3 - 2.016 > 0.12 s) → zero release velocity, projected 0.4 < 0.5.
        let cancelStart = cancelModel.handle(.gestureEnded(now: 2.3), now: 2.3)
        XCTAssertEqual(cancelStart.phase, .settling(.minimize, committed: false))
        XCTAssertEqual(cancelStart.transitionProgress, cancelMoved.transitionProgress, accuracy: 1e-9)
        XCTAssertEqual(cancelStart.surfaceRect, cancelMoved.surfaceRect)
        XCTAssertEqual(cancelStart.chromeOpacities, cancelMoved.chromeOpacities)
        XCTAssertNil(cancelModel.tracker)

        var cancelOutput = cancelStart
        var cancelFrames = 0
        while cancelFrames < 600 {
            let before = cancelOutput
            cancelOutput = cancelModel.advance(by: 1.0 / 60)
            cancelFrames += 1
            guard case .settling(.minimize, false) = cancelOutput.phase else { break }
            XCTAssertLessThan(abs(cancelOutput.transitionProgress - before.transitionProgress), 0.25)
            let width = try XCTUnwrap(cancelOutput.surfaceRect).rect.width
            let priorWidth = try XCTUnwrap(before.surfaceRect).rect.width
            XCTAssertGreaterThanOrEqual(width, priorWidth - 0.001, "cancel flight must return monotonically")
            XCTAssertLessThanOrEqual(width, origin.rect.width + 0.001)
        }
        XCTAssertLessThan(cancelFrames, 180)
        XCTAssertEqual(cancelModel.phase, .inline)
        XCTAssertEqual(cancelOutput.surfaceRect, origin)
        XCTAssertEqual(cancelOutput.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(cancelOutput.shadowWeight, 0)
        XCTAssertEqual(cancelOutput.hitTesting, PlayerHitTesting(isInlineChromeHittable: true))
    }

    func testRestoreGestureLifecycleThroughModelTracker() throws {
        var model = self.model(in: .mini)
        let mini = miniSurface()
        let origin = inlineSurface(offset: -20)

        let begun = model.handle(.gestureBegan(.restore, .miniScroll, .miniRestore), now: 1.0)
        XCTAssertEqual(begun.phase, .tracking(.restore, .miniScroll))
        var previous = begun
        var last = begun
        for (distance, time) in [(CGFloat(36), 1.016), (72, 1.032), (108, 1.048)] {
            last = model.handle(.gestureMoved(rawDistance: distance), now: time)
            XCTAssertEqual(last.phase, .tracking(.restore, .miniScroll))
            XCTAssertLessThan(abs(last.transitionProgress - previous.transitionProgress), 0.3)
            XCTAssertEqual(last.transitionProgress, Double(distance) / 180.0, accuracy: 1e-6)
            XCTAssertEqual(last.shadowWeight, 1)
            XCTAssertTrue(last.hitTesting.isMiniHittable)
            previous = last
        }
        XCTAssertEqual(last.transitionProgress, 0.6, accuracy: 1e-6)

        // 0.6 >= the 0.35 restore commit threshold; the tracker confirms and the
        // peek rect holds seamlessly while the inline anchor is awaited.
        let awaiting = model.handle(.gestureEnded(now: 1.06), now: 1.06)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        XCTAssertEqual(awaiting.needsAnchor, .inline)
        XCTAssertEqual(awaiting.surfaceRect, last.surfaceRect)
        XCTAssertEqual(awaiting.chromeOpacities, last.chromeOpacities)
        XCTAssertEqual(awaiting.shadowWeight, last.shadowWeight)
        XCTAssertEqual(awaiting.hitTesting, last.hitTesting)
        XCTAssertEqual(awaiting.transitionProgress, 0, "the upcoming flight starts at progress 0")
        XCTAssertEqual(try XCTUnwrap(awaiting.surfaceRect).rect.width, mini.rect.width * 1.036, accuracy: 0.01)
        XCTAssertNil(model.tracker)

        let flight = model.handle(.anchorMeasured(origin), now: 1.07)
        XCTAssertEqual(flight.phase, .settling(.restore, committed: true))
        XCTAssertEqual(flight.transitionProgress, 0)
        XCTAssertEqual(flight.surfaceRect, awaiting.surfaceRect, "flight p=0 matches the awaiting peek")
        XCTAssertEqual(flight.chromeOpacities, awaiting.chromeOpacities)
        XCTAssertEqual(flight.shadowWeight, awaiting.shadowWeight)

        let settled = settle(&model)
        XCTAssertEqual(settled.phase, .inline)
        XCTAssertEqual(settled.surfaceRect, origin)
        XCTAssertEqual(settled.chromeOpacities, PlayerChromeOpacities(inline: 1))
        XCTAssertEqual(settled.shadowWeight, 0)
    }

    // MARK: - Reduce Motion live switching (Step 13)

    func testLiveReduceMotionToggleAppliesToSubsequentTransitions() {
        // Starting with animations on: a steady minimize morphs (settling).
        // Turning Reduce Motion on mid-flight cuts it to the endpoint; a new
        // restore from the docked mini stays live/cut too.
        var model = self.model(in: .inline, reduceMotion: false)
        let origin = inlineSurface()
        model.handle(.beginMorph(.minimize, .navigation), now: 0.1)
        XCTAssertEqual(model.phase, .settling(.minimize, committed: true))
        XCTAssertFalse(model.reduceMotion)

        let cut = model.handle(.reduceMotionChanged(true), now: 0.12)
        XCTAssertTrue(model.reduceMotion)
        XCTAssertEqual(cut.phase, .mini)
        XCTAssertEqual(cut.surfaceRect, miniSurface())

        // A live toggle ON while docked (steady phase) applies to the NEXT
        // transition: a minimize-then-restore cycle on a fresh model where
        // reduce motion was turned on while sitting at mini.
        var docked = self.model(in: .mini, reduceMotion: false)
        let toggled = docked.handle(.reduceMotionChanged(true), now: 0.2)
        XCTAssertEqual(toggled.phase, .mini, "steady phase unchanged by the toggle")
        let awaiting = docked.handle(.beginMorph(.restore, .navigation), now: 0.21)
        XCTAssertEqual(awaiting.phase, .awaitingAnchor(.inline))
        let restored = docked.handle(.anchorMeasured(origin), now: 0.22)
        XCTAssertEqual(restored.phase, .inline, "anchor resolves instantly under Reduce Motion")
        XCTAssertEqual(restored.surfaceRect, origin)

        // Toggling back OFF mid-session: the next transition animates again.
        var animating = self.model(in: .inline, reduceMotion: true)
        animating.handle(.reduceMotionChanged(false), now: 0.3)
        XCTAssertFalse(animating.reduceMotion)
        let slow = animating.handle(.beginMorph(.minimize, .navigation), now: 0.31)
        XCTAssertEqual(slow.phase, .settling(.minimize, committed: true))
        XCTAssertNotEqual(slow.phase, .mini)
    }
}
