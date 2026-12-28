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
    private let overVideo = CGPoint(x: 500, y: 400)
    private let outsideWindow = CGPoint(x: 50, y: 50)

    private func makeInput(
        now: TimeInterval,
        windowFrame: CGRect? = nil,
        videoRect: CGRect? = nil,
        pointer: CGPoint? = nil,
        reduceMotion: Bool = false,
        isArmed: Bool = true,
        isWindowVisible: Bool = true,
        isWindowMiniaturized: Bool = false,
        isWindowFullScreen: Bool = false,
        hasAttachedSheet: Bool = false,
        coveredByForeign: Bool = false
    ) -> DynamicTheaterTickInput {
        DynamicTheaterTickInput(
            now: now,
            windowFrame: windowFrame ?? expanded,
            videoScreenRect: videoRect ?? video,
            pointer: pointer ?? overVideo,
            reduceMotion: reduceMotion,
            isArmed: isArmed,
            isWindowVisible: isWindowVisible,
            isWindowMiniaturized: isWindowMiniaturized,
            isWindowFullScreen: isWindowFullScreen,
            hasAttachedSheet: hasAttachedSheet,
            pointerCoveredByForeignWindow: coveredByForeign
        )
    }

    /// Drives a fresh model through a focused shrink and settle; returns it
    /// in the steady `.shrunk` state with `expandedFrame` remembered.
    private func makeShrunkModel() -> DynamicTheaterWindowModel {
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        let start = model.tick(makeInput(now: 2.0))
        XCTAssertEqual(start.last, .notifyPhase(.shrinking))
        let settle = model.tick(makeInput(now: 2.1, windowFrame: shrunk))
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

    func testPointerOverPageCoversBandsButNotTheVideo() {
        // Full-width 16:9 video flush with the top: only a bottom band exists.
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: 120), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // Pointer over the video or outside the pre-shrink window allows shrink.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerOverPage(
            overVideo, expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerOverPage(
            outsideWindow, expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // Narrower video: top band and side bands are page too.
        let banded = CGRect(x: 200, y: 200, width: 600, height: 300)
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: 650), expandedWindowFrame: expanded, videoScreenRect: banded
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 150, y: 350), expandedWindowFrame: expanded, videoScreenRect: banded
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 1050, y: 350), expandedWindowFrame: expanded, videoScreenRect: banded
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: 350), expandedWindowFrame: expanded, videoScreenRect: banded
        ))
        // Missing video geometry: anything inside the expanded window is page.
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: 120), expandedWindowFrame: expanded, videoScreenRect: .zero
        ))
    }

    func testPointerNearBottomBoundaryToleranceAndContainment() {
        let boundary = video.minY
        XCTAssertEqual(DynamicTheaterGeometry.bottomBoundaryExpansionTolerance, 24)
        XCTAssertTrue(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary - 24), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary + 24), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary - 24.1), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary + 24.1), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // Horizontal containment uses the pre-shrink window.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 50, y: boundary), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertTrue(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: expanded.minX, y: boundary), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // Degenerate video never triggers expansion.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerNearBottomBoundary(
            CGPoint(x: 500, y: boundary), expandedWindowFrame: expanded, videoScreenRect: .zero
        ))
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

    func testPointerCoveredByForeignWindowTable() {
        let onScreen: [DynamicTheaterGeometry.OnScreenWindow] = [
            .init(windowNumber: 42, ownerPID: 100),
            .init(windowNumber: 77, ownerPID: 100),
            .init(windowNumber: 99, ownerPID: 200),
        ]
        // The main window itself never counts as covering.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 42, mainWindowNumber: 42, ownedWindowNumbers: [42],
            ownPID: 100, onScreenWindows: onScreen
        ))
        // Owned windows (PiP, panels) never block.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 77, mainWindowNumber: 42, ownedWindowNumbers: [42, 77],
            ownPID: 100, onScreenWindows: onScreen
        ))
        // Another app's window over the pointer blocks expansion.
        XCTAssertTrue(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 99, mainWindowNumber: 42, ownedWindowNumbers: [42],
            ownPID: 100, onScreenWindows: onScreen
        ))
        // Desktop: nothing under the pointer -> not covered.
        XCTAssertFalse(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 0, mainWindowNumber: 42, ownedWindowNumbers: [42],
            ownPID: 100, onScreenWindows: onScreen
        ))
        // Desktop elements excluded from the list (or a sandbox-restricted
        // empty list) degrade to "not covered".
        XCTAssertFalse(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 500, mainWindowNumber: 42, ownedWindowNumbers: [42],
            ownPID: 100, onScreenWindows: onScreen
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: 500, mainWindowNumber: 42, ownedWindowNumbers: [42],
            ownPID: 100, onScreenWindows: []
        ))
    }

    func testWindowPhaseCollapsedCornerBackingParity() {
        XCTAssertTrue(DynamicTheaterWindowPhase.shrunk.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.shrinking.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.expanding.usesCollapsedCornerBacking)
        XCTAssertFalse(DynamicTheaterWindowPhase.expanded.usesCollapsedCornerBacking)
    }

    func testPointerOverPageEdgeSemantics() {
        let boundary = video.minY
        // Exactly on the video bottom edge belongs to the video (allows shrink).
        XCTAssertFalse(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: boundary), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // Just below it is page.
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: boundary - 0.1), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        // The window's bottom edge point is contained, the top edge is not.
        XCTAssertTrue(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: expanded.minY), expandedWindowFrame: expanded, videoScreenRect: video
        ))
        XCTAssertFalse(DynamicTheaterGeometry.isPointerOverPage(
            CGPoint(x: 500, y: expanded.maxY), expandedWindowFrame: expanded, videoScreenRect: video
        ))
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
        XCTAssertEqual(DynamicTheaterTiming.shrinkDelay, 2.0)
        XCTAssertEqual(DynamicTheaterTiming.frameSettleDeadline, 1.0)
        XCTAssertEqual(DynamicTheaterTiming.minimumShrinkHeight, 80)
    }

    func testReduceMotionCutsFrames() {
        // Amberclad-only: Reduce Motion disables window frame animations.
        XCTAssertTrue(DynamicTheaterTiming.animatesFrames(reduceMotion: false))
        XCTAssertFalse(DynamicTheaterTiming.animatesFrames(reduceMotion: true))
    }

    func testGateRequiresEnabledInlineAndPlayerRouteOnTop() {
        XCTAssertTrue(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: true
        ))
        // Preference defaults off -> disarmed.
        XCTAssertFalse(DynamicTheaterGate.isArmed(
            preferenceEnabled: false, phase: .inline, playerRouteOnTop: true
        ))
        // Route not on top (e.g. docked mini over another page) -> disarmed.
        XCTAssertFalse(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: false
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
                DynamicTheaterGate.isArmed(preferenceEnabled: true, phase: phase, playerRouteOnTop: true),
                "expected disarmed for \(phase)"
            )
        }
    }

    func testGateStaysArmedDuringPiPBecausePiPIsNotAnInput() {
        // OQ2 user decision: the gate ignores PiP entirely — its inputs are
        // only preference, presentation phase and route. There is no PiP
        // parameter to flip; a PiP-active inline session is still inline.
        let pipActive = true
        XCTAssertTrue(DynamicTheaterGate.isArmed(
            preferenceEnabled: true, phase: .inline, playerRouteOnTop: true
        ), "PiP (\(pipActive)) must not disarm Dynamic Theater")
        // And the model itself has no PiP input: a tick with the same inline
        // geometry shrinks identically whether or not a PiP window exists.
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        XCTAssertEqual(
            model.tick(makeInput(now: 2.0)).last,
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

    // MARK: - Model: shrink (4)

    func testModelShrinksAfterTwoSecondDwellAndSettles() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.phase, .expanded)
        // First tick over the video records the dwell start only.
        XCTAssertEqual(model.tick(makeInput(now: 0)), [])
        XCTAssertEqual(model.phase, .expanded)
        XCTAssertEqual(model.tick(makeInput(now: 1.99)), [])
        let started = model.tick(makeInput(now: 2.0))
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
        XCTAssertEqual(model.tick(makeInput(now: 2.05, windowFrame: mid)), [])
        XCTAssertEqual(model.phase, .shrinking)
        // Reaching the target settles to .shrunk.
        let settled = model.tick(makeInput(now: 2.1, windowFrame: shrunk))
        XCTAssertEqual(settled, [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        // Another tick at the target emits nothing further.
        XCTAssertEqual(model.tick(makeInput(now: 2.15, windowFrame: shrunk)), [])
    }

    func testShrinkDwellStartsOutsideTheWindowToo() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0, pointer: outsideWindow)), [])
        XCTAssertEqual(model.tick(makeInput(now: 1.5, pointer: outsideWindow)), [])
        let started = model.tick(makeInput(now: 2.0, pointer: outsideWindow))
        XCTAssertEqual(started.last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.phase, .shrinking)
    }

    func testDwellResetsForEveryPageBand() {
        // Bottom band (below the video).
        var bottom = DynamicTheaterWindowModel()
        _ = bottom.tick(makeInput(now: 0))
        _ = bottom.tick(makeInput(now: 1.0))
        XCTAssertEqual(bottom.tick(makeInput(now: 1.1, pointer: CGPoint(x: 500, y: 120))), [])
        XCTAssertEqual(bottom.tick(makeInput(now: 2.5)), [])
        XCTAssertEqual(bottom.tick(makeInput(now: 4.4)), [])
        XCTAssertEqual(bottom.tick(makeInput(now: 4.5)).last, .notifyPhase(.shrinking))

        // Top band and side band (narrower video inside the window).
        let banded = CGRect(x: 200, y: 200, width: 600, height: 300)
        for pointer in [CGPoint(x: 500, y: 650), CGPoint(x: 150, y: 350)] {
            var model = DynamicTheaterWindowModel()
            XCTAssertEqual(model.tick(makeInput(now: 0, videoRect: banded, pointer: pointer)), [])
            XCTAssertEqual(model.tick(makeInput(now: 5.0, videoRect: banded, pointer: pointer)), [])
            XCTAssertEqual(model.phase, .expanded)
            // Leaving the band to the video starts the dwell from scratch.
            XCTAssertEqual(model.tick(makeInput(now: 6.0, videoRect: banded,
                                                pointer: CGPoint(x: 500, y: 350))), [])
            XCTAssertEqual(model.tick(makeInput(now: 7.9, videoRect: banded,
                                                pointer: CGPoint(x: 500, y: 350))), [])
            XCTAssertEqual(model.tick(makeInput(now: 8.0, videoRect: banded,
                                                pointer: CGPoint(x: 500, y: 350))).last,
                           .notifyPhase(.shrinking))
        }
    }

    func testShrinkGuardRequiresMinimumHeightAndRealReduction() {
        // Video as tall as the window: target height == height - 1 -> no shrink.
        var fullHeight = DynamicTheaterWindowModel()
        let fullVideo = CGRect(x: 100, y: 100, width: 1000, height: 600)
        XCTAssertEqual(fullHeight.tick(makeInput(now: 0, videoRect: fullVideo)), [])
        XCTAssertEqual(fullHeight.tick(makeInput(now: 3.0, videoRect: fullVideo)), [])
        XCTAssertEqual(fullHeight.phase, .expanded)
        XCTAssertTrue(fullHeight.isSuspended == false)

        // Target below the 80 pt minimum: no shrink.
        var tooShort = DynamicTheaterWindowModel()
        let lowVideo = CGRect(x: 100, y: 620, width: 1000, height: 80)
        XCTAssertEqual(tooShort.tick(makeInput(now: 0, videoRect: lowVideo)), [])
        XCTAssertEqual(tooShort.tick(makeInput(now: 3.0, videoRect: lowVideo)), [])
        XCTAssertEqual(tooShort.phase, .expanded)

        // Exactly the minimum target (99 pt > 80) still shrinks.
        var justEnough = DynamicTheaterWindowModel()
        let okVideo = CGRect(x: 100, y: 600, width: 1000, height: 100)
        let okPointer = CGPoint(x: 500, y: 650)
        XCTAssertEqual(justEnough.tick(makeInput(now: 0, videoRect: okVideo,
                                                 pointer: okPointer)), [])
        XCTAssertEqual(
            justEnough.tick(makeInput(now: 2.0, videoRect: okVideo, pointer: okPointer)).last,
            .notifyPhase(.shrinking)
        )
    }

    // MARK: - Model: expand + collapsed pointer behavior (6)

    func testShrunkWindowIgnoresPointerEverywhere() {
        // User decision 2026-12-27: the bottom-edge cursor gate is removed.
        // A collapsed window never re-expands on pointer proximity — not at
        // the boundary band, not over the video, not outside the window, and
        // not after any dwell length.
        var model = makeShrunkModel()
        let boundary = CGPoint(x: 500, y: 137.5)
        let justOutsideBand = CGPoint(x: 500, y: 137.5 - 24.1)
        for (i, point) in [boundary, justOutsideBand, overVideo, outsideWindow].enumerated() {
            XCTAssertEqual(model.tick(makeInput(now: 3.0 + Double(i), windowFrame: shrunk,
                                                pointer: point)), [])
        }
        XCTAssertEqual(model.phase, .shrunk)
        // A long, still rest exactly in the expansion band stays quiet too.
        XCTAssertEqual(model.tick(makeInput(now: 30.0, windowFrame: shrunk,
                                            pointer: boundary)), [])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertTrue(model.isSuspended, "still shrunk with state to restore")
    }

    func testBottomBandRemainsShrinkDeadZoneWhileExpanded() {
        // Anti-thrash dead zone (user-tested behavior, P30 step 3): a pointer
        // resting in the 24 pt band around the video's bottom edge never
        // starts the shrink dwell while expanded; over the video outside the
        // band it does.
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        let boundary = CGPoint(x: 500, y: 137.5)
        XCTAssertEqual(model.tick(makeInput(now: 2.0, pointer: boundary)), [])
        XCTAssertEqual(model.tick(makeInput(now: 6.0, pointer: boundary)), [])
        XCTAssertEqual(model.phase, .expanded)
        // Outside the band the dwell starts and shrinks after 2 s.
        XCTAssertEqual(model.tick(makeInput(now: 8.0, pointer: overVideo)), [])
        let shrink = model.tick(makeInput(now: 10.0, pointer: overVideo))
        XCTAssertEqual(shrink.last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.phase, .shrinking)
    }

    func testForeignWindowCoverageAfterGateRemoval() {
        // Shrunk: coverage is irrelevant — there is no pointer-driven
        // expansion left, covered or not.
        var shrunkModel = makeShrunkModel()
        let boundary = CGPoint(x: 500, y: 137.5)
        XCTAssertEqual(shrunkModel.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                                  pointer: boundary, coveredByForeign: true)), [])
        XCTAssertEqual(shrunkModel.tick(makeInput(now: 5.0, windowFrame: shrunk,
                                                  pointer: boundary)), [])
        XCTAssertEqual(shrunkModel.phase, .shrunk)

        // Expanded: coverage suppresses the dead zone (a covered over-page
        // pointer falls through to the shrink dwell); uncovered it rests in
        // the dead zone. Over-page point: inside the window, above the
        // video, outside the 24 pt band.
        let overPagePoint = CGPoint(x: 500, y: 110)
        var coveredModel = DynamicTheaterWindowModel()
        // Dwell starts at 0 (covered over-page falls through to the dwell);
        // 2 s later the shrink commits.
        XCTAssertEqual(coveredModel.tick(makeInput(now: 0, pointer: overPagePoint,
                                                   coveredByForeign: true)), [])
        XCTAssertEqual(coveredModel.tick(makeInput(now: 1.0, pointer: overPagePoint,
                                                   coveredByForeign: true)), [])
        let coveredShrink = coveredModel.tick(makeInput(now: 2.0, pointer: overPagePoint,
                                                        coveredByForeign: true))
        XCTAssertEqual(coveredShrink.last, .notifyPhase(.shrinking))

        var uncoveredModel = DynamicTheaterWindowModel()
        _ = uncoveredModel.tick(makeInput(now: 0))
        XCTAssertEqual(uncoveredModel.tick(makeInput(now: 2.0, pointer: overPagePoint)), [])
        XCTAssertEqual(uncoveredModel.tick(makeInput(now: 6.0, pointer: overPagePoint)), [])
        XCTAssertEqual(uncoveredModel.phase, .expanded)
    }

    func testCoverageFlagDoesNotBlockShrinkingOverTheVideo() {
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0, coveredByForeign: true))
        let actions = model.tick(makeInput(now: 2.0, coveredByForeign: true))
        XCTAssertEqual(actions.last, .notifyPhase(.shrinking))
    }

    func testVideoNotFullyVisiblePreventsShrinkAndForcesExpand() {
        // Expanded: a scrolled/cropped video never starts a shrink.
        var expandedModel = DynamicTheaterWindowModel()
        let cropped = video.offsetBy(dx: 0, dy: 30)
        XCTAssertEqual(expandedModel.tick(makeInput(now: 0, videoRect: cropped)), [])
        XCTAssertEqual(expandedModel.tick(makeInput(now: 3.0, videoRect: cropped)), [])
        XCTAssertEqual(expandedModel.phase, .expanded)

        // Shrunk: the video no longer fully visible forces an expand.
        var shrunkModel = makeShrunkModel()
        let actions = shrunkModel.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                                 videoRect: cropped, pointer: overVideo))
        XCTAssertEqual(actions, [
            .restoreMinSize,
            .notifyPhase(.expanding),
            .setFrame(expanded, animated: true),
        ])
        XCTAssertEqual(shrunkModel.phase, .expanding)
        // The expand settles normally even if the video stays cropped.
        let settle = shrunkModel.tick(makeInput(now: 3.1, windowFrame: expanded,
                                                videoRect: cropped, pointer: overVideo))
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
        _ = model.tick(makeInput(now: 0))
        XCTAssertEqual(model.tick(makeInput(now: 2.0)).last, .notifyPhase(.shrinking))
        // Animation stuck at an intermediate frame with a horizontal move
        // (the video moves with the window).
        let stuck = CGRect(x: 130, y: 220, width: 1000, height: 480)
        let stuckVideo = video.offsetBy(dx: 30, dy: 0)
        XCTAssertEqual(model.tick(makeInput(now: 2.5, windowFrame: stuck,
                                            videoRect: stuckVideo)), [])
        let snapped = DynamicTheaterWindowRecovery.snapFrame(shrunk, preservingTopOf: stuck)
        XCTAssertEqual(snapped, CGRect(x: 130, y: 138.5, width: 1000, height: 561.5))
        let deadline = model.tick(makeInput(now: 3.0, windowFrame: stuck, videoRect: stuckVideo))
        XCTAssertEqual(deadline, [
            .setFrame(snapped, animated: false),
            .notifyPhase(.shrunk),
        ])
        XCTAssertEqual(model.phase, .shrunk)
        // The snapped frame is remembered as the last observation: a tick at
        // the snapped frame does not report a user move.
        XCTAssertEqual(model.tick(makeInput(now: 3.1, windowFrame: snapped,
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
                                               videoRect: movedVideo, pointer: overVideo))
        XCTAssertEqual(moveActions, [.rememberExpandedFrame(movedExpanded)])
        XCTAssertEqual(model.expandedFrame, movedExpanded)
        XCTAssertEqual(model.shrunkTargetFrame, movedShrunk)
        // Same frame again: no repeated marker write.
        XCTAssertEqual(model.tick(makeInput(now: 3.05, windowFrame: movedShrunk,
                                            videoRect: movedVideo, pointer: overVideo)), [])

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
        _ = model.tick(makeInput(now: 0))
        let moved = expanded.offsetBy(dx: -40, dy: 25)
        let movedVideo = video.offsetBy(dx: -40, dy: 25)
        XCTAssertEqual(model.tick(makeInput(now: 0.1, windowFrame: moved,
                                            videoRect: movedVideo,
                                            pointer: outsideWindow)), [])
        XCTAssertEqual(model.expandedFrame, moved)
        // After the 2 s dwell in the new position the shrink remembers the moved frame.
        XCTAssertEqual(model.tick(makeInput(now: 1.9, windowFrame: moved,
                                            videoRect: movedVideo,
                                            pointer: outsideWindow)), [])
        let actions = model.tick(makeInput(now: 2.0, windowFrame: moved,
                                          videoRect: movedVideo, pointer: outsideWindow))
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
        _ = shrinking.tick(makeInput(now: 0))
        _ = shrinking.tick(makeInput(now: 2.0))
        XCTAssertEqual(shrinking.phase, .shrinking)
        let fromShrink = shrinking.setArmed(false, now: 2.05, windowFrame: shrunk)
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
        _ = model.tick(makeInput(now: 4.0))
        let restart = model.tick(makeInput(now: 6.0))
        XCTAssertEqual(restart.last, .notifyPhase(.shrinking))
        let settle = model.tick(makeInput(now: 6.1, windowFrame: shrunk,
                                          pointer: CGPoint(x: 500, y: 137.5)))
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
        _ = idle.tick(makeInput(now: 0))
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

        // After suppression expires the dwell runs against the restored frame.
        XCTAssertEqual(model.tick(makeInput(now: 7.25, windowFrame: expanded)), [])
        XCTAssertEqual(model.tick(makeInput(now: 9.2, windowFrame: expanded)), [])
        XCTAssertEqual(model.tick(makeInput(now: 9.25, windowFrame: expanded)).last,
                       .notifyPhase(.shrinking))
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

    func testShrinkSettleDoesNotExpandFromBoundaryPointer() {
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        XCTAssertEqual(model.tick(makeInput(now: 2.0)).last, .notifyPhase(.shrinking))
        // Pointer sits at the bottom boundary mid-animation: the model is
        // still awaiting the shrink settle, so there is no intermediate frame
        // write (early `awaitingShrinkSettle` return).
        let mid = CGRect(x: 100, y: 250, width: 1000, height: 450)
        let nearBoundary = CGPoint(x: 500, y: 137.5)
        XCTAssertEqual(
            model.tick(makeInput(now: 2.05, windowFrame: mid, pointer: nearBoundary)),
            []
        )
        XCTAssertEqual(model.phase, .shrinking)
        XCTAssertEqual(model.expandedFrame, expanded)
        // The settle tick only publishes .shrunk — the removed gate no longer
        // turns the boundary pointer into an immediate expand in the same
        // tick, and later boundary rests stay quiet.
        XCTAssertEqual(model.tick(makeInput(now: 2.1, windowFrame: shrunk,
                                            pointer: nearBoundary)),
                       [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertEqual(model.tick(makeInput(now: 6.0, windowFrame: shrunk,
                                            pointer: nearBoundary)), [])
        XCTAssertEqual(model.phase, .shrunk)
        XCTAssertTrue(model.isSuspended, "still shrunk with state to restore")
    }

    // MARK: - Model: Reduce Motion + interruption (3)

    func testReduceMotionCutsShrinkAndExpand() {
        var model = DynamicTheaterWindowModel()
        XCTAssertEqual(model.tick(makeInput(now: 0, reduceMotion: true)), [])
        let shrink = model.tick(makeInput(now: 2.0, reduceMotion: true))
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
        XCTAssertEqual(model.tick(makeInput(now: 2.05, windowFrame: shrunk,
                                            reduceMotion: true)), [])

        let expand = model.tick(makeInput(now: 2.1, windowFrame: shrunk,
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
        _ = model.tick(makeInput(now: 0))
        XCTAssertEqual(model.tick(makeInput(now: 2.0)).last, .notifyPhase(.shrinking))
        // Reduce Motion turns on while shrinking: the in-flight animation
        // still settles by detection; the next transition cuts.
        let settle = model.tick(makeInput(now: 2.1, windowFrame: shrunk, reduceMotion: true))
        XCTAssertEqual(settle, [.notifyPhase(.shrunk)])
        let cut = model.tick(makeInput(now: 2.2, windowFrame: shrunk,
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
        XCTAssertEqual(model.tick(makeInput(now: 3.5, windowFrame: half,
                                            pointer: overVideo)), [])
        XCTAssertEqual(model.phase, .expanding)
        let snapped = DynamicTheaterWindowRecovery.snapFrame(expanded, preservingTopOf: half)
        XCTAssertEqual(snapped, CGRect(x: 100, y: 100, width: 1000, height: 600))
        let deadline = model.tick(makeInput(now: 4.0, windowFrame: half, pointer: overVideo))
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

    // MARK: - Model: pin lifecycle and repeated cycles (2)

    func testPinIsEmittedAtShrinkAndUnpinOnlyWhenExpandedSettles() {
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        let shrink = model.tick(makeInput(now: 2.0))
        let pinIndex = shrink.firstIndex(of: .pinInlineHeight)
        let frameIndex = shrink.firstIndex(of: .setFrame(shrunk, animated: true))
        XCTAssertNotNil(pinIndex)
        XCTAssertNotNil(frameIndex)
        XCTAssertLessThan(pinIndex!, frameIndex!, "pin must precede the window shrink")
        // Mid-shrink and settled shrink never unpin.
        let mid = CGRect(x: 100, y: 200, width: 1000, height: 500)
        XCTAssertEqual(model.tick(makeInput(now: 2.05, windowFrame: mid)), [])
        XCTAssertEqual(model.tick(makeInput(now: 2.1, windowFrame: shrunk)), [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.tick(makeInput(now: 2.2, windowFrame: shrunk, pointer: overVideo)), [])
        // Expand start does not unpin yet (the window is still collapsed).
        let expandStart = model.tick(makeInput(now: 3.0, windowFrame: shrunk,
                                               videoRect: video.offsetBy(dx: 0, dy: 30)))
        XCTAssertFalse(expandStart.contains(.unpinInlineHeight))
        // Unpin is emitted exactly when the expanded frame settles, before notify.
        let settle = model.tick(makeInput(now: 3.05, windowFrame: expanded, pointer: overVideo))
        let unpinIndex = settle.firstIndex(of: .unpinInlineHeight)
        XCTAssertNotNil(unpinIndex)
        XCTAssertEqual(settle.last, .notifyPhase(.expanded))
    }

    func testRepeatedShrinkExpandCyclesKeepModelConsistent() {
        var model = DynamicTheaterWindowModel()
        _ = model.tick(makeInput(now: 0))
        XCTAssertEqual(model.tick(makeInput(now: 2.0)).last, .notifyPhase(.shrinking))
        XCTAssertEqual(model.tick(makeInput(now: 2.1, windowFrame: shrunk)),
                       [.notifyPhase(.shrunk)])
        XCTAssertEqual(model.tick(makeInput(now: 5.0, windowFrame: shrunk,
                                            videoRect: video.offsetBy(dx: 0, dy: 30))),
                       [.restoreMinSize, .notifyPhase(.expanding),
                        .setFrame(expanded, animated: true)])
        XCTAssertEqual(model.tick(makeInput(now: 5.1, windowFrame: expanded)),
                       [.reattachFrameAutosave(save: true), .unpinInlineHeight,
                        .clearRecoveryMarker, .notifyPhase(.expanded)])
        // Second cycle: detached again, marker written again, same target.
        XCTAssertEqual(model.tick(makeInput(now: 5.25, windowFrame: expanded)), [])
        let second = model.tick(makeInput(now: 7.3, windowFrame: expanded))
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
