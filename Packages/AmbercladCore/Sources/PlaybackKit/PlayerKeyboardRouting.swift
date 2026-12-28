import Foundation

/// Physical keys owned by the hoisted player shortcuts (Phase 5 Step 13).
/// Only unmodified keys (or `Shift+S`) are routed here; `F` (native window
/// full screen) and `Esc` (cascade) stay with the player page, and the
/// deferred Phase 6 keys (↑/↓ volume, 0–9 jumps, `,`/`.` step, −/+ speed) are
/// deliberately absent.
public enum PlayerShortcutKey: Sendable, Equatable, CaseIterable {
    case space
    case k
    case p
    case leftArrow
    case rightArrow
    case j
    case l
    case s
    case c
    case a
    case n
    case i
}

/// What a hoisted shortcut key does when routed.
public enum PlayerKeyboardAction: Sendable, Equatable {
    case togglePlayPause
    case skipBackward5
    case skipForward5
    case skipBackward10
    case skipForward10
    case skipActiveMarker
    case cycleSubtitle
    case cycleAudio
    case nextEpisode
    /// `I`: minimize the player route to the docked mini, or restore the
    /// docked mini back to the player route (existing `AppState` actions).
    case toggleMini
}

/// Live state the routing decision reads. The monitor builds this from
/// `AppState`/`PlaybackCoordinator`; tests build it directly.
public struct PlayerKeyboardContext: Sendable, Equatable {
    /// A playback session exists (`PlaybackCoordinator.active`).
    public var playbackActive: Bool
    /// The player route is on top (inline or full-screen stage).
    public var isPlayerOnTop: Bool
    /// Minimizing from the player route is allowed: steady playback (no
    /// failure, not ended) — mirrors `AppState.canToggleMiniPlayer`.
    public var canMinimize: Bool
    /// Restoring the docked mini is allowed (session active, route not on
    /// top) — mirrors `AppState.canToggleMiniPlayer`.
    public var canRestore: Bool
    /// A text input (search field / field editor) is first responder: single
    /// letter shortcuts must never steal typing.
    public var isTextInputFocused: Bool

    public init(playbackActive: Bool,
                isPlayerOnTop: Bool,
                canMinimize: Bool,
                canRestore: Bool,
                isTextInputFocused: Bool) {
        self.playbackActive = playbackActive
        self.isPlayerOnTop = isPlayerOnTop
        self.canMinimize = canMinimize
        self.canRestore = canRestore
        self.isTextInputFocused = isTextInputFocused
    }
}

/// Pure routing policy for the hoisted keyboard shortcuts mounted at
/// `RootView` (Phase 5 Wave C Step 13).
///
/// Mounted above the route stack so every listed key works while the player
/// route is on top **and** while the surface is docked as mini (route
/// popped). `PlayerPage` keeps only `F` and `Esc` so no key fires twice.
/// Routing is inert while no playback session exists, while a text input is
/// focused, or with Command/Control/Option modifiers (handled by the caller
/// before this policy sees the key); `Shift` is accepted only for `S`.
public enum PlayerKeyboardRouting {
    /// Maps a key + shift state to an action, or nil to pass the event on.
    public static func action(for key: PlayerShortcutKey,
                              shift: Bool,
                              context: PlayerKeyboardContext) -> PlayerKeyboardAction? {
        guard context.playbackActive, !context.isTextInputFocused else { return nil }

        if shift {
            return key == .s ? .skipActiveMarker : nil
        }

        switch key {
        case .space, .k, .p:
            return .togglePlayPause
        case .leftArrow:
            return .skipBackward5
        case .rightArrow:
            return .skipForward5
        case .j:
            return .skipBackward10
        case .l:
            return .skipForward10
        case .c:
            return .cycleSubtitle
        case .a:
            return .cycleAudio
        case .n:
            return .nextEpisode
        case .i:
            if context.isPlayerOnTop {
                return context.canMinimize ? .toggleMini : nil
            }
            return context.canRestore ? .toggleMini : nil
        case .s:
            // Unshifted `S` is not a shortcut (skip is `Shift+S`).
            return nil
        }
    }

    /// Held-key repeats: seeking keys repeat (scrubbing with the keyboard),
    /// toggles/cycles/next/mini never repeat (a held Space must not strobe
    /// play/pause, a held N must not fire twice).
    public static func allowsKeyRepeat(_ action: PlayerKeyboardAction) -> Bool {
        switch action {
        case .skipBackward5, .skipForward5, .skipBackward10, .skipForward10:
            return true
        case .togglePlayPause, .skipActiveMarker, .cycleSubtitle, .cycleAudio,
             .nextEpisode, .toggleMini:
            return false
        }
    }
}
