import CoreGraphics
import Foundation

// Phase 5 Wave B Step 9: pure decision helpers for the player chrome
// auto-hide rule and the Esc cascade. UI-free so they are unit-tested in
// PlaybackKit; the SwiftUI/AppKit views only read the derived values.
//
// Q13: the responsive `PlayerPageLayout` breakpoints (wide/compact/stacked,
// right column, content widths) were removed — during playback the player
// page is video + chrome only, with no details column or Up Next column.

/// Chrome auto-hide rule shared by the inline and full-screen-stage chrome
/// families. Chrome stays visible whenever playback is not actively
/// playing (paused / buffering / ended / failed / idle), while a menu or
/// popover/sheet is open, or while the scrubber is being dragged. Otherwise
/// the shared activity clock decides: chrome hides once `autoHideDelay`
/// seconds pass without pointer/keyboard/scroll input (`<= 0` disables
/// auto-hide).
public enum PlayerChromeVisibilityPolicy {
    public static func shouldShowChrome(playbackActive: Bool,
                                        isMenuOpen: Bool,
                                        isScrubbing: Bool,
                                        isPopoverOpen: Bool,
                                        isIdle: Bool,
                                        autoHideDelay: TimeInterval) -> Bool {
        if !playbackActive || isMenuOpen || isScrubbing || isPopoverOpen { return true }
        guard autoHideDelay > 0 else { return true }
        return !isIdle
    }
}

/// Cursor auto-hide follows the same active-playback and idle decision as the
/// chrome, but is additionally scoped to the live video rect and steady
/// inline/full-screen presentations. Mini, transitions, hidden surfaces,
/// PiP, seeking and non-player routes always leave the system cursor visible.
public enum PlayerCursorVisibilityPolicy {
    public static func shouldHideCursor(playbackActive: Bool,
                                        chromeVisible: Bool,
                                        pointerOverVideo: Bool,
                                        isPlayerOnTop: Bool,
                                        phase: PlayerPresentationPhase,
                                        isPiPActive: Bool = false,
                                        isSeeking: Bool = false) -> Bool {
        guard playbackActive, !isPiPActive, !isSeeking,
              !chromeVisible, pointerOverVideo, isPlayerOnTop else {
            return false
        }
        switch phase {
        case .inline, .fullscreen:
            return true
        default:
            return false
        }
    }

    /// Tests a pointer in a common coordinate space against the live video.
    /// `topRevealRect` reserves the window traffic-light or native menu-bar
    /// hover region so visible system UI never counts as live video.
    public static func isPointerOverLiveVideo(pointer: CGPoint,
                                               videoRect: CGRect,
                                               topRevealRect: CGRect?) -> Bool {
        guard videoRect.contains(pointer) else { return false }
        if let topRevealRect { return !topRevealRect.contains(pointer) }
        return true
    }
}

/// Esc cascade for the player page (Phase 5 Wave B Step 9): an in-window
/// full-screen stage exits first, otherwise the existing behavior runs
/// (native window full-screen exit, otherwise Back/minimize).
public enum PlayerEscapeCascade {
    public enum Action: Sendable, Equatable {
        case exitStageFullscreen
        case existing
    }

    public static func action(for phase: PlayerPresentationPhase) -> Action {
        switch phase {
        case .fullscreen:
            return .exitStageFullscreen
        default:
            return .existing
        }
    }
}
