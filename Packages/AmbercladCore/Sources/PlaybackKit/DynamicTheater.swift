import CoreGraphics
import Foundation

// Dynamic Theater — pure window-choreography core (Phase 5 Step 16, P1 optional).
//
// Ported from SwifTube's `DynamicTheaterGeometry`, `DynamicTheaterTiming`,
// `DynamicTheaterWindowPhase` and `DynamicTheaterWindowRecovery`
// (Copyright (c) 2026 Avaneesh Inamdar, MIT License), plus the tick/phase
// state machine that SwifTube keeps inside its app-only
// `DynamicTheaterWindowMonitor.Coordinator` (`InputMonitors.swift`), reduced
// to UI-free values so every immediate-shrink/settle/move/recovery decision
// is unit tested here.
//
// Adaptation notes (Amberclad window-level stage, Phase 5 Option B):
// - A shrink is a window frame change only. The engine surface
//   (`AetherPlayerView`) is never touched, re-bound or reloaded.
// - Shrinking is immediate once Dynamic Theater is armed (inline playback
//   started, player route on top, preference on) and the video viewport is
//   fully visible; there is no dwell timer or pointer/cursor gate (user
//   decision 2026-12-28).
// - PiP is NOT a gate input (user decision OQ2, SwifTube parity): the window
//   stays shrunk while the video plays in the PiP window.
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

/// Pure screen-space geometry (AppKit bottom-left origin, as
/// `NSEvent.mouseLocation` and `NSWindow.frame` use).
public enum DynamicTheaterGeometry {
    /// Extra distance the collapsed window bottom extends into the video so
    /// the window border crops the bottom pixel instead of sitting exactly on
    /// the video edge (avoids an antialiasing/alignment seam).
    public static let bottomPixelCrop: CGFloat = 1

    /// Frame-alignment tolerance for visibility and settle checks.
    public static let visibilityTolerance: CGFloat = 1.5

    /// Same width, horizontal position and top edge as the expanded frame,
    /// with the bottom moved just past the video viewport's bottom edge by
    /// one pixel. The video's own layout is untouched; only the window border
    /// crops that bottom pixel.
    public static func shrunkWindowFrame(from expandedFrame: CGRect,
                                         videoScreenRect: CGRect,
                                         bottomCrop: CGFloat = bottomPixelCrop) -> CGRect {
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else { return expandedFrame }
        let croppedBottom = videoScreenRect.minY + bottomCrop
        let targetHeight = min(expandedFrame.height,
                               max(1, expandedFrame.maxY - croppedBottom))
        return CGRect(
            x: expandedFrame.minX,
            y: expandedFrame.maxY - targetHeight,
            width: expandedFrame.width,
            height: targetHeight
        )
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
}

/// Timing constants and Reduce Motion policy.
public enum DynamicTheaterTiming {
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

/// Pure aspect-ratio lock policy and geometry for the shrunk Dynamic Theater
/// window (QuickTime-style window scaling). Locked resizing constrains the
/// window frame to the measured video viewport's aspect ratio; the AppKit
/// constraint itself is applied by `DynamicTheaterWindowController`.
public enum DynamicTheaterAspectLock {
    /// Guard against corrupt/degenerate video rects producing an unusable ratio.
    public static let validAspectRange: ClosedRange<CGFloat> = 0.1...10.0

    /// The aspect ratio (width / height) of a measured video viewport; nil
    /// for degenerate or non-finite geometry.
    public static func aspectRatio(videoScreenRect: CGRect) -> CGFloat? {
        guard videoScreenRect.width > 1, videoScreenRect.height > 1 else { return nil }
        let ratio = videoScreenRect.width / videoScreenRect.height
        guard ratio.isFinite, validAspectRange.contains(ratio) else { return nil }
        return ratio
    }

    /// The lock is active only once Dynamic Theater has settled shrunk while
    /// armed and the user's aspect-lock toggle is on.
    public static func isActive(phase: DynamicTheaterWindowPhase,
                                gateArmed: Bool,
                                lockEnabled: Bool) -> Bool {
        gateArmed && lockEnabled && phase == .shrunk
    }

