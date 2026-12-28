import CoreGraphics
import Foundation

// Dynamic Theater — pure window-choreography core (Phase 5 Step 16, P1 optional).
//
// Ported from SwifTube's `DynamicTheaterGeometry`, `DynamicTheaterTiming`,
// `DynamicTheaterWindowPhase` and `DynamicTheaterWindowRecovery`
// (Copyright (c) 2026 Avaneesh Inamdar, MIT License), plus the tick/phase
// state machine that SwifTube keeps inside its app-only
// `DynamicTheaterWindowMonitor.Coordinator` (`InputMonitors.swift`), reduced
// to UI-free values so every dwell/settle/move/recovery decision is unit
// tested here.
//
// Adaptation notes (Amberclad window-level stage, Phase 5 Option B):
// - A shrink is a window frame change only. The engine surface
//   (`AetherPlayerView`) is never touched, re-bound or reloaded.
// - "Over page" = pointer inside the pre-shrink window AND outside the video
//   viewport (top bar band, bottom chrome/band, side bands). SwifTube's page
//   area lies below the video only; Amberclad's player route has no detail
//   area below the video (Q13) and the inline hero is top-anchored with a
//   black band below (user decision 2026-12-27).
// - PiP is NOT a gate input (user decision OQ2, SwifTube parity): the window
//   stays shrunk while the video plays in the PiP window (there is no
//   pointer-driven re-expansion anymore — see the gate-removal note below).
// - Reduce Motion cuts window frame animations (`DynamicTheaterTiming.animatesFrames`):
//   shrink/expand use `animate: false` and settle synchronously. SwifTube
//   always animates.
// - `usesCollapsedCornerBacking` is kept for parity only: Amberclad's inline
//   page behind the video is already pure black (no backing view needed).
// - The 0.05 s expand lead-in SwifTube uses to drop its backing view is
//   dropped here (no backing to remove): `.expanding` is followed immediately
//   by the frame change.

/// Which window edge state Dynamic Theater is in.
public enum DynamicTheaterWindowPhase: Sendable, Equatable {
    case expanded
    case shrinking
    case shrunk
    case expanding

    /// Collapsed windows need backing behind the video's rounded bottom
    /// corners in SwifTube. Parity only — no visual work in Amberclad.
    public var usesCollapsedCornerBacking: Bool { self == .shrunk }
}

/// Pure screen-space geometry (AppKit bottom-left origin, as `NSEvent.mouseLocation`
/// and `NSWindow.frame` use).
public enum DynamicTheaterGeometry {
    /// Extra distance the collapsed window bottom extends into the video so
    /// the window border crops the bottom pixel instead of sitting exactly on
    /// the video edge (avoids an antialiasing/alignment seam).
    public static let bottomPixelCrop: CGFloat = 1

    /// Vertical distance from the collapsed window/video bottom edge that
    /// defines the anti-thrash shrink dead zone while expanded (a pointer
    /// resting there never starts the shrink dwell) and gates the
    /// foreign-window coverage check. It is no longer an expansion trigger:
    /// the bottom-edge expansion gate was removed (user decision 2026-12-27).
    public static let bottomBoundaryExpansionTolerance: CGFloat = 24

    /// Frame-alignment tolerance for visibility and settle checks.
    public static let visibilityTolerance: CGFloat = 1.5

    /// One on-screen window entry (from `CGWindowListCopyWindowInfo`).
    public struct OnScreenWindow: Sendable, Equatable {
        public let windowNumber: Int
        public let ownerPID: Int32

        public init(windowNumber: Int, ownerPID: Int32) {
            self.windowNumber = windowNumber
            self.ownerPID = ownerPID
        }
    }

    /// Same width, horizontal position and top edge as the expanded frame,
    /// with the bottom moved just past the video viewport's bottom edge by
    /// one pixel. The video's own layout is untouched; only the window border
    /// crops that bottom pixel.
    public static func shrunkWindowFrame(from expandedFrame: CGRect,
                                         videoScreenRect: CGRect) -> CGRect {
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else { return expandedFrame }
        let croppedBottom = videoScreenRect.minY + bottomPixelCrop
        let targetHeight = min(expandedFrame.height,
                               max(1, expandedFrame.maxY - croppedBottom))
        return CGRect(
            x: expandedFrame.minX,
            y: expandedFrame.maxY - targetHeight,
            width: expandedFrame.width,
            height: targetHeight
        )
    }

