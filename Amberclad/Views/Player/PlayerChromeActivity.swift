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
    @ObservationIgnored private weak var cursorView: PlayerChromeActivityMonitorView?

    // MARK: - Inputs

    /// Pointer/keyboard/scroll activity: resets the idle clock and reveals
    /// chrome on the next evaluation.
    func noteActivity(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastActivity = now
        if isIdle { isIdle = false }
        cursorView?.reevaluateCursor()
    }

    /// Presentation changes (entering the full-screen stage, route
    /// changes) reveal chrome for a full delay window.
    func notePresentationChange() {
        noteActivity()
    }

    func registerCursorView(_ view: PlayerChromeActivityMonitorView) {
        cursorView = view
        view.reevaluateCursor()
    }

    func unregisterCursorView(_ view: PlayerChromeActivityMonitorView) {
        if cursorView === view { cursorView = nil }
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
        defer { cursorView?.cursorActivityTick() }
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
    let app: AppState

    func makeNSView(context: Context) -> PlayerChromeActivityMonitorView {
        PlayerChromeActivityMonitorView(
            activity: activity, autoHideDelay: autoHideDelay, app: app
        )
    }

    func updateNSView(_ nsView: PlayerChromeActivityMonitorView, context: Context) {
        nsView.activity = activity
        nsView.autoHideDelay = autoHideDelay
        nsView.app = app
        nsView.ensureInstalled()
        nsView.reevaluateCursor()
    }

    static func dismantleNSView(_ nsView: PlayerChromeActivityMonitorView, coordinator: ()) {
        nsView.stop()
    }
}

@MainActor
final class PlayerChromeActivityMonitorView: NSView {
    weak var activity: PlayerChromeActivity?
    weak var app: AppState?
    var autoHideDelay: TimeInterval {
        didSet {
            activity?.autoHideDelay = autoHideDelay
            reevaluateCursor()
        }
    }

    nonisolated(unsafe) private var eventMonitor: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var cursorHidden = false
    private var lastMouseLocation: NSPoint?

    // The exact native menu-bar reveal threshold is not public. Keep a
    // conservative screen-top band visible so the system reveal UI always
    // retains a pointer; the windowed traffic-light band matches RootView.
    private static let windowTopRevealHeight: CGFloat = 36
    private static let nativeMenuBarRevealHeight: CGFloat = 42