    /// Normalizes a window frame to `aspectRatio`, preserving the top edge and
    /// horizontal origin. If the normalized height would drop below
    /// `minimumHeight`, the width grows to keep the ratio.
    public static func normalizedFrame(_ frame: CGRect,
                                       aspectRatio: CGFloat,
                                       minimumHeight: CGFloat = 1) -> CGRect {
        guard aspectRatio.isFinite, aspectRatio > 0 else { return frame }
        let minHeight = max(1, minimumHeight)
        let minWidth = minHeight * aspectRatio
        let width = max(frame.width, minWidth)
        let height = max(1, width / aspectRatio)
        return CGRect(x: frame.minX,
                      y: frame.maxY - height,
                      width: width,
                      height: height)
    }
}

/// Pure gate for whether Dynamic Theater may run at all.
public enum DynamicTheaterGate {
    /// Armed only while playback has actually started, the player is steadily
    /// inline on the player route, and the preference is enabled.
    ///
    /// OQ2 user decision: PiP is NOT a gate input — the window stays shrunk
    /// while the video plays in the PiP window (SwifTube parity).
    public static func isArmed(preferenceEnabled: Bool,
                               phase: PlayerPresentationPhase,
                               playerRouteOnTop: Bool,
                               playbackStarted: Bool) -> Bool {
        preferenceEnabled && playerRouteOnTop && phase == .inline && playbackStarted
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

/// One 30 Hz observation of the window/environment and measured video rect.
public struct DynamicTheaterTickInput: Sendable, Equatable {
    public var now: TimeInterval
    public var windowFrame: CGRect
    public var videoScreenRect: CGRect?
    public var reduceMotion: Bool
    public var isArmed: Bool
    public var isWindowVisible: Bool
    public var isWindowMiniaturized: Bool
    public var isWindowFullScreen: Bool
    public var hasAttachedSheet: Bool
    /// True while the user's aspect-lock toggle is on (shrinks to the exact
    /// video height instead of leaving the 1 pt bottom crop).
    public var aspectRatioLockEnabled: Bool
    /// True during a user window resize (and a short settle grace): surface
    /// measurements can lag the new window geometry mid-drag, so the
    /// video-visibility restore guard is deferred until the resize settles.
    public var isWindowLiveResize: Bool

    public init(now: TimeInterval,
                windowFrame: CGRect,
                videoScreenRect: CGRect? = nil,
                reduceMotion: Bool = false,
                isArmed: Bool = true,
                isWindowVisible: Bool = true,
                isWindowMiniaturized: Bool = false,
                isWindowFullScreen: Bool = false,
                hasAttachedSheet: Bool = false,
                aspectRatioLockEnabled: Bool = false,
                isWindowLiveResize: Bool = false) {
        self.now = now
        self.windowFrame = windowFrame
        self.videoScreenRect = videoScreenRect
        self.reduceMotion = reduceMotion
        self.isArmed = isArmed
        self.isWindowVisible = isWindowVisible
        self.isWindowMiniaturized = isWindowMiniaturized
        self.isWindowFullScreen = isWindowFullScreen
        self.hasAttachedSheet = hasAttachedSheet
        self.aspectRatioLockEnabled = aspectRatioLockEnabled
        self.isWindowLiveResize = isWindowLiveResize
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

/// Pure state machine for the Dynamic Theater window edge: immediate shrink
/// once armed with a fully visible video, settle detection/deadline snap,
/// move/resize tracking while shrunk, suspend/restore on full screen / sheet /
/// miniaturize / close / terminate, and the Reduce Motion cut.
///
/// Transition order mirrors SwifTube's `DynamicTheaterWindowMonitor.Coordinator`
/// tick/expand/shrink/restore paths, with Amberclad's Reduce Motion cut and
/// immediate-shrink rule (user decision 2026-12-28: no dwell timer or pointer
/// gate on shrinking).
///
/// No pointer-driven expansion (user decision 2026-12-27): the collapsed
/// window's bottom-edge cursor gate was removed — a shrunk window re-expands
/// only through the restore paths (preference off, leaving inline, full
/// screen, sheet attach, close/terminate) or the video-visibility guard.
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
                // Finish this tick at .expanded; an immediate re-shrink (if
                // still armed with a visible video) starts on the next tick.
                return actions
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
            actions += trackWindowChange(windowFrame: input.windowFrame)
        }

        // While the user is live-resizing the shrunk window, SwiftUI's
        // measured video rect can lag the new window frame for a frame or
        // two; defer the restore guard until the resize settles.
        if isShrunk, input.isWindowLiveResize {
            // The user owns the frame while live-resizing (including the
            // controller's post-drag grace): adopt a height divergence into
            // the shrink target so the settled-shrunk self-heal below never
            // reverts a user resize (verifier finding 2027-01-02 — a
            // bottom-edge drag is invisible to `trackWindowChange`, which
            // guards on dx/dy/widthDelta only). The expanded frame is
            // untouched, mirroring the width-fold policy. Rogue frame
            // writes arrive without this flag and still heal.
            if let target = shrunkTargetFrame,
               abs(input.windowFrame.height - target.height)
                > DynamicTheaterGeometry.visibilityTolerance {
                shrunkTargetFrame = input.windowFrame
            }
            return actions
        }

        guard DynamicTheaterGeometry.isVideoFullyVisible(
            videoScreenRect: video, in: input.windowFrame
        ) else {
            if isShrunk {
                actions += expand(animated: animates, now: now)
            } else {
                expandedFrame = input.windowFrame
            }
            return actions
        }

        if isShrunk {
            // User decision 2026-12-27: the bottom-edge cursor gate is
            // removed — a collapsed window does not re-expand on pointer
            // proximity. It re-expands only through the restore paths
            // (preference off, leaving inline, full screen, sheet attach,
            // close/terminate) or the video-visibility guard above.
            //
            // Self-heal (user bug report 2027-01-02): if the window grows
            // taller than the settled shrink target — an untracked frame
            // write behind the model's back, e.g. AppKit re-applying the
            // pre-full-screen frame around an exit-notification race —
            // re-assert the target frame so a black band can never strand
            // below the video. Only a height divergence heals, and a settled
            // user resize never reaches it: a live resize (or its post-drag
            // grace) adopts its frame into `shrunkTargetFrame` above,
            // tracked moves/resizes fold there too, and the interrupted-
            // animation snap preserves the target height. (A drag during an
            // in-flight shrink is owned by the settle block — pre-existing.)
            if let target = shrunkTargetFrame,
               input.windowFrame.height > target.height
                + DynamicTheaterGeometry.visibilityTolerance {
                actions.append(.setFrame(target, animated: false))
                lastObservedWindowFrame = nil
            }
            return actions
        }

        // Immediate shrink (user decision 2026-12-28): once armed with a
        // fully visible video, collapse on the first eligible tick — no dwell
        // timer and no pointer/cursor checks.
        let target = DynamicTheaterGeometry.shrunkWindowFrame(
            from: input.windowFrame,
            videoScreenRect: video,
            bottomCrop: input.aspectRatioLockEnabled ? 0 : DynamicTheaterGeometry.bottomPixelCrop
        )
        guard target.height >= DynamicTheaterTiming.minimumShrinkHeight,
              target.height < input.windowFrame.height - 1 else { return actions }
        actions += shrink(to: target, animated: animates, now: now)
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
                actions += trackWindowChange(windowFrame: windowFrame)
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
        // Race (user bug report 2027-01-02): AppKit clears the window's
        // full-screen style mask BEFORE posting this notification, so the
        // 30 Hz shrink tick can re-collapse the window first. Re-applying
        // the pre-full-screen frame here would expand the window while the
        // model stays `.shrunk`; the settled-shrunk path then ignores the
        // divergence and strands a black band below the video. The tick's
        // own transition is already the desired state — the re-collapse in
        // the common race, or an expand the video-visibility guard started
        // — so consume the pending frame without a frame write. The entry
        // restore nilled the remembered expanded frame and cleared the
        // recovery marker, and the raced tick only remembers whatever frame
        // AppKit left at exit (which need not be the true pre-full-screen
        // frame): re-establish both invariants from the authoritative
        // pending frame — the window is collapsed, so it must stay the
        // expand target and the crash-recovery marker. Clearing the last
        // observation forces the next tick to re-observe the frame instead
        // of folding a stale delta.
        if isShrunk || awaitingShrinkSettle || awaitingExpandSettle {
            expandedFrame = frame
            lastObservedWindowFrame = nil
            return [.rememberExpandedFrame(frame)]
        }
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
        var actions: [DynamicTheaterAction] = []
        if let windowFrame, isShrunk, !awaitingShrinkSettle {
            actions += trackWindowChange(windowFrame: windowFrame)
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

    /// Tracks user moves and resizes of the window while settled shrunk.
    /// Moves fold horizontal/top-edge offsets into the restored expanded
    /// frame; resizes fold the new width (preserving the fixed or centered
    /// horizontal edge) while keeping the expanded page height. Vertical
    /// size changes from aspect-locked edge drags never alter the expanded
    /// page height. Dynamic Theater's own shrink/expand animations move the
    /// bottom edge while keeping the top anchored and are not tracked here.
    private mutating func trackWindowChange(windowFrame: CGRect) -> [DynamicTheaterAction] {
        let current = windowFrame
        defer { lastObservedWindowFrame = current }
        guard let last = lastObservedWindowFrame,
              let expanded = expandedFrame,
              shrunkTargetFrame != nil else { return [] }
        let dx = current.minX - last.minX
        let dy = current.maxY - last.maxY
        let widthDelta = current.width - last.width
        let heightDelta = current.height - last.height
        guard abs(dx) > 0.01 || abs(dy) > 0.01 || abs(widthDelta) > 0.01 else { return [] }
        // A pure move (no size change) offsets the expanded target in both
        // axes. Aspect-locked edge resizes also move the top edge vertically
        // (AppKit centers the perpendicular axis), which is not a user move:
        // only the width/horizontal edge is folded into the expanded target.
        guard abs(widthDelta) > 0.01 || abs(heightDelta) <= 0.01 else {
            shrunkTargetFrame = current
            return []
        }
        var updatedExpanded = expanded
        if abs(widthDelta) <= 0.01 && abs(heightDelta) <= 0.01 {
            updatedExpanded = expanded.offsetBy(dx: dx, dy: dy)
        } else if abs(widthDelta) > 0.01 {
            let newWidth = max(1, expanded.width + widthDelta)
            let leftDelta = current.minX - last.minX
            let rightDelta = current.maxX - last.maxX
            let expandedX: CGFloat
            if abs(leftDelta) <= 0.01 && abs(rightDelta) > 0.01 {
                // Right edge dragged: keep the left edge.
                expandedX = expanded.minX
            } else if abs(rightDelta) <= 0.01 && abs(leftDelta) > 0.01 {
                // Left edge dragged: keep the right edge.
                expandedX = expanded.maxX - newWidth
            } else if abs(leftDelta + rightDelta) <= 0.02 {
                // Symmetric horizontal change (e.g. bottom/top edge drag):
                // preserve the horizontal center.
                expandedX = expanded.midX - newWidth / 2
            } else {
                expandedX = expanded.minX + dx
            }
            updatedExpanded.origin.x = expandedX
            updatedExpanded.size.width = newWidth
        }
        expandedFrame = updatedExpanded
        shrunkTargetFrame = current
        if updatedExpanded == expanded { return [] }
        return [.rememberExpandedFrame(updatedExpanded)]
    }

    private func appendClearRecoveryMarker(_ actions: inout [DynamicTheaterAction]) {
        guard !isTerminating else { return }
        actions.append(.clearRecoveryMarker)
    }
}