    /// Amberclad adaptation (user decision OQ3): the pointer counts as over
    /// the page anywhere inside the pre-shrink window that is NOT over the
    /// video viewport — top bar band, bottom chrome/band and side bands.
    /// That keeps an expanded window open while the pointer is on chrome;
    /// pointer over the video or outside the window allows shrinking.
    public static func isPointerOverPage(_ point: CGPoint,
                                         expandedWindowFrame: CGRect,
                                         videoScreenRect: CGRect) -> Bool {
        guard expandedWindowFrame.contains(point) else { return false }
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else {
            return true
        }
        return !videoScreenRect.contains(point)
    }

    /// The 24 pt band around the video viewport bottom, which is also the
    /// collapsed window's bottom boundary. Used for the expanded-state
    /// shrink dead zone (anti-thrash) and the foreign-window coverage gate;
    /// the collapsed window no longer expands from pointer proximity
    /// (user decision 2026-12-27). The pre-shrunken frame is used for
    /// horizontal containment because the page area below the shrunk window
    /// is outside its current frame.
    public static func isPointerNearBottomBoundary(
        _ point: CGPoint,
        expandedWindowFrame: CGRect,
        videoScreenRect: CGRect,
        tolerance: CGFloat = bottomBoundaryExpansionTolerance
    ) -> Bool {
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else { return false }
        guard expandedWindowFrame.contains(point) else { return false }
        return abs(point.y - videoScreenRect.minY) <= max(0, tolerance)
    }

    /// Dynamic Theater must not shrink when layout has already cropped part
    /// of the video viewport; only shrink around a fully visible video rect.
    public static func isVideoFullyVisible(videoScreenRect: CGRect,
                                           in windowFrame: CGRect,
                                           tolerance: CGFloat = visibilityTolerance) -> Bool {
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else { return false }
        // The collapsed window intentionally crops the video bottom by
        // bottomPixelCrop, so allow that plus the alignment tolerance there.
        return videoScreenRect.minX >= windowFrame.minX - tolerance
            && videoScreenRect.maxX <= windowFrame.maxX + tolerance
            && videoScreenRect.minY >= windowFrame.minY - tolerance - bottomPixelCrop
            && videoScreenRect.maxY <= windowFrame.maxY + tolerance
    }

    /// A shrunk window sits above the page region, so the pointer there hits
    /// the desktop or whatever window is behind/covering it. Treat the page
    /// as hoverable unless the topmost window at the pointer is a foreign
    /// application window: desktop/background elements are excluded from the
    /// on-screen list, and a foreign window covering the over-page bands or
    /// the bottom boundary suppresses the expanded-state shrink dead zone
    /// (the covered pointer falls through to the shrink dwell). While the
    /// window is collapsed the flag is irrelevant — there is no pointer-driven
    /// expansion left (gate removed, user decision 2026-12-27).
    public static func isPointerCoveredByForeignWindow(topWindowNumber: Int,
                                                        mainWindowNumber: Int,
                                                        ownedWindowNumbers: Set<Int>,
                                                        ownPID: Int32,
                                                        onScreenWindows: [OnScreenWindow]) -> Bool {
        guard topWindowNumber > 0 else { return false }
        if topWindowNumber == mainWindowNumber || ownedWindowNumbers.contains(topWindowNumber) {
            return false
        }
        guard let hit = onScreenWindows.first(where: { $0.windowNumber == topWindowNumber }) else {
            return false
        }
        return hit.ownerPID != ownPID
    }
}

/// Timing constants and Reduce Motion policy.
public enum DynamicTheaterTiming {
    /// Keep the expanded window in place for two seconds after the pointer
    /// leaves the page/video before shrinking again.
    public static let shrinkDelay: TimeInterval = 2.0

    /// Snapshot the window at the shrink target if an AppKit frame animation
    /// has not settled within this deadline (interrupted animation).
    public static let frameSettleDeadline: TimeInterval = 1.0

    /// Never shrink below this window height (a window smaller than this is
    /// not a useful video window).
    public static let minimumShrinkHeight: CGFloat = 80

    /// Amberclad-only (user decision OQ5): Reduce Motion cuts window frame
    /// animations — shrink/expand use `animate: false` and settle
    /// synchronously. SwifTube always animates.
    public static func animatesFrames(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }
}

