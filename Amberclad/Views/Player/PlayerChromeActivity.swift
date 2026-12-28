import AppKit
import Observation
import PlaybackKit
import SwiftUI

/// Shared chrome auto-hide activity source for all player chrome families
/// (inline, full-screen stage) — Phase 5 Wave B Step 9.
///
/// One activity clock and one idle state are shared by every chrome view so
/// visibility rules are never duplicated as per-view timers. Pointer/keyboard/
/// scroll events and NSMenu tracking notifications feed this object; views
/// combine `isChromeVisible(playback:preferences:)` (the pure
/// `PlayerChromeVisibilityPolicy`) with the presentation output's chrome
/// opacity and hit-testing gate.
@MainActor
@Observable
final class PlayerChromeActivity {
    /// True once the pointer has been idle for `autoHideDelay` seconds while
    /// playback is active and nothing (menu / scrub / sheet) holds chrome.
    private(set) var isIdle = false
    /// True while an AppKit menu (audio / versions / subtitles / more) tracks.
    private(set) var isMenuTracking = false
    /// True while the scrub bar is being dragged.
    private(set) var isScrubbing = false

    @ObservationIgnored var autoHideDelay: TimeInterval =
        PlayerPreferences.defaults.autoHideChromeDelay
    @ObservationIgnored private var lastActivity: TimeInterval =
        ProcessInfo.processInfo.systemUptime
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var started = false

    // MARK: - Inputs

    /// Pointer/keyboard/scroll activity: resets the idle clock and reveals
    /// chrome on the next evaluation.
    func noteActivity(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastActivity = now
        if isIdle { isIdle = false }
    }

    /// Presentation changes (entering the full-screen stage, route
    /// changes) reveal chrome for a full delay window.
    func notePresentationChange() {
        noteActivity()
    }

    func setMenuTracking(_ active: Bool) {
        guard isMenuTracking != active else { return }
        isMenuTracking = active
        noteActivity()
    }

    func setScrubbing(_ active: Bool) {
        guard isScrubbing != active else { return }
        isScrubbing = active
        noteActivity()
    }

    /// Shared visibility of a player chrome family for the current moment.
    func isChromeVisible(playback: PlaybackCoordinator,
                         preferences: PlayerPreferences) -> Bool {
        let playbackActive = playback.isPlaying && !playback.isBuffering
            && playback.failure == nil && !playback.ended
        return PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: playbackActive,
            isMenuOpen: isMenuTracking,
            isScrubbing: isScrubbing,
            isPopoverOpen: playback.infoSheetRequested,
            isIdle: isIdle,
            autoHideDelay: preferences.autoHideChromeDelay
        )
    }

    // MARK: - Clock

    /// Starts the single shared idle timer (called from the monitor's attach).
    func start() {
        guard !started else { return }
        started = true
        lastActivity = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        started = false
        if isIdle { isIdle = false }
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        // Holding the mouse, dragging the scrubber, or a tracking menu /
        // popover keeps chrome awake and restarts the idle window when it ends.
        if NSEvent.pressedMouseButtons != 0 || isMenuTracking || isScrubbing {
            lastActivity = now
            if isIdle { isIdle = false }
            return
        }
        guard autoHideDelay > 0 else {
            if isIdle { isIdle = false }
            return
        }
        let idle = now - lastActivity >= autoHideDelay
        if idle != isIdle { isIdle = idle }
    }
}

// MARK: - Monitor

/// Hit-test-transparent monitor mounted once in the stage overlay that feeds
/// pointer/keyboard/scroll activity and menu tracking into the shared
/// `PlayerChromeActivity` and starts its single idle timer.
struct PlayerChromeActivityMonitor: NSViewRepresentable {
    let activity: PlayerChromeActivity
    let autoHideDelay: TimeInterval

    func makeNSView(context: Context) -> PlayerChromeActivityMonitorView {
        PlayerChromeActivityMonitorView(activity: activity, autoHideDelay: autoHideDelay)
    }

    func updateNSView(_ nsView: PlayerChromeActivityMonitorView, context: Context) {
        nsView.activity = activity
        nsView.autoHideDelay = autoHideDelay
        nsView.ensureInstalled()
    }

    static func dismantleNSView(_ nsView: PlayerChromeActivityMonitorView, coordinator: ()) {
        nsView.stop()
    }
}

@MainActor
final class PlayerChromeActivityMonitorView: NSView {
    weak var activity: PlayerChromeActivity?
    var autoHideDelay: TimeInterval {
        didSet { activity?.autoHideDelay = autoHideDelay }
    }

    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    init(activity: PlayerChromeActivity, autoHideDelay: TimeInterval) {
        self.activity = activity
        self.autoHideDelay = autoHideDelay
        super.init(frame: .zero)
        ensureInstalled()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Local `.mouseMoved` monitors only receive events when the window
            // accepts mouse-moved events (AppKit default is false).
            window?.acceptsMouseMovedEvents = true
            ensureInstalled()
        } else {
            stop()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Attaches the local event monitor, menu-tracking observers and the
    /// shared idle timer. Idempotent; also callable before window attachment.
    func ensureInstalled() {
        guard eventMonitor == nil else { return }
        activity?.autoHideDelay = autoHideDelay
        activity?.start()
        let events: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            let box = ChromeActivityEventBox(event: event)
            MainActor.assumeIsolated { self?.handle(box.event) }
            return box.event
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activity?.setMenuTracking(true) }
        })
        observers.append(center.addObserver(
            forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activity?.setMenuTracking(false) }
        })
    }

    func stop() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        activity?.stop()
    }

    private func handle(_ event: NSEvent) {
        guard let activity, let window, event.window === window else { return }
        activity.noteActivity()
    }
}

private final class ChromeActivityEventBox: @unchecked Sendable {
    let event: NSEvent

    init(event: NSEvent) {
        self.event = event
    }
}
