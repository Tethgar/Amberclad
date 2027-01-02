import CoreGraphics
import XCTest
@testable import PlaybackKit

/// Pure tests for the Phase 5 Step 16 Dynamic Theater core (SwifTube MIT
/// port + Amberclad adaptations: window-level stage, over-page bands, PiP not
/// a gate input, Reduce Motion frame cut, pure window model).
final class DynamicTheaterTests: XCTestCase {
    /// Expanded window (bottom-left origin, AppKit screen coordinates).
    private let expanded = CGRect(x: 100, y: 100, width: 1000, height: 600)
    /// 16:9 video flush with the window top: bottom band below the video.
    private var video: CGRect { CGRect(x: 100, y: 137.5, width: 1000, height: 562.5) }
    private var shrunk: CGRect {
        DynamicTheaterGeometry.shrunkWindowFrame(from: expanded, videoScreenRect: video)
    }

    private func makeInput(
        now: TimeInterval,
        windowFrame: CGRect? = nil,
        videoRect: CGRect? = nil,
        reduceMotion: Bool = false,
        isArmed: Bool = true,
        isWindowVisible: Bool = true,
        isWindowMiniaturized: Bool = false,
        isWindowFullScreen: Bool = false,
        hasAttachedSheet: Bool = false,
        aspectRatioLockEnabled: Bool = false,
        isWindowLiveResize: Bool = false
    ) -> DynamicTheaterTickInput {
        DynamicTheaterTickInput(
            now: now,
            windowFrame: windowFrame ?? expanded,
            videoScreenRect: videoRect ?? video,
            reduceMotion: reduceMotion,
            isArmed: isArmed,
            isWindowVisible: isWindowVisible,
            isWindowMiniaturized: isWindowMiniaturized,
            isWindowFullScreen: isWindowFullScreen,
            hasAttachedSheet: hasAttachedSheet,
            aspectRatioLockEnabled: aspectRatioLockEnabled,
            isWindowLiveResize: isWindowLiveResize
        )
    }