/// Pure gate for whether Dynamic Theater may run at all.
public enum DynamicTheaterGate {
    /// Armed only while the player is steadily inline on the player route
    /// with the preference enabled.
    ///
    /// OQ2 user decision: PiP is NOT a gate input — the window stays shrunk
    /// while the video plays in the PiP window (SwifTube parity).
    public static func isArmed(preferenceEnabled: Bool,
                               phase: PlayerPresentationPhase,
                               playerRouteOnTop: Bool) -> Bool {
        preferenceEnabled && playerRouteOnTop && phase == .inline
    }
}

/// Pure recovery-frame policy: the pre-shrink frame survives a quit or crash
/// mid-shrink via a `UserDefaults` marker; the collapsed frame is never
/// persisted. Store I/O lives in the app-side controller.
public enum DynamicTheaterWindowRecovery {
    /// Marker key in `UserDefaults.standard` (com.amberclad.app sandbox).
    public static let pendingExpandedFrameKey = "amberclad.dynamicTheater.pendingExpandedFrame"
    /// Fallback frame-autosave name when the window has none (parity with
    /// SwifTube; Amberclad's SwiftUI window usually has an empty name).
    public static let mainWindowAutosaveName = "main"

    public static func isValid(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite
            && frame.origin.y.isFinite
            && frame.width.isFinite
            && frame.height.isFinite
            && frame.width > 1
            && frame.height > 1
    }

    /// Encodes a frame for the recovery marker; nil for an invalid frame.
    public static func encode(_ frame: CGRect) -> [String: Double]? {
        guard isValid(frame) else { return nil }
        return [
            "x": Double(frame.origin.x),
            "y": Double(frame.origin.y),
            "width": Double(frame.width),
            "height": Double(frame.height),
        ]
    }

    /// Decodes a recovery marker; nil when incomplete or invalid.
    public static func decode(_ values: [String: Any]?) -> CGRect? {
        guard let values,
              let x = number(values["x"]),
              let y = number(values["y"]),
              let width = number(values["width"]),
              let height = number(values["height"]) else { return nil }
        let frame = CGRect(x: x, y: y, width: width, height: height)
        return isValid(frame) ? frame : nil
    }

