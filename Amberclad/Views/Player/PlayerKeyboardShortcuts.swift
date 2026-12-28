import AppKit
import SwiftUI
import PlaybackKit

/// Hoisted player keyboard shortcuts (Phase 5 Wave C Step 13): one local
/// key-down monitor mounted at `RootView` so the transport keys work wherever
/// playback is live — inline, in the full-screen stage, and while the surface
/// is docked as the mini player (the player route is popped, so
/// `PlayerPage`'s hidden shortcut buttons are not mounted).
///
/// Pure routing lives in `PlayerKeyboardRouting` (PlaybackKit); this view
/// only maps key events to that policy and calls the existing
/// `PlaybackCoordinator`/`AppState` actions. `F` (native window full screen)
/// and `Esc` (stage → native → Back/minimize cascade) stay with `PlayerPage`.
/// Command/Control/Option chords pass through to menus and other shortcuts,
/// keys typed into a text field are never intercepted, and events for any
/// window other than the mounted one (sheets, panels) are ignored.
///
/// Final key map while a session exists:
///   Space / K / P  play-pause        ← / →  ±5 s        J / L  ±10 s
///   ⇧S skip marker                   C subtitles        A audio
///   N next episode                   I minimize ⇄ restore mini
/// Held-key repeat only repeats the four seek keys.
struct PlayerKeyboardShortcuts: NSViewRepresentable {
    let app: AppState

    func makeNSView(context: Context) -> PlayerKeyboardMonitorView {
        PlayerKeyboardMonitorView(app: app)
    }

    func updateNSView(_ nsView: PlayerKeyboardMonitorView, context: Context) {
        nsView.app = app
        nsView.ensureInstalled()
    }

    static func dismantleNSView(_ nsView: PlayerKeyboardMonitorView, coordinator: ()) {
        nsView.stop()
    }
}

@MainActor
final class PlayerKeyboardMonitorView: NSView {
    weak var app: AppState?

    private var eventMonitor: Any?

    init(app: AppState) {
        self.app = app
        super.init(frame: .zero)
        ensureInstalled()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { ensureInstalled() } else { stop() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Attaches the local `.keyDown` monitor. Idempotent.
    func ensureInstalled() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let box = PlayerKeyEventBox(event: event)
            let consumed = MainActor.assumeIsolated { self?.handle(box.event) ?? false }
            return consumed ? nil : box.event
        }
    }

    func stop() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    /// Returns true when the event was handled and must be consumed.
    private func handle(_ event: NSEvent) -> Bool {
        guard let app, let window, event.window === window, window.attachedSheet == nil else {
            return false
        }
        // Menu/shortcut chords are not ours (⌘I Playback Info, ⇧⌘F stage,
        // ⇧⌘P PiP, ⌘[ Back, ⌘. Stop, navigation shortcuts).
        let flags = event.modifierFlags
        guard flags.intersection([.command, .control, .option]).isEmpty else { return false }
        guard let key = Self.shortcutKey(for: event) else { return false }
        guard let playback = app.playback else { return false }
        let context = PlayerKeyboardContext(
            playbackActive: playback.active,
            isPlayerOnTop: app.isPlayerOnTop,
            canMinimize: app.canToggleMiniPlayer && app.isPlayerOnTop,
            canRestore: app.canToggleMiniPlayer && !app.isPlayerOnTop,
            isTextInputFocused: Self.isTextInputFocused(window)
        )
        guard let action = PlayerKeyboardRouting.action(
            for: key,
            shift: flags.contains(.shift),
            context: context
        ) else {
            return false
        }
        if event.isARepeat, !PlayerKeyboardRouting.allowsKeyRepeat(action) {
            return true   // swallow the repeat without re-firing the action
        }
        // Keyboard activity also counts as chrome activity (the shared
        // activity monitor may run after this monitor sees the event).
        app.chromeActivity.noteActivity()
        perform(action, app: app, playback: playback)
        return true
    }

    private func perform(_ action: PlayerKeyboardAction,
                         app: AppState,
                         playback: PlaybackCoordinator) {
        switch action {
        case .togglePlayPause:
            playback.togglePlayPause()
        case .skipBackward5:
            playback.skip(by: -5)
        case .skipForward5:
            playback.skip(by: 5)
        case .skipBackward10:
            playback.skip(by: -10)
        case .skipForward10:
            playback.skip(by: 10)
        case .skipActiveMarker:
            playback.skipActiveMarker()
        case .cycleSubtitle:
            playback.cycleSubtitle()
        case .cycleAudio:
            playback.cycleAudioTrack()
        case .nextEpisode:
            playback.playNextEpisode()
        case .toggleMini:
            app.toggleMiniPlayer()
        }
    }

    /// Maps a key event to a hoisted shortcut key; `nil` passes the event to
    /// other handlers (e.g. `F`, `Esc`, navigation).
    static func shortcutKey(for event: NSEvent) -> PlayerShortcutKey? {
        switch event.keyCode {
        case 49: return .space
        case 123: return .leftArrow
        case 124: return .rightArrow
        default: break
        }
        guard let characters = event.charactersIgnoringModifiers?.lowercased(),
              characters.count == 1 else { return nil }
        switch characters {
        case "k": return .k
        case "p": return .p
        case "j": return .j
        case "l": return .l
        case "s": return .s
        case "c": return .c
        case "a": return .a
        case "n": return .n
        case "i": return .i
        default: return nil
        }
    }

    /// True when typing would go into a text input (field editor / text
    /// field); single-letter shortcuts must never steal typed characters.
    static func isTextInputFocused(_ window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }
}

private final class PlayerKeyEventBox: @unchecked Sendable {
    let event: NSEvent

    init(event: NSEvent) {
        self.event = event
    }
}