    /// Drives a fresh model through a focused shrink and settle; returns it
    /// in the steady `.shrunk` state with `expandedFrame` remembered.
    private func makeShrunkModel() -> DynamicTheaterWindowModel {
        var model = DynamicTheaterWindowModel()
        let start = model.tick(makeInput(now: 0))
        XCTAssertEqual(start.last, .notifyPhase(.shrinking))
        let settle = model.tick(makeInput(now: 0.05, windowFrame: shrunk))
        XCTAssertEqual(settle, [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        return model
    }

    // MARK: - Geometry (10)

    func testShrunkWindowFrameMovesOnlyBottomToVideoBottomPlusCrop() {
        let target = shrunk
        XCTAssertEqual(DynamicTheaterGeometry.bottomPixelCrop, 1)
        XCTAssertEqual(target.minX, expanded.minX)
        XCTAssertEqual(target.width, expanded.width)
        XCTAssertEqual(target.maxY, expanded.maxY)
        XCTAssertEqual(target.minY, video.minY + DynamicTheaterGeometry.bottomPixelCrop)
        XCTAssertEqual(target, CGRect(x: 100, y: 138.5, width: 1000, height: 561.5))
        XCTAssertNotEqual(target, expanded)
        // Degenerate video geometry keeps the window expanded (no-op).
        XCTAssertEqual(
            DynamicTheaterGeometry.shrunkWindowFrame(from: expanded, videoScreenRect: .zero),
            expanded
        )
        XCTAssertEqual(
            DynamicTheaterGeometry.shrunkWindowFrame(
                from: expanded, videoScreenRect: CGRect(x: 100, y: 200, width: 1, height: 200)
            ),
            expanded
        )
    }

    func testShrunkWindowFrameDegenerateClampsToPositiveHeightKeepingTop() {
        let degenerate = DynamicTheaterGeometry.shrunkWindowFrame(
            from: CGRect(x: 10, y: 10, width: 300, height: 200),
            videoScreenRect: CGRect(x: 10, y: 400, width: 300, height: 100)
        )
        XCTAssertEqual(degenerate, CGRect(x: 10, y: 209, width: 300, height: 1))
    }

    func testVideoFullyVisibleToleranceCropAndScroll() {
        let tolerance = DynamicTheaterGeometry.visibilityTolerance
        XCTAssertEqual(tolerance, 1.5)
        XCTAssertTrue(DynamicTheaterGeometry.isVideoFullyVisible(videoScreenRect: video, in: expanded))
        // The intentional 1 pt bottom crop keeps the collapsed frame valid.
        XCTAssertTrue(DynamicTheaterGeometry.isVideoFullyVisible(videoScreenRect: video, in: shrunk))
        // A genuinely cropped bottom edge is rejected.
        var atCropLimit = expanded
        atCropLimit.origin.y = video.minY + 1.5 + DynamicTheaterGeometry.bottomPixelCrop
        atCropLimit.size.height = expanded.maxY - atCropLimit.origin.y
        XCTAssertTrue(DynamicTheaterGeometry.isVideoFullyVisible(videoScreenRect: video, in: atCropLimit))
        var pastLimit = atCropLimit
        pastLimit.origin.y += 0.1
        pastLimit.size.height = expanded.maxY - pastLimit.origin.y
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(videoScreenRect: video, in: pastLimit))
        // Top, left and right overflow are rejected; a 2 pt tolerance passes.
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: 0, dy: 2), in: expanded
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: 0, dy: 1), in: expanded
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: -2, dy: 0), in: expanded
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: 2, dy: 0), in: expanded
        ))
        // Sliding down 30 pt still fits in the bottom band ...
        XCTAssertTrue(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: 0, dy: -30), in: expanded
        ))
        // ... but sliding past the crop allowance is rejected.
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video.offsetBy(dx: 0, dy: -41), in: expanded
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: .zero, in: expanded
        ))
    }

    func testWindowPhaseCollapsedCornerBackingParity() {
        XCTAssertTrue(DynamicTheaterWindowPhase.shrunk.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.shrinking.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.expanding.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.expanded.usesCollapsedCornerBacking)
    }

    func testShrunkFrameHeightIsAlwaysVideoHeightPlusCrop() {
        // Flush-top video in a taller window: the collapsed height is the
        // video height minus the 1 pt bottom crop.
        XCTAssertEqual(shrunk.height, video.height - DynamicTheaterGeometry.bottomPixelCrop)
        // Height-limited video (narrow window): width and top still preserved.
        let narrow = CGRect(x: 200, y: 50, width: 540, height: 900)
        let narrowVideo = CGRect(x: 200, y: 298.125, width: 540, height: 303.75)
        let target = DynamicTheaterGeometry.shrunkWindowFrame(from: narrow, videoScreenRect: narrowVideo)
        XCTAssertEqual(target, CGRect(x: 200, y: 299.125, width: 540, height: 650.875))
        XCTAssertEqual(target.maxY, narrow.maxY)
        XCTAssertEqual(target.minY, narrowVideo.minY + 1)
    }

    func testShrinkTargetLeavesRoomUnderMinimumWindowHeightGuard() {
        // 16:9 at the 540 pt minimum width: video height 303.75 -> target 304.75.
        let minWindow = CGRect(x: 0, y: 0, width: 540, height: 400)
        let fittedVideo = CGRect(x: 0, y: 20, width: 540, height: 303.75)
        let target = DynamicTheaterGeometry.shrunkWindowFrame(from: minWindow, videoScreenRect: fittedVideo)
        // Bottom = video bottom (20) + 1 pt crop -> height 379.
        XCTAssertEqual(target, CGRect(x: 0, y: 21, width: 540, height: 379))
        XCTAssertGreaterThanOrEqual(target.height, DynamicTheaterTiming.minimumShrinkHeight)
        XCTAssertLessThan(target.height, minWindow.height - 1)
    }

    // MARK: - Timing, gate (6)

    func testTimingConstants() {
        XCTAssertEqual(DynamicTheaterTiming.frameSettleDeadline, 1.0)
        XCTAssertEqual(DynamicTheaterTiming.minimumShrinkHeight, 80)
    }

    func testReduceMotionCutsFrames() {
        // Amberclad-only: Reduce Motion disables window frame animations.
        XCTAssertTrue(DynamicTheaterTiming.animatesFrames(reduceMotion: false))
        XCTAssertFalse(DynamicTheaterTiming.animatesFrames(reduceMotion: true))
    }

    func testGateRequiresEnabledInlineRouteAndStartedPlayback() {
        XCTAssertTrue(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: true, playbackStarted: true
        ))
        // Preference defaults off -> disarmed.
        XCTAssertFalse(DynamicTheaterGate.isArmed(
            preferenceEnabled: false, phase: .inline, playerRouteOnTop: true, playbackStarted: true
        ))
        // Route not on top (e.g. docked mini over another page) -> disarmed.
        XCTAssertFalse(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: false, playbackStarted: true
        ))
        // Loading before the first frame -> disarmed until video starts.
        XCTAssertFalse(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: true, playbackStarted: false
        ))
    }

    func testGateDisarmedForEveryNonInlinePhase() {
        let phases: [PlayerPresentationPhase] = [
            .hidden, .mini, .fullscreen, .closing,
            .tracking(.minimize, .navigation), .tracking(.restore, .pull),
            .settling(.minimize, committed: true), .settling(.restore, committed: false),
            .awaitingAnchor(.inline), .awaitingAnchor(.fullscreen),
        ]
        for phase in phases {
            XCTAssertFalse(
                DynamicTheaterGate.isArmed(preferenceEnabled: true, phase: phase,
                                           playerRouteOnTop: true, playbackStarted: true),
                "expected disarmed for \(phase)"
            )
        }
    }

    func testGateStaysArmedDuringPiPBecausePiPIsNotAnInput() {
        // OQ2 user decision: the gate ignores PiP entirely. There is no PiP
        // parameter to flip; a PiP-active inline session is still inline.
        let pipActive = true
        XCTAssertTrue(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: true, playbackStarted: true
        ), "PiP (\(pipActive)) must not disarm Dynamic Theater")
        // And the model itself has no PiP input: a tick with the same inline
        // geometry shrinks immediately whether or not a PiP window exists.
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(
            model.tick(makeInput(now: 0)).last,
            .notifyPhase(.shrinking)
        )
    }

    func testPreferenceDefaultIsOff() {
        XCTAssertFalse(PlayerPreferences.defaults.dynamicTheaterEnabled)
        XCTAssertFalse(PlayerPreferences().dynamicTheaterEnabled)
    }

    // MARK: - Recovery (8)

    func testRecoveryKeyConstants() {
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.pendingExpandedFrameKey,
            "amberclad.dynamicTheater.pendingExpandedFrame"
        )
        XCTAssertEqual(DynamicTheaterWindowRecovery.mainWindowAutosaveName, "main")
    }

    func testRecoveryEncodeDecodeRoundTrip() {
        let frame = CGRect(x: 12.5, y: -40, width: 786, height: 800.25)
        let encoded = DynamicTheaterWindowRecovery.encode(frame)
        XCTAssertNotNil(encoded)
        XCTAssertEqual(encoded?["x"], 12.5)
        XCTAssertEqual(encoded?["y"], -40)
        XCTAssertEqual(encoded?["width"], 786)
        XCTAssertEqual(encoded?["height"], 800.25)
        let decoded = DynamicTheaterWindowRecovery.decode(encoded)
        XCTAssertEqual(decoded, frame)
        // NSNumber (as UserDefaults returns it) decodes identically.
        let plistValues: [String: Any] = [
            "x": NSNumber(value: 12.5), "y": NSNumber(value: -40),
            "width": NSNumber(value: 786), "height": NSNumber(value: 800.25),
        ]
        XCTAssertEqual(DynamicTheaterWindowRecovery.decode(plistValues), frame)
    }

    func testRecoveryRejectsInvalidFramesAndPayloads() {
        XCTAssertNil(DynamicTheaterWindowRecovery.encode(CGRect(x: 0, y: 0, width: 0, height: 400)))
        XCTAssertNil(DynamicTheaterWindowRecovery.encode(CGRect(x: 0, y: 0, width: 400, height: 1)))
        XCTAssertNil(DynamicTheaterWindowRecovery.encode(CGRect(
            x: CGFloat.nan, y: 0, width: 400, height: 400
        )))
        XCTAssertNil(DynamicTheaterWindowRecovery.encode(CGRect(
            x: 0, y: 0, width: CGFloat.infinity, height: 400
        )))
        XCTAssertNil(DynamicTheaterWindowRecovery.decode(nil))
        XCTAssertNil(DynamicTheaterWindowRecovery.decode([:]))
        XCTAssertNil(DynamicTheaterWindowRecovery.decode(["x": 0, "y": 0, "width": 0, "height": 400]))
        XCTAssertNil(DynamicTheaterWindowRecovery.decode([
            "x": 0, "y": 0, "width": 400, "height": 400, "extra": 1,
        ].filter { $0.key != "width" }))
        XCTAssertNil(DynamicTheaterWindowRecovery.decode([
            "x": "not a number", "y": 0, "width": 400, "height": 400,
        ]))
        XCTAssertFalse(DynamicTheaterWindowRecovery.isValid(.zero))
        XCTAssertTrue(DynamicTheaterWindowRecovery.isValid(CGRect(x: 0, y: 0, width: 2, height: 2)))
    }

    func testRecoveryAdjustedFrameClampsOntoVisibleScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let offscreen = CGRect(x: 1400, y: 500, width: 786, height: 800)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(offscreen, visibleFrames: [screen]),
            CGRect(x: 654, y: 100, width: 786, height: 800)
        )
        // A frame larger than the screen shrinks to the screen size.
        let huge = CGRect(x: 100, y: 100, width: 3000, height: 2000)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(huge, visibleFrames: [screen]),
            screen
        )
        // On-screen frames pass through untouched.
        let onScreen = CGRect(x: 200, y: 150, width: 800, height: 500)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(onScreen, visibleFrames: [screen]),
            onScreen
        )
        // Invalid saved frame -> nil.
        XCTAssertNil(DynamicTheaterWindowRecovery.adjustedFrame(
            CGRect(x: 0, y: 0, width: 0, height: 400), visibleFrames: [screen]
        ))
        // No usable screens -> saved frame unchanged.
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(offscreen, visibleFrames: []),
            offscreen
        )
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(offscreen, visibleFrames: [.zero]),
            offscreen
        )
    }

    func testRecoveryAdjustedFrameFallsBackToNearestConnectedScreen() {
        let left = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        // Remembered on a disconnected display left of the left screen.
        let nearLeft = CGRect(x: -800, y: 0, width: 700, height: 400)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(nearLeft, visibleFrames: [right, left]),
            CGRect(x: 0, y: 0, width: 700, height: 400)
        )
        // Remembered on a disconnected display right of the right screen.
        let nearRight = CGRect(x: 3500, y: 200, width: 700, height: 400)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(nearRight, visibleFrames: [left, right]),
            CGRect(x: 2660, y: 200, width: 700, height: 400)
        )
        // Largest overlap wins when the saved frame spans two screens.
        let spanning = CGRect(x: 1200, y: 100, width: 800, height: 400)
        // The right screen holds the larger overlap, so the frame is clamped
        // onto it (its left edge snaps to the shared boundary).
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.adjustedFrame(spanning, visibleFrames: [left, right]),
            CGRect(x: 1440, y: 100, width: 800, height: 400)
        )
    }

    func testRecoverySnapFramePreservesTopAndHorizontalOrigin() {
        let target = CGRect(x: 100, y: 138.5, width: 1000, height: 561.5)
        let current = CGRect(x: 140, y: 250, width: 1000, height: 450)
        let snapped = DynamicTheaterWindowRecovery.snapFrame(target, preservingTopOf: current)
        XCTAssertEqual(snapped, CGRect(x: 140, y: 138.5, width: 1000, height: 561.5))
        XCTAssertEqual(snapped.maxY, current.maxY)
        XCTAssertEqual(snapped.minX, current.minX)
        XCTAssertEqual(snapped.size, target.size)
    }

    func testRecoveryIsNearTolerance() {
        let target = CGRect(x: 100, y: 138.5, width: 1000, height: 561.5)
        XCTAssertTrue(DynamicTheaterWindowRecovery.isNear(target, target))
        XCTAssertTrue(DynamicTheaterWindowRecovery.isNear(
            target.offsetBy(dx: 1.5, dy: -1.5), target
        ))
        XCTAssertTrue(DynamicTheaterWindowRecovery.isNear(
            CGRect(x: 100, y: 139.5, width: 1000, height: 562.5), target
        ))
        XCTAssertFalse(DynamicTheaterWindowRecovery.isNear(
            target.offsetBy(dx: 1.6, dy: 0), target
        ))
        XCTAssertFalse(DynamicTheaterWindowRecovery.isNear(
            CGRect(x: 100, y: 138.5, width: 1000, height: 559.9), target
        ))
    }

    func testRecoveryLaunchDecisionCases() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let saved = CGRect(x: 100, y: 100, width: 1000, height: 600)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: nil, windowFrame: saved, visibleScreens: screens
            ),
            .none
        )
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: CGRect(x: 0, y: 0, width: 0, height: 600),
                windowFrame: saved, visibleScreens: screens
            ),
            .clearInvalid
        )
        // Window already at the remembered frame: no move.
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: saved, windowFrame: saved, visibleScreens: screens
            ),
            .apply(frame: saved, needsMove: false)
        )
        // Sub-half-point differences do not trigger a move.
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: saved, windowFrame: saved.offsetBy(dx: 0.3, dy: -0.2),
                visibleScreens: screens
            ),
            .apply(frame: saved, needsMove: false)
        )
        // A collapsed/launch frame is repaired to the remembered frame.
        let collapsed = CGRect(x: 100, y: 400, width: 1000, height: 300)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: saved, windowFrame: collapsed, visibleScreens: screens
            ),
            .apply(frame: saved, needsMove: true)
        )
        // Remembered frame clamped onto a connected screen.
        let offscreen = CGRect(x: 1600, y: 500, width: 786, height: 400)
        XCTAssertEqual(
            DynamicTheaterWindowRecovery.launchDecision(
                saved: offscreen, windowFrame: offscreen.offsetBy(dx: -1600, dy: 0),
                visibleScreens: screens
            ),
            .apply(frame: CGRect(x: 654, y: 500, width: 786, height: 400), needsMove: true)
        )
    }

    // MARK: - Model: shrink (3)

    func testModelShrinksImmediatelyAndSettles() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.phase, .expanded)
        // First armed tick with a fully visible video shrinks immediately:
        // no dwell timer and no pointer/cursor condition.
        let started = model.tick(makeInput(now: 0))
        XCTAssertEqual(started, [
            .rememberExpandedFrame(expanded),
            .detachFrameAutosave,
            .lowerMinSizeIfNeeded(targetHeight: 561.5),
            .pinInlineHeight,
            .setFrame(shrunk, animated: true),
            .notifyPhase(.shrinking),
        ])
        XCTAssertEqual(model.phase, .shrinking)
        XCTAssertEqual(model.expandedFrame, expanded)
        XCTAssertEqual(model.shrunkTargetFrame, shrunk)
        XCTAssertTrue(model.isSuspended)
        // Mid-animation tick: not settled yet, no actions.
        let mid = CGRect(x: 100, y: 200, width: 1000, height: 500)
        XCTAssertEqual(model.tick(makeInput(now: 0.05, windowFrame: mid)), [])
        XCTAssertEqual(model.phase, .shrinking)
        // Reaching the target settles to .shrunk.
        let settled = model.tick(makeInput(now: 0.1, windowFrame: shrunk))
        XCTAssertEqual(settled, [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        // Another tick at the target emits nothing further.
        XCTAssertEqual(model.tick(makeInput(now: 0.15, windowFrame: shrunk)), [])
    }

    func testShrinkGuardRequiresMinimumHeightAndRealReduction() {
        // Video as tall as the window: target height == height - 1 -> no shrink.
        var fullHeight = DynamicTheaterWindowModel()
        let fullVideo = CGRect(x: 100, y: 100, width: 1000, height: 600)
        XCTAssertEqual(fullHeight.tick(makeInput(now: 0, videoRect: fullVideo)), [])
        XCTAssertEqual(fullHeight.phase, .expanded)
        XCTAssertTrue(fullHeight.isSuspended == false)

        // Target below the 80 pt minimum: no shrink.
        var tooShort = DynamicTheaterWindowModel()
        let lowVideo = CGRect(x: 100, y: 620, width: 1000, height: 80)
        XCTAssertEqual(tooShort.tick(makeInput(now: 0, videoRect: lowVideo)), [])
        XCTAssertEqual(tooShort.phase, .expanded)

        // Exactly the minimum target (99 pt > 80) shrinks immediately.
        var justEnough = DynamicTheaterWindowModel()
        let okVideo = CGRect(x: 100, y: 600, width: 1000, height: 100)
        XCTAssertEqual(
            justEnough.tick(makeInput(now: 0, videoRect: okVideo)).last,
            .notifyPhase(.shrinking)
        )
    }

    // MARK: - Model: expand + idle collapsed behavior (3)

    func testShrunkWindowStaysQuietAcrossTicks() {
        // A collapsed window needs no pointer input at all: later ticks at the
        // shrunk frame never re-expand or emit actions.
        var model = makeShrunkModel()
        for i in 0..<4 {
            XCTAssertEqual(model.tick(makeInput(now: 3.0 + Double(i), windowFrame: shrunk)), [])
        }
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.tick(makeInput(now: 30.0, windowFrame: shrunk)), [])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertTrue(model.isSuspended, "still shrunk with state to restore")
    }

    func testVideoNotFullyVisiblePreventsShrinkAndForcesExpand() {
        // Expanded: a scrolled/cropped video never starts a shrink.
        var expandedModel = DynamicTheaterWindowModel()
        let cropped = video.offsetBy(dx: 0, dy: 30)
        XCTAssertEqual(expandedModel.tick(makeInput(now: 0, videoRect: cropped)), [])
        XCTAssertEqual(expandedModel.phase, .expanded)

        // Shrunk: the video no longer fully visible forces an expand.
        var shrunkModel = makeShrunkModel()
        let actions = shrunkModel.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                                 videoRect: cropped))
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .notifyPhase(.expanding),
            .setFrame(expanded, animated: true),
        ])
        XCTAssertEqual(shrunkModel.phase, .expanding)
        // The expand settles normally even if the video stays cropped.
        let settle = shrunkModel.tick(makeInput(now: 3.1, windowFrame: expanded,
                                                videoRect: cropped))
        XCTAssertEqual(settle.last, .notifyPhase(.expanded))
        XCTAssertEqual(shrunkModel.phase, .expanded)
    }

    func testMissingVideoRectRestoresShrunkWindow() {
        var model = makeShrunkModel()
        let restore = model.tick(makeInput(now: 3.0, windowFrame: shrunk, videoRect: .zero))
        XCTAssertEqual(restore, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
    }

    // MARK: - Model: settle, moves, lifecycle (10)

    func testShrinkSettleDeadlineSnapsPreservingTopAndUserMove() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0)).last, .notifyPhase(.shrinking))
        // Animation stuck at an intermediate frame with a horizontal move
        // (the video moves with the window).
        let stuck = CGRect(x: 130, y: 220, width: 1000, height: 480)
        let stuckVideo = video.offsetBy(dx: 30, dy: 0)
        XCTAssertEqual(model.tick(makeInput(now: 0.5, windowFrame: stuck,
                                            videoRect: stuckVideo)), [])
        let snapped = DynamicTheaterWindowRecovery.snapFrame(shrunk, preservingTopOf: stuck)
        XCTAssertEqual(snapped, CGRect(x: 130, y: 138.5, width: 1000, height: 561.5))
        let deadline = model.tick(makeInput(now: 1.0, windowFrame: stuck, videoRect: stuckVideo))
        XCTAssertEqual(deadline, [
            .setFrame(snapped, animated: false),
            .notifyPhase(.shrunk),
        ])
        XCTAssertEqual(model.phase, .shrunk)
        // The snapped frame is remembered as the last observation: a tick at
        // the snapped frame does not report a user move.
        XCTAssertEqual(model.tick(makeInput(now: 1.1, windowFrame: snapped,
                                            videoRect: stuckVideo)), [])
    }

    func testUserMoveWhileShrunkOffsetsExpandedFrameAndMarker() {
        var model = makeShrunkModel()
        // User drags the collapsed window: top edge up 20, right 30. The
        // video screen rect moves with the window (computed from it each tick).
        let movedShrunk = shrunk.offsetBy(dx: 30, dy: 20)
        let movedExpanded = expanded.offsetBy(dx: 30, dy: 20)
        let movedVideo = video.offsetBy(dx: 30, dy: 20)
        let moveActions = model.tick(makeInput(now: 3.0, windowFrame: movedShrunk,
                                               videoRect: movedVideo))
        XCTAssertEqual(moveActions, [.rememberExpandedFrame(movedExpanded)])
        XCTAssertEqual(model.expandedFrame, movedExpanded)
        XCTAssertEqual(model.shrunkTargetFrame, movedShrunk)
        // Same frame again: no repeated marker write.
        XCTAssertEqual(model.tick(makeInput(now: 3.05, windowFrame: movedShrunk,
                                            videoRect: movedVideo)), [])

        // Expanding targets the moved expanded frame (via the video-visibility
        // guard: a cropped video forces the expand).
        let expandActions = model.tick(makeInput(
            now: 3.1, windowFrame: movedShrunk,
            videoRect: movedVideo.offsetBy(dx: 0, dy: 30)
        ))
        XCTAssertEqual(expandActions, [
            .restoreMinSize,
            .notifyPhase(.expanding),
            .setFrame(movedExpanded, animated: true),
        ])
        let settle = model.tick(makeInput(
            now: 3.2, windowFrame: movedExpanded, videoRect: movedVideo
        ))
        XCTAssertEqual(settle.last, .notifyPhase(.expanded))
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertEqual(model.expandedFrame, movedExpanded)
    }

    func testExpandedMoveUpdatesRememberedFrameWithoutWrites() {
        var model = DynamicTheaterWindowModel()
        let moved = expanded.offsetBy(dx: -40, dy: 25)
        let movedVideo = video.offsetBy(dx: -40, dy: 25)
        // Cropped relative to the moved window so the immediate shrink guard
        // keeps the model expanded while it tracks the new frame.
        let croppedVideo = movedVideo.offsetBy(dx: 0, dy: 30)
        XCTAssertEqual(model.tick(makeInput(now: 0, windowFrame: moved,
                                            videoRect: croppedVideo)), [])
        XCTAssertEqual(model.expandedFrame, moved)
        // The next eligible tick shrinks around the moved frame.
        let actions = model.tick(makeInput(now: 0.1, windowFrame: moved,
                                          videoRect: movedVideo))
        XCTAssertEqual(actions.first, .rememberExpandedFrame(moved))
        XCTAssertEqual(model.phase, .shrinking)
    }

    func testSetArmedFalseRestoresNonAnimatedAndClearsState() {
        var model = makeShrunkModel()
        let actions = model.setArmed(false, now: 3.0, windowFrame: shrunk)
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertFalse(model.isSuspended)
        XCTAssertNil(model.expandedFrame)
        XCTAssertNil(model.shrunkTargetFrame)
        // Already expanded: disarm is completely inert.
        XCTAssertEqual(model.setArmed(false, now: 3.1, windowFrame: expanded), [])
        XCTAssertEqual(model.setArmed(false, now: 3.2), [])
        // Re-arming is inert too.
        XCTAssertEqual(model.setArmed(true, now: 3.3), [])
    }

    func testSetArmedFalseDuringAnimationsRestoresNonAnimated() {
        // Mid-shrink.
        var shrinking = DynamicTheaterWindowModel()
        XCTAssertEqual(shrinking.tick(makeInput(now: 0)).last, .notifyPhase(.shrinking))
        XCTAssertEqual(shrinking.phase, .shrinking)
        let fromShrink = shrinking.setArmed(false, now: 0.05, windowFrame: shrunk)
        XCTAssertEqual(fromShrink, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(shrinking.phase, .expanded)

        // Mid-expand.
        var expanding = makeShrunkModel()
        _ = expanding.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                     videoRect: video.offsetBy(dx: 0, dy: 30)))
        XCTAssertEqual(expanding.phase, .expanding)
        let fromExpand = expanding.setArmed(false, now: 3.05, windowFrame: shrunk)
        XCTAssertEqual(fromExpand, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(expanding.phase, .expanded)
        XCTAssertFalse(expanding.isSuspended)
    }

    func testDisarmedTickRestoresSuspendedWindow() {
        var model = makeShrunkModel()
        let actions = model.tick(makeInput(now: 3.0, windowFrame: shrunk, isArmed: false))
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
        // Disarmed while expanded: inert.
        XCTAssertEqual(model.tick(makeInput(now: 3.1, isArmed: false)), [])
    }

    func testWindowWillCloseRestoresButKeepsRecoveryMarker() {
        var model = makeShrunkModel()
        let actions = model.windowWillClose(now: 3.0, windowFrame: shrunk)
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .notifyPhase(.expanded),
        ])
        XCTAssertFalse(actions.contains(.clearRecoveryMarker))
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertFalse(model.isSuspended)
    }

    func testAppWillTerminateRestoresAndKeepsMarkerEvenAfterwards() {
        var model = makeShrunkModel()
        let actions = model.appWillTerminate(now: 3.0, windowFrame: shrunk)
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .notifyPhase(.expanded),
        ])
        XCTAssertFalse(actions.contains(.clearRecoveryMarker))
        XCTAssertEqual(model.phase, .expanded)
        // Terminating flag sticks: later paths never clear the marker.
        let restart = model.tick(makeInput(now: 4.0))
        XCTAssertEqual(restart.last, .notifyPhase(.shrinking))
        let settle = model.tick(makeInput(now: 4.1, windowFrame: shrunk))
        XCTAssertFalse(settle.contains(.clearRecoveryMarker))
    }

    func testMiniaturizeAndSheetSuspendAndRestore() {
        // Attached sheet (Playback Info) while shrunk.
        var sheetModel = makeShrunkModel()
        let sheetActions = sheetModel.tick(makeInput(
            now: 3.0, windowFrame: shrunk, hasAttachedSheet: true
        ))
        XCTAssertEqual(sheetActions, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(sheetModel.phase, .expanded)

        // Miniaturize / hidden window.
        var miniModel = makeShrunkModel()
        let miniActions = miniModel.windowWillMiniaturize(now: 3.0, windowFrame: shrunk)
        XCTAssertEqual(miniActions.last, .notifyPhase(.expanded))
        XCTAssertTrue(miniActions.contains(.clearRecoveryMarker))
        XCTAssertEqual(miniModel.phase, .expanded)

        var hiddenModel = makeShrunkModel()
        let hiddenActions = hiddenModel.tick(makeInput(
            now: 3.0, windowFrame: shrunk, isWindowVisible: false
        ))
        XCTAssertEqual(hiddenActions.last, .notifyPhase(.expanded))
        XCTAssertEqual(hiddenModel.phase, .expanded)

        var fullScreenModel = makeShrunkModel()
        let fsActions = fullScreenModel.tick(makeInput(
            now: 3.0, windowFrame: shrunk, isWindowFullScreen: true
        ))
        XCTAssertEqual(fsActions.last, .notifyPhase(.expanded))
        XCTAssertEqual(fullScreenModel.phase, .expanded)

        // When nothing is suspended these paths are no-ops.
        var idle = DynamicTheaterWindowModel()
        XCTAssertEqual(idle.tick(makeInput(now: 0.1, hasAttachedSheet: true)), [])
        XCTAssertEqual(idle.windowWillMiniaturize(now: 0.2, windowFrame: expanded), [])
        XCTAssertEqual(idle.windowWillClose(now: 0.3, windowFrame: expanded), [])
        XCTAssertEqual(idle.phase, .expanded)
    }

    func testFullScreenEntryCapturesAndRestoresPreShrinkFrame() {
        var model = makeShrunkModel()
        let enter = model.windowWillEnterFullScreen(now: 5.0, windowFrame: shrunk)
        XCTAssertEqual(enter, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.pendingFullScreenRestoreFrame, expanded)
        XCTAssertEqual(model.phase, .expanded)

        // Suppressed for 1.5 s: ticks neither shrink nor act.
        XCTAssertEqual(model.tick(makeInput(now: 5.5, windowFrame: expanded)), [])
        XCTAssertEqual(model.tick(makeInput(now: 6.4, windowFrame: expanded)), [])
        XCTAssertEqual(model.phase, .expanded)

        // Exit full screen with AppKit having restored a collapsed frame.
        let collapsed = CGRect(x: 100, y: 400, width: 1000, height: 300)
        let exit = model.windowDidExitFullScreen(now: 7.0, windowFrame: collapsed)
        XCTAssertEqual(exit, [
            .setFrame(expanded, animated: false),
            .clearRecoveryMarker,
        ])
        XCTAssertNil(model.pendingFullScreenRestoreFrame)
        XCTAssertEqual(model.expandedFrame, expanded)
        XCTAssertEqual(model.phase, .expanded)
        // A second exit without a pending frame does nothing.
        XCTAssertEqual(model.windowDidExitFullScreen(now: 7.1, windowFrame: collapsed), [])

        // After suppression expires the next eligible tick shrinks immediately.
        let restart = model.tick(makeInput(now: 7.25, windowFrame: expanded))
        XCTAssertEqual(restart.last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.phase, .shrinking)
    }

    func testFullScreenExitRaceKeepsCollapsedWindowShrunk() {
        // User bug report 2027-01-02: AppKit clears the window's full-screen
        // style mask BEFORE posting the exit notification, so the immediate-
        // shrink tick can collapse the window first. The exit handler must
        // consume the pending pre-full-screen frame without re-applying it,
        // or the window strands expanded while the model stays `.shrunk`.
        var model = makeShrunkModel()
        _ = model.windowWillEnterFullScreen(now: 5.0, windowFrame: shrunk)
        XCTAssertEqual(model.pendingFullScreenRestoreFrame, expanded)
        XCTAssertNil(model.expandedFrame, "entry restore clears the remembered frame")

        // The exit beats the notification: the window is windowed again and
        // the tick re-shrinks. AppKit may hand the tick a transitional frame
        // that is not the true pre-full-screen frame; the raced shrink then
        // remembers that frame instead.
        let raceFrame = CGRect(x: 100, y: 80, width: 1000, height: 620)
        let shrink = model.tick(makeInput(now: 8.0, windowFrame: raceFrame))
        XCTAssertEqual(shrink.first, .rememberExpandedFrame(raceFrame),
                       "the raced shrink remembers whatever frame AppKit left")
        XCTAssertEqual(shrink.last, .notifyPhase(.shrinking))
        let settle = model.tick(makeInput(now: 8.1, windowFrame: shrunk))
        XCTAssertEqual(settle, [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)

        // The exit notification arrives after the collapse settled.
        let exit = model.windowDidExitFullScreen(now: 8.5, windowFrame: shrunk)
        XCTAssertEqual(exit, [.rememberExpandedFrame(expanded)],
                       "race exit must not re-apply the expanded frame")
        XCTAssertNil(model.pendingFullScreenRestoreFrame)
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.expandedFrame, expanded,
                       "the authoritative pending frame wins over the raced memory")
        XCTAssertEqual(model.shrunkTargetFrame, shrunk)

        // The collapsed window is stable: later ticks neither expand nor
        // re-shrink.
        XCTAssertEqual(model.tick(makeInput(now: 8.6, windowFrame: shrunk)), [])
        XCTAssertEqual(model.phase, .shrunk)
    }

    func testFullScreenExitRaceDuringShrinkAnimation() {
        // The exit notification can also arrive while the raced shrink is
        // still animating; the pending frame must win without disturbing
        // the in-flight animation.
        var model = makeShrunkModel()
        _ = model.windowWillEnterFullScreen(now: 5.0, windowFrame: shrunk)
        let raceFrame = CGRect(x: 100, y: 80, width: 1000, height: 620)
        let shrink = model.tick(makeInput(now: 8.0, windowFrame: raceFrame))
        XCTAssertEqual(shrink.last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.phase, .shrinking)

        let exit = model.windowDidExitFullScreen(now: 8.05, windowFrame: raceFrame)
        XCTAssertEqual(exit, [.rememberExpandedFrame(expanded)])
        XCTAssertEqual(model.expandedFrame, expanded,
                       "pending frame corrects the mid-animation memory")
        XCTAssertEqual(model.phase, .shrinking, "the animation continues")

        let settle = model.tick(makeInput(now: 8.1, windowFrame: shrunk))
        XCTAssertEqual(settle, [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.shrunkTargetFrame, shrunk)
        XCTAssertEqual(model.tick(makeInput(now: 8.2, windowFrame: shrunk)), [])
    }

    func testSettledShrunkWindowReassertsTargetOnUntrackedExpansion() {
        // Self-heal for the same bug class: any untracked frame write behind
        // the model's back (an AppKit restore, a future path) that grows the
        // settled-shrunk window taller than its target must be corrected
        // instead of stranding a black band below the video.
        var model = makeShrunkModel()
        // Same top edge and width, taller than the target — exactly the
        // geometry of a re-applied pre-full-screen frame. The tick folds
        // nothing (no horizontal move/resize) and re-asserts the target.
        let healed = model.tick(makeInput(now: 3.0, windowFrame: expanded))
        XCTAssertEqual(healed, [.setFrame(shrunk, animated: false)])
        XCTAssertEqual(model.phase, .shrunk)

        // Once the window is back at the target, ticks are inert again and
        // the expand target is untouched.
        XCTAssertEqual(model.tick(makeInput(now: 3.1, windowFrame: shrunk)), [])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.expandedFrame, expanded)
    }

    func testLiveHeightResizeIsAdoptedNotRevertedBySelfHeal() {
        // Verifier Major (2027-01-02): an unlocked height-only resize of the
        // collapsed window is user-owned and must survive the drag. A
        // bottom-edge drag is the one height change `trackWindowChange`
        // cannot fold (no dx/dy/widthDelta), so the live-resize branch
        // adopts it into the shrink target; the self-heal must never revert
        // it once the drag settles.
        var model = makeShrunkModel()
        // Bottom-edge drag down: same top edge, taller.
        let dragged = CGRect(x: 100, y: 88.5, width: 1000, height: 611.5)
        let live = model.tick(makeInput(
            now: 3.0, windowFrame: dragged, isWindowLiveResize: true
        ))
        XCTAssertEqual(live, [])
        XCTAssertEqual(model.shrunkTargetFrame, dragged,
                       "the user's frame becomes the shrink target during the drag")
        // The post-drag grace keeps the flag on, then the flag clears.
        let grace = model.tick(makeInput(
            now: 3.2, windowFrame: dragged, isWindowLiveResize: true
        ))
        XCTAssertEqual(grace, [])
        let settled = model.tick(makeInput(now: 3.5, windowFrame: dragged))
        XCTAssertEqual(settled, [], "the self-heal must not revert a user resize")
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.shrunkTargetFrame, dragged)
        XCTAssertEqual(model.expandedFrame, expanded,
                       "the expanded frame height is never altered by height resizes")
    }

    // MARK: - Model: between-tick moves and settle-after-shrink (3)

    func testDisarmWithMovedShrunkWindowFoldsMoveIntoRestore() {
        var model = makeShrunkModel()
        // User drags the collapsed window between the last tick and disarm.
        let movedShrunk = shrunk.offsetBy(dx: 30, dy: 20)
        let movedExpanded = expanded.offsetBy(dx: 30, dy: 20)
        let actions = model.setArmed(false, now: 3.0, windowFrame: movedShrunk)
        XCTAssertEqual(actions, [
            .rememberExpandedFrame(movedExpanded),
            .restoreMinSize,
            .setFrame(movedExpanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertFalse(model.isSuspended)
        XCTAssertNil(model.expandedFrame)
    }

    func testSuspensionTicksFoldBetweenTickMoveIntoRestore() {
        let movedShrunk = shrunk.offsetBy(dx: -25, dy: 15)
        let movedExpanded = expanded.offsetBy(dx: -25, dy: 15)
        let expected: [DynamicTheaterAction] = [
            .rememberExpandedFrame(movedExpanded),
            .restoreMinSize,
            .setFrame(movedExpanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ]
        // Attached sheet (Playback Info) arrives after a drag.
        var sheetModel = makeShrunkModel()
        XCTAssertEqual(
            sheetModel.tick(makeInput(now: 3.0, windowFrame: movedShrunk, hasAttachedSheet: true)),
            expected
        )
        XCTAssertEqual(sheetModel.phase, .expanded)
        XCTAssertNil(sheetModel.expandedFrame)
        // Missing video geometry arrives after a drag.
        var noVideoModel = makeShrunkModel()
        XCTAssertEqual(
            noVideoModel.tick(makeInput(now: 3.0, windowFrame: movedShrunk, videoRect: .zero)),
            expected
        )
        XCTAssertEqual(noVideoModel.phase, .expanded)
        // Hidden window arrives after a drag.
        var hiddenModel = makeShrunkModel()
        XCTAssertEqual(
            hiddenModel.tick(makeInput(now: 3.0, windowFrame: movedShrunk,
                                       isWindowVisible: false)),
            expected
        )
        XCTAssertEqual(hiddenModel.phase, .expanded)
    }

    func testShrinkSettleMidAnimationIgnoresTicks() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0)).last, .notifyPhase(.shrinking))
        // Mid-animation: the model is still awaiting the shrink settle, so
        // there is no intermediate frame write (early return).
        let mid = CGRect(x: 100, y: 250, width: 1000, height: 450)
        XCTAssertEqual(model.tick(makeInput(now: 0.05, windowFrame: mid)), [])
        XCTAssertEqual(model.phase, .shrinking)
        XCTAssertEqual(model.expandedFrame, expanded)
        // The settle tick only publishes .shrunk; later ticks stay quiet.
        XCTAssertEqual(model.tick(makeInput(now: 0.1, windowFrame: shrunk)),
                       [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.tick(makeInput(now: 6.0, windowFrame: shrunk)), [])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertTrue(model.isSuspended, "still shrunk with state to restore")
    }

    // MARK: - Model: Reduce Motion + interruption (3)

    func testReduceMotionCutsShrinkAndExpand() {
        var model = DynamicTheaterWindowModel()
        let shrink = model.tick(makeInput(now: 0, reduceMotion: true))
        XCTAssertEqual(shrink, [
            .rememberExpandedFrame(expanded),
            .detachFrameAutosave,
            .lowerMinSizeIfNeeded(targetHeight: 561.5),
            .pinInlineHeight,
            .setFrame(shrunk, animated: false),
            .notifyPhase(.shrunk),
        ])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertFalse(shrink.contains(.notifyPhase(.shrinking)))
        // No settle step follows: the next tick at the shrunk frame is quiet.
        XCTAssertEqual(model.tick(makeInput(now: 0.05, windowFrame: shrunk,
                                            reduceMotion: true)), [])

        let expand = model.tick(makeInput(now: 0.1, windowFrame: shrunk,
                                          videoRect: video.offsetBy(dx: 0, dy: 30),
                                          reduceMotion: true))
        XCTAssertEqual(expand, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertFalse(expand.contains(.notifyPhase(.expanding)))
    }

    func testReduceMotionToggleMidAnimationLetsInFlightAnimationFinish() {
        // Shrink started with Reduce Motion off (animated).
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0)).last, .notifyPhase(.shrinking))
        // Reduce Motion turns on while shrinking: the in-flight animation
        // still settles by detection; the next transition cuts.
        let settle = model.tick(makeInput(now: 0.05, windowFrame: shrunk, reduceMotion: true))
        XCTAssertEqual(settle, [.notifyPhase(.shrunk)])
        let cut = model.tick(makeInput(now: 0.1, windowFrame: shrunk,
                                       videoRect: video.offsetBy(dx: 0, dy: 30),
                                       reduceMotion: true))
        XCTAssertEqual(cut, [
            .restoreMinSize,
            .setFrame(expanded, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
    }

    func testInterruptedExpandAnimationSnapsAtDeadline() {
        var model = makeShrunkModel()
        _ = model.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                 videoRect: video.offsetBy(dx: 0, dy: 30)))
        XCTAssertEqual(model.phase, .expanding)
        let half = CGRect(x: 100, y: 180, width: 1000, height: 520)
        XCTAssertEqual(model.tick(makeInput(now: 3.5, windowFrame: half)), [])
        XCTAssertEqual(model.phase, .expanding)
        let snapped = DynamicTheaterWindowRecovery.snapFrame(expanded, preservingTopOf: half)
        XCTAssertEqual(snapped, CGRect(x: 100, y: 100, width: 1000, height: 600))
        let deadline = model.tick(makeInput(now: 4.0, windowFrame: half))
        XCTAssertEqual(deadline, [
            .setFrame(snapped, animated: false),
            .reattachFrameAutosave(save: true),
            .unpinInlineHeight,
            .clearRecoveryMarker,
            .notifyPhase(.expanded),
        ])
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertEqual(model.expandedFrame, snapped)
    }

    // MARK: - Aspect ratio lock (pure)

    func testAspectLockPolicyRequiresShrunkPhaseArmedAndToggleOn() {
        XCTAssertTrue(DynamicTheaterAspectLock.isActive(
            phase: .shrunk, gateArmed: true, lockEnabled: true
        ))
        for phase in [DynamicTheaterWindowPhase.expanded, .shrinking, .expanding] {
            XCTAssertFalse(DynamicTheaterAspectLock.isActive(
                phase: phase, gateArmed: true, lockEnabled: true
            ))
        }
        XCTAssertFalse(DynamicTheaterAspectLock.isActive(
            phase: .shrunk, gateArmed: false, lockEnabled: true
        ))
        XCTAssertFalse(DynamicTheaterAspectLock.isActive(
            phase: .shrunk, gateArmed: true, lockEnabled: false
        ))
    }

    func testAspectRatioFromVideoRectAndGuards() {
        XCTAssertEqual(
            DynamicTheaterAspectLock.aspectRatio(videoScreenRect: video)!,
            1000.0 / 562.5,
            accuracy: 0.0001
        )
        XCTAssertNil(DynamicTheaterAspectLock.aspectRatio(videoScreenRect: .zero))
        XCTAssertNil(DynamicTheaterAspectLock.aspectRatio(
            videoScreenRect: CGRect(x: 0, y: 0, width: 1, height: 500)
        ))
        XCTAssertNil(DynamicTheaterAspectLock.aspectRatio(
            videoScreenRect: CGRect(x: 0, y: 0, width: 5000, height: 100)
        ))
        XCTAssertNil(DynamicTheaterAspectLock.aspectRatio(
            videoScreenRect: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 100)
        ))
    }

    func testNormalizedFramePreservesWidthTopAndExactAspect() {
        let aspect = 16.0 / 9.0
        let normalized = DynamicTheaterAspectLock.normalizedFrame(
            CGRect(x: 100, y: 100, width: 800, height: 600),
            aspectRatio: aspect
        )
        XCTAssertEqual(normalized.minX, 100)
        XCTAssertEqual(normalized.width, 800)
        XCTAssertEqual(normalized.height, 450, accuracy: 0.001)
        XCTAssertEqual(normalized.maxY, 700, accuracy: 0.001)
        // Minimum height grows the width instead of distorting the ratio.
        let grown = DynamicTheaterAspectLock.normalizedFrame(
            CGRect(x: 10, y: 20, width: 200, height: 100),
            aspectRatio: aspect,
            minimumHeight: 450
        )
        XCTAssertEqual(grown.height, 450, accuracy: 0.001)
        XCTAssertEqual(grown.width, 800, accuracy: 0.001)
        XCTAssertEqual(grown.minX, 10)
        XCTAssertEqual(grown.maxY, 120, accuracy: 0.001)
        // Invalid ratio is a no-op.
        let original = CGRect(x: 1, y: 2, width: 100, height: 50)
        XCTAssertEqual(
            DynamicTheaterAspectLock.normalizedFrame(original, aspectRatio: 0),
            original
        )
    }

    func testShrunkWindowFrameLockedUsesExactAspectNoCrop() {
        let locked = DynamicTheaterGeometry.shrunkWindowFrame(
            from: expanded, videoScreenRect: video, bottomCrop: 0
        )
        XCTAssertEqual(locked, CGRect(x: 100, y: 137.5, width: 1000, height: 562.5))
        XCTAssertEqual(locked.minY, video.minY)
        XCTAssertEqual(locked.width / locked.height, video.width / video.height, accuracy: 0.0001)
        // Default keeps the legacy 1 pt bottom crop.
        XCTAssertEqual(shrunk.minY, video.minY + DynamicTheaterGeometry.bottomPixelCrop)
    }

    func testModelShrinksToExactVideoHeightWhenAspectLockEnabled() {
        var model = DynamicTheaterWindowModel()
        let started = model.tick(makeInput(now: 0, aspectRatioLockEnabled: true))
        let exact = CGRect(x: 100, y: 137.5, width: 1000, height: 562.5)
        XCTAssertEqual(started, [
            .rememberExpandedFrame(expanded),
            .detachFrameAutosave,
            .lowerMinSizeIfNeeded(targetHeight: 562.5),
            .pinInlineHeight,
            .setFrame(exact, animated: true),
            .notifyPhase(.shrinking),
        ])
        XCTAssertEqual(model.tick(makeInput(
            now: 0.05, windowFrame: exact, aspectRatioLockEnabled: true
        )), [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
    }

    // MARK: - Resize tracking while shrunk

    func testUserResizeWhileShrunkFoldsWidthIntoExpandedTargetPreservingHeight() {
        // Right-edge drag inward: left edge and top stay fixed.
        var model = makeShrunkModel()
        let rightInward = CGRect(x: 100, y: 250, width: 800, height: 450)
        let rightVideo = CGRect(x: 100, y: 250, width: 800, height: 450)
        XCTAssertEqual(model.tick(makeInput(
            now: 3.0, windowFrame: rightInward, videoRect: rightVideo
        )), [.rememberExpandedFrame(CGRect(x: 100, y: 100, width: 800, height: 600))])
        XCTAssertEqual(model.expandedFrame, CGRect(x: 100, y: 100, width: 800, height: 600))
        XCTAssertEqual(model.shrunkTargetFrame, rightInward)

        // Right-edge drag inward with AppKit's vertical centering: the top
        // edge shifts but that is a resize, not a move — expanded y stays.
        var centeredModel = makeShrunkModel()
        let centered = CGRect(x: 100, y: 194.25, width: 800, height: 450)
        let centeredVideo = CGRect(x: 100, y: 194.25, width: 800, height: 450)
        XCTAssertEqual(centeredModel.tick(makeInput(
            now: 3.0, windowFrame: centered, videoRect: centeredVideo
        )), [.rememberExpandedFrame(CGRect(x: 100, y: 100, width: 800, height: 600))])
        XCTAssertEqual(centeredModel.expandedFrame, CGRect(x: 100, y: 100, width: 800, height: 600))

        // Left-edge drag inward: right edge stays fixed.
        var leftModel = makeShrunkModel()
        let leftInward = CGRect(x: 300, y: 250, width: 800, height: 450)
        let leftVideo = CGRect(x: 300, y: 250, width: 800, height: 450)
        XCTAssertEqual(leftModel.tick(makeInput(
            now: 3.0, windowFrame: leftInward, videoRect: leftVideo
        )), [.rememberExpandedFrame(CGRect(x: 300, y: 100, width: 800, height: 600))])
        XCTAssertEqual(leftModel.expandedFrame, CGRect(x: 300, y: 100, width: 800, height: 600))

        // Bottom-edge drag wider: width changes symmetrically, top fixed.
        var centerModel = makeShrunkModel()
        let bottomWider = CGRect(x: 0, y: 25, width: 1200, height: 675)
        let bottomVideo = CGRect(x: 0, y: 25, width: 1200, height: 675)
        XCTAssertEqual(centerModel.tick(makeInput(
            now: 3.0, windowFrame: bottomWider, videoRect: bottomVideo
        )), [.rememberExpandedFrame(CGRect(x: 0, y: 100, width: 1200, height: 600))])
        XCTAssertEqual(centerModel.expandedFrame, CGRect(x: 0, y: 100, width: 1200, height: 600))

        // Height-only normalization (same width/top) changes nothing.
        var heightOnly = makeShrunkModel()
        let normalized = CGRect(x: 100, y: 137.5, width: 1000, height: 562.5)
        XCTAssertEqual(heightOnly.tick(makeInput(
            now: 3.0, windowFrame: normalized, videoRect: normalized
        )), [])
        XCTAssertEqual(heightOnly.expandedFrame, expanded)
    }

    func testLiveResizeSuppressesVisibilityExpandUntilSettled() {
        var model = makeShrunkModel()
        // Transitional surface measurement outside the window mid-drag must
        // not trigger the restore while live resize is active.
        let shiftedVideo = video.offsetBy(dx: 0, dy: 40)
        XCTAssertEqual(model.tick(makeInput(
            now: 3.0, windowFrame: shrunk, videoRect: shiftedVideo,
            isWindowLiveResize: true
        )), [])
        XCTAssertEqual(model.phase, .shrunk)
        // Once the resize settles (grace elapsed), the same crop restores.
        let restored = model.tick(makeInput(
            now: 3.2, windowFrame: shrunk, videoRect: shiftedVideo,
            isWindowLiveResize: false
        ))
        XCTAssertEqual(restored, [
            .restoreMinSize,
            .notifyPhase(.expanding),
            .setFrame(expanded, animated: true),
        ])
    }

    // MARK: - Model: pin lifecycle and repeated cycles (2)

    func testPinIsEmittedAtShrinkAndUnpinOnlyWhenExpandedSettles() {
        var model = DynamicTheaterWindowModel()
        let shrink = model.tick(makeInput(now: 0))
        let pinIndex = shrink.firstIndex(of: .pinInlineHeight)
        let frameIndex = shrink.firstIndex(of: .setFrame(shrunk, animated: true))
        XCTAssertNotNil(pinIndex)
        XCTAssertNotNil(frameIndex)
        XCTAssertLessThan(pinIndex!, frameIndex!, "pin must precede the window shrink")
        // Mid-shrink and settled shrink never unpin.
        let mid = CGRect(x: 100, y: 200, width: 1000, height: 500)
        XCTAssertEqual(model.tick(makeInput(now: 0.05, windowFrame: mid)), [])
        XCTAssertEqual(model.tick(makeInput(now: 0.1, windowFrame: shrunk)), [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.tick(makeInput(now: 0.2, windowFrame: shrunk)), [])
        // Expand start does not unpin yet (the window is still collapsed).
        let expandStart = model.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                               videoRect: video.offsetBy(dx: 0, dy: 30)))
        XCTAssertFalse(expandStart.contains(.unpinInlineHeight))
        // Unpin is emitted exactly when the expanded frame settles, before notify.
        let settle = model.tick(makeInput(now: 3.05, windowFrame: expanded))
        let unpinIndex = settle.firstIndex(of: .unpinInlineHeight)
        XCTAssertNotNil(unpinIndex)
        XCTAssertEqual(settle.last, .notifyPhase(.expanded))
    }

    func testRepeatedShrinkExpandCyclesKeepModelConsistent() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0)).last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.tick(makeInput(now: 0.05, windowFrame: shrunk)),
                       [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.tick(makeInput(now: 5.0, windowFrame: shrunk,
                                            videoRect: video.offsetBy(dx: 0, dy: 30))),
                       [.restoreMinSize, .notifyPhase(.expanding),
                        .setFrame(expanded, animated: true)])
        XCTAssertEqual(model.tick(makeInput(now: 5.05, windowFrame: expanded)),
                       [.reattachFrameAutosave(save: true), .unpinInlineHeight,
                        .clearRecoveryMarker, .notifyPhase(.expanded)])
        // Second cycle: immediately detaches again, writes the marker, same target.
        let second = model.tick(makeInput(now: 5.1, windowFrame: expanded))
        XCTAssertEqual(second, [
            .rememberExpandedFrame(expanded),
            .detachFrameAutosave,
            .lowerMinSizeIfNeeded(targetHeight: 561.5),
            .pinInlineHeight,
            .setFrame(shrunk, animated: true),
            .notifyPhase(.shrinking),
        ])
    }
}