    /// Returns the remembered frame constrained to the current visible screen
    /// areas so a disconnected display cannot strand the next window
    /// off-screen. The screen with the largest overlap wins; when the
    /// remembered frame is on a disconnected display, the nearest connected
    /// screen is used. Empty screen list returns the saved frame unchanged.
    public static func adjustedFrame(_ saved: CGRect, visibleFrames: [CGRect]) -> CGRect? {
        guard isValid(saved) else { return nil }
        let screens = visibleFrames.filter { isValid($0) }
        guard !screens.isEmpty else { return saved }
        let screen = bestScreen(for: saved, among: screens)
        let width = min(saved.width, screen.width)
        let height = min(saved.height, screen.height)
        let x = min(max(saved.minX, screen.minX), screen.maxX - width)
        let y = min(max(saved.minY, screen.minY), screen.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Snaps to the target size while preserving the current frame's top edge
    /// and horizontal origin (a user move made mid-animation survives the
    /// deadline snap).
    public static func snapFrame(_ target: CGRect, preservingTopOf current: CGRect) -> CGRect {
        CGRect(
            x: current.minX,
            y: current.maxY - target.height,
            width: target.width,
            height: target.height
        )
    }

    /// Frame-alignment test used for settle detection (1.5 pt tolerance).
    public static func isNear(_ frame: CGRect, _ target: CGRect,
                              tolerance: CGFloat = DynamicTheaterGeometry.visibilityTolerance) -> Bool {
        abs(frame.minX - target.minX) <= tolerance
            && abs(frame.minY - target.minY) <= tolerance
            && abs(frame.width - target.width) <= tolerance
            && abs(frame.height - target.height) <= tolerance
    }

    /// What the app should do with a recovery marker found at launch.
    public enum LaunchDecision: Sendable, Equatable {
        /// No marker: nothing to do.
        case none
        /// Marker present but undecodable/invalid: remove it.
        case clearInvalid
        /// Apply the remembered (screen-clamped) frame; move the window only
        /// when `needsMove` is true.
        case apply(frame: CGRect, needsMove: Bool)
    }

    /// Decides the launch recovery for a decoded marker against the current
    /// window frame and the connected screens' visible frames.
    public static func launchDecision(saved: CGRect?,
                                      windowFrame: CGRect,
                                      visibleScreens: [CGRect]) -> LaunchDecision {
        guard let saved else { return .none }
        guard isValid(saved) else { return .clearInvalid }
        let target = adjustedFrame(saved, visibleFrames: visibleScreens) ?? saved
        let needsMove = abs(windowFrame.minX - target.minX) > 0.5
            || abs(windowFrame.minY - target.minY) > 0.5
            || abs(windowFrame.width - target.width) > 0.5
            || abs(windowFrame.height - target.height) > 0.5
        return .apply(frame: target, needsMove: needsMove)
    }

    // MARK: - Private

    private static func bestScreen(for saved: CGRect, among screens: [CGRect]) -> CGRect {
        var best = screens[0]
        var bestOverlap = intersectionArea(best, saved)
        var bestDistance = squaredDistance(best, saved)
        for screen in screens.dropFirst() {
            let overlap = intersectionArea(screen, saved)
            let distance = squaredDistance(screen, saved)
            let isBetter = overlap != bestOverlap
                ? overlap > bestOverlap
                : distance < bestDistance
            if isBetter {
                best = screen
                bestOverlap = overlap
                bestDistance = distance
            }
        }
        return best
    }

    private static func squaredDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let dx = max(0, max(lhs.minX - rhs.maxX, rhs.minX - lhs.maxX))
        let dy = max(0, max(lhs.minY - rhs.maxY, rhs.minY - lhs.maxY))
        return dx * dx + dy * dy
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? Double { return value }
        return nil
    }
}

/// One 30 Hz observation of the window/pointer/environment.
public struct DynamicTheaterTickInput: Sendable, Equatable {
    public var now: TimeInterval
    public var windowFrame: CGRect
    public var videoScreenRect: CGRect?
    public var pointer: CGPoint
    public var reduceMotion: Bool
    public var isArmed: Bool
    public var isWindowVisible: Bool
    public var isWindowMiniaturized: Bool
    public var isWindowFullScreen: Bool
    public var hasAttachedSheet: Bool
    public var pointerCoveredByForeignWindow: Bool

    public init(now: TimeInterval,
                windowFrame: CGRect,
                videoScreenRect: CGRect? = nil,
                pointer: CGPoint = .zero,
                reduceMotion: Bool = false,
                isArmed: Bool = true,
                isWindowVisible: Bool = true,
                isWindowMiniaturized: Bool = false,
                isWindowFullScreen: Bool = false,
                hasAttachedSheet: Bool = false,
                pointerCoveredByForeignWindow: Bool = false) {
        self.now = now
        self.windowFrame = windowFrame
        self.videoScreenRect = videoScreenRect
        self.pointer = pointer
        self.reduceMotion = reduceMotion
        self.isArmed = isArmed
        self.isWindowVisible = isWindowVisible
        self.isWindowMiniaturized = isWindowMiniaturized
        self.isWindowFullScreen = isWindowFullScreen
        self.hasAttachedSheet = hasAttachedSheet
        self.pointerCoveredByForeignWindow = pointerCoveredByForeignWindow
    }
}

/// Side effects the app-side controller executes, in order. The pure model
/// never touches AppKit, `UserDefaults` or the stage.
public enum DynamicTheaterAction: Sendable, Equatable {
    case rememberExpandedFrame(CGRect)
    case clearRecoveryMarker
    /// Capture the current stage height into `pinnedInlineHeight`.
    case pinInlineHeight
    case unpinInlineHeight
    case detachFrameAutosave
    case lowerMinSizeIfNeeded(targetHeight: CGFloat)
    case setFrame(CGRect, animated: Bool)
    case restoreMinSize
    case reattachFrameAutosave(save: Bool)
    case notifyPhase(DynamicTheaterWindowPhase)
}

/// Pure state machine for the Dynamic Theater window edge: shrink dwell,
/// settle detection/deadline snap, move tracking while shrunk, suspend/restore
/// on full screen / sheet / miniaturize / close / terminate, and the Reduce
/// Motion cut.
///
/// Transition order mirrors SwifTube's `DynamicTheaterWindowMonitor.Coordinator`
/// tick/expand/shrink/restore paths, with Amberclad's Reduce Motion cut and
/// over-page rule.
///
/// No pointer-driven expansion (user decision 2026-12-27): the collapsed
/// window's bottom-edge cursor gate was removed — a shrunk window re-expands
/// only through the restore paths (preference off, leaving inline, full
/// screen, sheet attach, close/terminate) or the video-visibility guard.
///
/// Anti-thrash note: the 24 pt band around the video's bottom edge remains a
/// deliberate shrink dead zone — a pointer resting there while the window is
/// expanded cancels/never starts the shrink dwell (it counts as "over
/// page"/"near boundary"). A shrink needs the pointer over the video outside
/// that band, or outside the window. (The band previously also blocked
/// oscillation with the now-removed bottom-edge expansion gate.)
public struct DynamicTheaterWindowModel: Sendable, Equatable {
    public private(set) var phase: DynamicTheaterWindowPhase = .expanded
    /// Pre-shrink window frame remembered across the shrunk state.
    public private(set) var expandedFrame: CGRect?
    /// Where the window is (or is animating) while shrunk.
    public private(set) var shrunkTargetFrame: CGRect?
    /// Pre-full-screen frame captured at full-screen entry while shrunk;
    /// re-applied on exit if AppKit restored a collapsed frame.
    public private(set) var pendingFullScreenRestoreFrame: CGRect?