    init(activity: PlayerChromeActivity, autoHideDelay: TimeInterval, app: AppState) {
        self.activity = activity
        self.autoHideDelay = autoHideDelay
        self.app = app
        super.init(frame: .zero)
        ensureInstalled()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        // `dismantleNSView` and view detachment perform the full actor-isolated
        // stop. This nonisolated safety net only balances AppKit resources if
        // a view is ever released without that path.
        if cursorHidden { NSCursor.unhide() }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            // Local `.mouseMoved` monitors only receive events when the window
            // accepts mouse-moved events (AppKit default is false).
            window?.acceptsMouseMovedEvents = true
            ensureInstalled()
            reevaluateCursor()
        } else {
            stop()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Attaches the local event monitor, menu/activity observers and the
    /// shared idle timer. Idempotent; also callable before window attachment.
    func ensureInstalled() {
        activity?.registerCursorView(self)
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
        observers.append(center.addObserver(
            forName: NSApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreAfterLifecycleChange() }
        })
        observers.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.activity?.notePresentationChange()
                self?.reevaluateCursor()
            }
        })
        observers.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreCursor() }
        })
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let objectID = (notification.object as? NSWindow).map { ObjectIdentifier($0) }
                MainActor.assumeIsolated {
                    guard let self, let objectID,
                          self.isHostWindowNotification(objectID: objectID) else { return }
                    self.restoreAfterLifecycleChange()
                }
            })
        }
        for name in [
            NSWindow.willEnterFullScreenNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let objectID = (notification.object as? NSWindow).map { ObjectIdentifier($0) }
                MainActor.assumeIsolated {
                    guard let self, let objectID,
                          self.isHostWindowNotification(objectID: objectID) else { return }
                    self.restoreAfterLifecycleChange()
                }
            })
        }
        for name in [
            NSWindow.didResizeNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let objectID = (notification.object as? NSWindow).map { ObjectIdentifier($0) }
                MainActor.assumeIsolated {
                    guard let self, let objectID,
                          self.isHostWindowNotification(objectID: objectID) else { return }
                    self.reevaluateCursor()
                }
            })
        }
        observers.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let objectID = (notification.object as? NSWindow).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                guard let self, let objectID,
                      self.isHostWindowNotification(objectID: objectID) else { return }
                self.restoreCursor()
            }
        })
    }

    func stop() {
        activity?.unregisterCursorView(self)
        restoreCursor()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        lastMouseLocation = nil
        activity?.stop()
    }

    /// Re-evaluates cursor visibility from the same activity clock that drives
    /// chrome. The timer also notices pointer movement while the cursor is
    /// hidden, when SwiftUI hover callbacks may no longer arrive.
    func cursorActivityTick() {
        let location = NSEvent.mouseLocation
        let moved = lastMouseLocation.map {
            $0.x != location.x || $0.y != location.y
        } ?? false
        lastMouseLocation = location
        if moved, NSApp.isActive, let window, pointerInWindow(window) {
            activity?.noteActivity()
        }
        reevaluateCursor()
    }

    /// Hides the cursor only for steady inline/full-screen playback with hidden
    /// chrome and the pointer over the live video rect. Every other state restores
    /// the cursor, including loading, pause, mini, transitions and app deactivation.
    func reevaluateCursor() {
        guard let app, let activity, let window,
              NSApp.isActive, window.isVisible, window.isKeyWindow,
              !window.isMiniaturized, window.occlusionState.contains(.visible),
              window.attachedSheet == nil, app.phase == .ready,
              let playback = app.playback
        else {
            setCursorHidden(false)
            return
        }
        let output = app.presentation.output
        let playbackActive = playback.active && playback.firstFrameReady
            && playback.isPlaying && !playback.isBuffering
            && playback.failure == nil && !playback.ended
        let chromeVisible = activity.isChromeVisible(
            playback: playback, preferences: app.playerPreferences
        )
        let shouldHide = PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: playbackActive,
            chromeVisible: chromeVisible,
            pointerOverVideo: pointerOverVideo(app: app, window: window),
            isPlayerOnTop: app.isPlayerOnTop,
            phase: output.phase,
            isPiPActive: playback.isPiPActive,
            isSeeking: playback.isSeeking
        )
        setCursorHidden(shouldHide)
    }

    private func handle(_ event: NSEvent) {
        guard let activity, let window else {
            reevaluateCursor()
            return
        }
        lastMouseLocation = NSEvent.mouseLocation
        // Native full screen can route pointer events through a helper window;
        // use the actual screen pointer to recognize activity in our window.
        let fullScreenPointer = window.styleMask.contains(.fullScreen)
            && pointerInWindow(window)
        if NSApp.isActive && (event.window === window || fullScreenPointer) {
            activity.noteActivity()
        }
        reevaluateCursor()
    }

    private func pointerInWindow(_ window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let contentPoint = content.convert(windowPoint, from: nil)
        return content.bounds.contains(contentPoint)
    }

    /// Converts the presentation's top-left stage rect into screen coordinates,
    /// matching `miniRestoreRectInWindow()` and avoiding flipped-coordinate
    /// errors. The optional reveal rect is excluded so traffic lights and the
    /// native menu-bar hover strip remain usable with a visible cursor.
    private func pointerOverVideo(app: AppState, window: NSWindow) -> Bool {
        guard let stage = app.presentation.stageContainer,
              stage.window === window,
              let surface = app.presentation.output.surfaceRect,
              app.presentation.output.surfaceOpacity > 0.001,
              surface.rect.width > 1, surface.rect.height > 1
        else { return false }
        let videoRectInScreen = window.convertToScreen(stage.convert(surface.rect, to: nil))
        guard videoRectInScreen.width > 1, videoRectInScreen.height > 1 else { return false }
        let topRevealRect: CGRect?
        if window.styleMask.contains(.fullScreen) {
            guard let screen = window.screen else { return false }
            let height = Self.nativeMenuBarRevealHeight
            topRevealRect = CGRect(
                x: screen.frame.minX,
                y: screen.frame.maxY - height,
                width: screen.frame.width,
                height: height
            )
        } else if let content = window.contentView {
            let height = min(Self.windowTopRevealHeight, content.bounds.height)
            let width = min(WindowChromeConfigurator.trafficLightRevealWidth, content.bounds.width)
            let revealInContent = CGRect(
                x: content.bounds.minX,
                y: content.bounds.maxY - height,
                width: width,
                height: height
            )
            topRevealRect = window.convertToScreen(content.convert(revealInContent, to: nil))
        } else {
            topRevealRect = nil
        }
        return PlayerCursorVisibilityPolicy.isPointerOverLiveVideo(
            pointer: NSEvent.mouseLocation,
            videoRect: videoRectInScreen,
            topRevealRect: topRevealRect
        )
    }

    private func isHostWindowNotification(objectID: ObjectIdentifier) -> Bool {
        guard let window else { return false }
        return ObjectIdentifier(window) == objectID
    }

    /// `NSCursor.hide()` and `unhide()` are cursor-stack operations, so every
    /// hide is paired with exactly one unhide and teardown always restores.
    private func setCursorHidden(_ hidden: Bool) {
        guard cursorHidden != hidden else { return }
        if hidden {
            NSCursor.hide()
        } else {
            NSCursor.unhide()
        }
        cursorHidden = hidden
    }

    /// Lifecycle transitions reveal chrome for a fresh delay window and force
    /// the cursor visible, preventing a queued tick from re-hiding it while the
    /// window is closing, minimizing, deactivating, or changing full-screen state.
    private func restoreAfterLifecycleChange() {
        activity?.notePresentationChange()
        restoreCursor()
    }

    private func restoreCursor() {
        setCursorHidden(false)
    }
}

private final class ChromeActivityEventBox: @unchecked Sendable {
    let event: NSEvent

    init(event: NSEvent) {
        self.event = event
    }
}