    private var isShrunk = false
    private var shrinkEligibleSince: TimeInterval?
    private var awaitingShrinkSettle = false
    private var awaitingExpandSettle = false
    private var frameSettleDeadline: TimeInterval = 0
    private var lastObservedWindowFrame: CGRect?
    private var suppressUntil: TimeInterval = 0
    private var isAutosaveDetached = false
    private var isTerminating = false

    public init() {}

    /// True while the window is shrunk, mid-frame-animation, or has its
    /// frame autosave detached — i.e. there is window state to restore.
    public var isSuspended: Bool {
        isShrunk || awaitingShrinkSettle || awaitingExpandSettle || isAutosaveDetached
    }

    // MARK: - Tick

    /// Advances the state machine with one observation. Returns the window
    /// side effects to execute in order.
    public mutating func tick(_ input: DynamicTheaterTickInput) -> [DynamicTheaterAction] {
        guard input.isArmed else {
            return setArmed(false, now: input.now, windowFrame: input.windowFrame)
        }
        let now = input.now
        let animates = DynamicTheaterTiming.animatesFrames(reduceMotion: input.reduceMotion)
        var actions: [DynamicTheaterAction] = []

        guard input.isWindowVisible,
              !input.isWindowMiniaturized,
              !input.isWindowFullScreen,
              !input.hasAttachedSheet,
              now >= suppressUntil else {
            shrinkEligibleSince = nil
            // Pass the frame so a user drag of the collapsed window since the
            // last tick (<= 33 ms) is folded into the restore target/marker.
            return restore(now: now, windowFrame: input.windowFrame, keepRecoveryMarker: false)
        }
        guard let video = input.videoScreenRect, video.width > 1, video.height > 1 else {
            return restore(now: now, windowFrame: input.windowFrame, keepRecoveryMarker: false)
        }

        if awaitingShrinkSettle {
            let target = shrunkTargetFrame
            let settled = target.map { DynamicTheaterWindowRecovery.isNear(input.windowFrame, $0) } ?? true
            if settled {
                awaitingShrinkSettle = false
                lastObservedWindowFrame = input.windowFrame
                phase = .shrunk
                actions.append(.notifyPhase(.shrunk))
            } else if now >= frameSettleDeadline {
                // An interrupted animation must never leave the window at an
                // intermediate height; snap to the settled target while
                // preserving any user move made during the animation. Nothing
                // else runs this tick: `input.windowFrame` is still the
                // pre-snap frame.
                if let target {
                    let snapped = DynamicTheaterWindowRecovery.snapFrame(
                        target, preservingTopOf: input.windowFrame
                    )
                    actions.append(.setFrame(snapped, animated: false))
                    lastObservedWindowFrame = snapped
                }
                awaitingShrinkSettle = false
                phase = .shrunk
                actions.append(.notifyPhase(.shrunk))
                return actions
            } else {
                lastObservedWindowFrame = input.windowFrame
                return actions
            }
        }

        if awaitingExpandSettle {
            let target = expandedFrame
            let settled = target.map { DynamicTheaterWindowRecovery.isNear(input.windowFrame, $0) } ?? true
            if settled {
                awaitingExpandSettle = false
                actions += finishExpand(to: input.windowFrame)
            } else if now >= frameSettleDeadline {
                // If AppKit's expand animation was interrupted, re-assert the
                // saved size instead of accepting a half-expanded window as
                // the new expanded state. Nothing else runs this tick: the
                // window is not at its target yet.
                if let target {
                    let snapped = DynamicTheaterWindowRecovery.snapFrame(
                        target, preservingTopOf: input.windowFrame
                    )
                    actions.append(.setFrame(snapped, animated: false))
                    awaitingExpandSettle = false
                    actions += finishExpand(to: snapped)
                } else {
                    awaitingExpandSettle = false
                    actions += finishExpand(to: input.windowFrame)
                }
                return actions
            } else {
                return actions
            }
        }

        if !isShrunk, !awaitingShrinkSettle, !awaitingExpandSettle {
            // Keep the pre-shrunken frame fresh while expanded so a later
            // shrink remembers the current frame without a frame write.
            expandedFrame = input.windowFrame
        }
        if isShrunk {
            actions += trackWindowMove(windowFrame: input.windowFrame)
        }

        let expanded = expandedFrame ?? input.windowFrame
        guard DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video, in: input.windowFrame
        ) else {
            shrinkEligibleSince = nil
            if isShrunk {
                actions += expand(animated: animates, now: now)
            } else {
                expandedFrame = input.windowFrame
            }
            return actions
        }

        let overPageGeometry = DynamicTheaterGeometry.isPointerOverPage(
            input.pointer, expandedWindowFrame: expanded, videoScreenRect: video
        )
        let nearBoundaryGeometry = DynamicTheaterGeometry.isPointerNearBottomBoundary(
            input.pointer, expandedWindowFrame: expanded, videoScreenRect: video
        )
        let covered = (overPageGeometry || nearBoundaryGeometry)
            && input.pointerCoveredByForeignWindow
        let overPage = overPageGeometry && !covered
        let nearBoundary = nearBoundaryGeometry && !covered

        if isShrunk {
            // User decision 2026-12-27: the bottom-edge cursor gate is
            // removed — a collapsed window does not re-expand on pointer
            // proximity. It re-expands only through the restore paths
            // (preference off, leaving inline, full screen, sheet attach,
            // close/terminate) or the video-visibility guard above.
            return actions
        } else if overPage || nearBoundary {
            // Anti-thrash (deliberate, both branches): a pointer resting in
            // the 24 pt band around the video's bottom edge — inside the
            // video, or inside the bottom page band below the video's bottom
            // edge (including the strip below the collapsed window) — never
            // starts the shrink dwell while expanded. A shrink needs the
            // pointer over the video (outside the bottom 24 pt band) or
            // outside the window entirely. (The band previously also blocked
            // oscillation with the now-removed bottom-edge expansion gate.)
            shrinkEligibleSince = nil
            expandedFrame = input.windowFrame
        } else {
            if shrinkEligibleSince == nil { shrinkEligibleSince = now }
            guard let started = shrinkEligibleSince,
                  now - started >= DynamicTheaterTiming.shrinkDelay else { return actions }
            let target = DynamicTheaterGeometry.shrunkWindowFrame(
                from: input.windowFrame, videoScreenRect: video
            )
            guard target.height >= DynamicTheaterTiming.minimumShrinkHeight,
                  target.height < input.windowFrame.height - 1 else { return actions }
            actions += shrink(to: target, animated: animates, now: now)
        }
        return actions
    }

    // MARK: - Arming

    /// Enables/disables Dynamic Theater. Disarming restores the remembered
    /// frame non-animated, unpins and clears the recovery marker. When
    /// nothing is suspended, disarming emits **no** actions (flag-off
    /// inertness). The optional `windowFrame` lets the restore fold in a
    /// user move made while shrunk since the last tick.
    public mutating func setArmed(_ armed: Bool, now: TimeInterval,
                                  windowFrame: CGRect? = nil) -> [DynamicTheaterAction] {
        guard !armed else {
            shrinkEligibleSince = nil
            return []
        }
        return restore(now: now, windowFrame: windowFrame, keepRecoveryMarker: false)
    }

    // MARK: - Window lifecycle events

    /// Native full screen entry: capture the pre-shrink frame for re-apply on
    /// exit, suppress shrinking for 1.5 s (AppKit's own transition), then
    /// restore non-animated.
    public mutating func windowWillEnterFullScreen(now: TimeInterval,
                                                   windowFrame: CGRect) -> [DynamicTheaterAction] {
        var actions: [DynamicTheaterAction] = []
        if isSuspended {
            if isShrunk, !awaitingShrinkSettle {
                actions += trackWindowMove(windowFrame: windowFrame)
            }
            if let expanded = expandedFrame {
                pendingFullScreenRestoreFrame = expanded
            }
        }
        suppressUntil = now + 1.5
        actions += restore(now: now, windowFrame: nil, keepRecoveryMarker: false)
        return actions
    }

    /// Native full screen exit: AppKit can restore the frame captured at
    /// entry, which may be the collapsed viewport height. Re-apply the
    /// pre-shrink frame captured before the transition.
    public mutating func windowDidExitFullScreen(now: TimeInterval,
                                                 windowFrame: CGRect) -> [DynamicTheaterAction] {
        guard let frame = pendingFullScreenRestoreFrame else { return [] }
        pendingFullScreenRestoreFrame = nil
        expandedFrame = frame
        lastObservedWindowFrame = nil
        var actions: [DynamicTheaterAction] = [.setFrame(frame, animated: false)]
        if !isTerminating { actions.append(.clearRecoveryMarker) }
        return actions
    }

    public mutating func windowWillMiniaturize(now: TimeInterval,
                                               windowFrame: CGRect) -> [DynamicTheaterAction] {
        pendingFullScreenRestoreFrame = nil
        return restore(now: now, windowFrame: windowFrame, keepRecoveryMarker: false)
    }

    /// Window closing: restore non-animated but KEEP the recovery marker so
    /// the next launch repairs any frame AppKit persisted while collapsed.
    public mutating func windowWillClose(now: TimeInterval,
                                         windowFrame: CGRect) -> [DynamicTheaterAction] {
        pendingFullScreenRestoreFrame = nil
        return restore(now: now, windowFrame: windowFrame, keepRecoveryMarker: true)
    }

    /// App terminating: restore non-animated and KEEP the recovery marker
    /// (a late AppKit save or kill can still persist the collapsed height).
    public mutating func appWillTerminate(now: TimeInterval,
                                          windowFrame: CGRect) -> [DynamicTheaterAction] {
        isTerminating = true
        return restore(now: now, windowFrame: windowFrame, keepRecoveryMarker: true)
    }

    // MARK: - Private transitions

    private mutating func shrink(to target: CGRect, animated: Bool,
                                 now: TimeInterval) -> [DynamicTheaterAction] {
        var actions: [DynamicTheaterAction] = []
        if let expanded = expandedFrame {
            actions.append(.rememberExpandedFrame(expanded))
        }
        if !isAutosaveDetached {
            isAutosaveDetached = true
            actions.append(.detachFrameAutosave)
        }
        actions.append(.lowerMinSizeIfNeeded(targetHeight: target.height))
        actions.append(.pinInlineHeight)
        isShrunk = true
        shrunkTargetFrame = target
        shrinkEligibleSince = nil
        awaitingShrinkSettle = animated
        awaitingExpandSettle = false
        frameSettleDeadline = now + DynamicTheaterTiming.frameSettleDeadline
        if animated {
            lastObservedWindowFrame = nil
            phase = .shrinking
        } else {
            // Reduce Motion cut: the window is already at the target, so the
            // shrink settles synchronously without a `.shrinking` phase.
            lastObservedWindowFrame = target
            phase = .shrunk
        }
        actions.append(.setFrame(target, animated: animated))
        actions.append(.notifyPhase(phase))
        return actions
    }

    private mutating func expand(animated: Bool, now: TimeInterval) -> [DynamicTheaterAction] {
        var actions: [DynamicTheaterAction] = []
        guard let expanded = expandedFrame else {
            // No remembered pre-shrink frame: drop suspended state without
            // touching the window frame.
            isShrunk = false
            shrunkTargetFrame = nil
            lastObservedWindowFrame = nil
            awaitingShrinkSettle = false
            awaitingExpandSettle = false
            shrinkEligibleSince = nil
            if isAutosaveDetached {
                isAutosaveDetached = false
                actions.append(.reattachFrameAutosave(save: true))
            }
            actions.append(.unpinInlineHeight)
            appendClearRecoveryMarker(&actions)
            phase = .expanded
            actions.append(.notifyPhase(.expanded))
            return actions
        }
        isShrunk = false
        shrunkTargetFrame = nil
        lastObservedWindowFrame = nil
        shrinkEligibleSince = nil
        awaitingShrinkSettle = false
        actions.append(.restoreMinSize)
        if animated {
            awaitingExpandSettle = true
            frameSettleDeadline = now + DynamicTheaterTiming.frameSettleDeadline
            phase = .expanding
            actions.append(.notifyPhase(.expanding))
            actions.append(.setFrame(expanded, animated: true))
        } else {
            // Reduce Motion cut: no `.expanding` phase, settle synchronously.
            awaitingExpandSettle = false
            actions.append(.setFrame(expanded, animated: false))
            actions += finishExpand(to: expanded)
        }
        return actions
    }

    /// Settled (or synchronously cut) expand: reattach autosave, unpin the
    /// inline page, remember the frame, clear the recovery marker (unless
    /// terminating) and publish `.expanded`.
    private mutating func finishExpand(to frame: CGRect) -> [DynamicTheaterAction] {
        var actions: [DynamicTheaterAction] = []
        if isAutosaveDetached {
            isAutosaveDetached = false
            actions.append(.reattachFrameAutosave(save: true))
        }
        actions.append(.unpinInlineHeight)
        expandedFrame = frame
        appendClearRecoveryMarker(&actions)
        phase = .expanded
        actions.append(.notifyPhase(.expanded))
        return actions
    }

    /// Restores the remembered expanded frame non-animated and drops all
    /// suspended state. A no-op (no actions) when nothing is suspended, which
    /// is what keeps a disarmed/flag-off controller completely inert.
    private mutating func restore(now: TimeInterval, windowFrame: CGRect?,
                                  keepRecoveryMarker: Bool) -> [DynamicTheaterAction] {
        shrinkEligibleSince = nil
        var actions: [DynamicTheaterAction] = []
        if let windowFrame, isShrunk, !awaitingShrinkSettle {
            actions += trackWindowMove(windowFrame: windowFrame)
        }
        guard isSuspended else { return actions }
        let target = expandedFrame
        isShrunk = false
        shrunkTargetFrame = nil
        lastObservedWindowFrame = nil
        awaitingShrinkSettle = false
        awaitingExpandSettle = false
        expandedFrame = nil
        actions.append(.restoreMinSize)
        if let target {
            actions.append(.setFrame(target, animated: false))
        }
        if isAutosaveDetached {
            isAutosaveDetached = false
            actions.append(.reattachFrameAutosave(save: true))
        }
        actions.append(.unpinInlineHeight)
        if !keepRecoveryMarker, !isTerminating {
            actions.append(.clearRecoveryMarker)
        }
        phase = .expanded
        actions.append(.notifyPhase(.expanded))
        return actions
    }

    /// Tracks user moves of the window while settled shrunk. Only top-edge
    /// (and horizontal) deltas count: Dynamic Theater's own shrink/expand
    /// animations move the bottom edge while keeping the top anchored.
    private mutating func trackWindowMove(windowFrame: CGRect) -> [DynamicTheaterAction] {
        let current = windowFrame
        defer { lastObservedWindowFrame = current }
        guard let last = lastObservedWindowFrame,
              let expanded = expandedFrame,
              let target = shrunkTargetFrame else { return [] }
        let dx = current.minX - last.minX
        let dy = current.maxY - last.maxY
        guard abs(dx) > 0.01 || abs(dy) > 0.01 else { return [] }
        let movedExpanded = expanded.offsetBy(dx: dx, dy: dy)
        expandedFrame = movedExpanded
        shrunkTargetFrame = target.offsetBy(dx: dx, dy: dy)
        return [.rememberExpandedFrame(movedExpanded)]
    }

    private func appendClearRecoveryMarker(_ actions: inout [DynamicTheaterAction]) {
        guard !isTerminating else { return }
        actions.append(.clearRecoveryMarker)
    }
}
