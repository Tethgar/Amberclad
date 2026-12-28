import AppKit
import Observation
import PlaybackKit
import QuartzCore

/// Drives the Step 16 Dynamic Theater window edge (P1 optional, default off).
///
/// Owns the pure `DynamicTheaterWindowModel` on the main actor and executes
/// its actions against the single app window: shrinks the window's bottom edge
/// to the inline video viewport's bottom edge (1 pt crop) after a 2 s pointer
/// dwell over the video or outside the window. A collapsed window ignores the
/// pointer — the bottom-edge expansion gate was removed (user decision
/// 2026-12-27) — and re-expands only through the restore paths (preference
/// off, leaving inline, full screen, sheet attach, close/terminate) or the
/// video-visibility guard. The flag is gated by `DynamicTheaterGate`
/// (preference on + steady `.inline` + player route on top; PiP is NOT an
/// input — the window stays shrunk during PiP, user decision OQ2).
///
/// Side-effect boundary: only the `NSWindow` frame, the pinned inline page
/// height (`pinnedInlineHeight`, read by `PlayerPage`), and the recovery
/// marker in `UserDefaults.standard` are touched. The engine surface
/// (`AetherPlayerView`), the presentation model and all sync paths are never
/// involved; window frame changes never trigger an engine rebind or reload.
///
/// Flag-off inertness: when disarmed while expanded the controller holds no
/// timer, installs no window writes and writes no defaults (`setArmed(false)`
/// on an expanded model returns no actions; launch recovery only acts when a
/// recovery marker key exists).
///
/// Lifetime: owned by `AppState` for the app's lifetime. Teardown mirrors
/// `DisplayEnvironment`: `deinit` invalidates the timer and removes every
/// observer token (the timer is also invalidated on disarm-to-expanded,
/// window close and app terminate).
@MainActor
@Observable
final class DynamicTheaterWindowController {
    /// Current window phase (`.expanded` unless a shrink is in flight or held).
    private(set) var phase: DynamicTheaterWindowPhase = .expanded

    /// Frozen inline layout height in stage (window content) points while the
    /// window is shrinking/shrunk/expanding; `PlayerPage` lays out against it
    /// so the hero viewport never moves. Nil when expanded (natural layout).
    private(set) var pinnedInlineHeight: CGFloat?

    // MARK: - Private state

    @ObservationIgnored private weak var app: AppState?
    @ObservationIgnored private let defaults: UserDefaults = .standard
    @ObservationIgnored private var model = DynamicTheaterWindowModel()
    @ObservationIgnored private var isArmed = false
    @ObservationIgnored private weak var window: NSWindow?
    /// 30 Hz tick timer. `nonisolated(unsafe)` (same pattern as
    /// `DisplayEnvironment.observers`) so `deinit` can invalidate it:
    /// mutations happen only on the main actor and `deinit` is the last
    /// reference, so there is no concurrent access.
    @ObservationIgnored nonisolated(unsafe) private var timer: Timer?
    /// Notification tokens. `nonisolated(unsafe)` so `deinit` (nonisolated)
    /// can remove them: mutations happen only on the main actor and `deinit`
    /// is the last reference, so there is no concurrent access.
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var windowObserversInstalled = false
    @ObservationIgnored private var didAttemptLaunchRecovery = false

    /// Window constraints saved while shrunk (SwiftUI's `.frame(minHeight:)` +
    /// `.windowResizability(.contentMinSize)` may land on either property).
    @ObservationIgnored private var savedMinSize: NSSize?
    @ObservationIgnored private var savedContentMinSize: NSSize?
    @ObservationIgnored private var loweredTargetHeight: CGFloat?
    /// Frame autosave name removed while shrunk, reattached on expand.
    @ObservationIgnored private var savedAutosaveName: String?
    @ObservationIgnored private var lastNotifiedPhase: DynamicTheaterWindowPhase = .expanded
    @ObservationIgnored private var lastWindowFrame: CGRect = .zero
    @ObservationIgnored private var lastVideoScreenRect: CGRect?
    @ObservationIgnored private var lastCoveredCheck: (pointer: CGPoint, windowNumber: Int, time: TimeInterval, covered: Bool)?

    deinit {
        timer?.invalidate()
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Attach / wiring

    /// Called once from `AppState.init` (after `presentation` exists). Installs
    /// the app-terminate observer; the window observers and launch recovery
    /// wait until the monitor reports its host window.
    func attach(app: AppState) {
        self.app = app
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationWillTerminate() }
        }
        observers.append(token)
    }

    /// Reports the window hosting the stage overlay (monitor view attach /
    /// update). Scoped to the first window: a second window (if SwiftUI's
    /// WindowGroup ever opens one) is inert, matching the single-window
    /// assumptions elsewhere in the app.
    func windowDidBecomeAvailable(_ candidate: NSWindow?) {
        guard let candidate else { return }
        if let window {
            if window === candidate { return }
            return
        }
        window = candidate
        lastWindowFrame = candidate.frame
        installWindowObservers(for: candidate)
        runLaunchRecoveryOnce(on: candidate)
        // Arming can arrive before the window attaches (deferred gate update);
        // start the timer now if the controller is already armed.
        refreshTimer()
    }

    /// Arms/disarms Dynamic Theater. Called by the monitor from the pure gate.
    /// Disarming while shrunk restores the window non-animated; disarming
    /// while expanded is a no-op (no timer, no frame write, no defaults write).
    func setArmed(_ armed: Bool) {
        guard armed != isArmed else { return }
        isArmed = armed
        let actions = model.setArmed(armed, now: CACurrentMediaTime(), windowFrame: window?.frame)
        execute(actions)
        refreshTimer()
    }

    /// Called from `PlayerPresentationController.onWillLeaveInline` before the
    /// presentation model handles any intent that leaves the steady inline
    /// phase (minimize / full-screen stage / hide / pull gesture). Restores a
    /// collapsed window non-animated, unpins the page, and re-syncs the
    /// presentation stage bounds to the restored window content so the morph
    /// that follows captures its mini/fullscreen target rect from the
    /// expanded window. A no-op while expanded (flag-off inertness).
    func prepareForLeavingInline() {
        guard model.phase != .expanded || model.isSuspended else { return }
        isArmed = false
        let actions = model.setArmed(false, now: CACurrentMediaTime(), windowFrame: window?.frame)
        execute(actions)
        refreshTimer()
        if !actions.isEmpty {
            app?.presentation.syncStageBoundsToWindowContent()
        }
    }

    /// Compact one-line state for the Playback Info / Copy Diagnostics
    /// PRESENTATION block (never contains tokens or headers).
    var diagnosticSummary: String {
        var parts: [String] = []
        parts.append("preference=\(app?.playerPreferences.dynamicTheaterEnabled == true ? "on" : "off")")
        parts.append("armed=\(isArmed)")
        parts.append("phase=\(Self.phaseLabel(phase))")
        if let pinnedInlineHeight {
            parts.append(String(format: "pinned=%.0f", Double(pinnedInlineHeight)))
        } else {
            parts.append("pinned=—")
        }
        parts.append("window=\(Self.rectText(lastWindowFrame))")
        parts.append("video=\(lastVideoScreenRect.map(Self.rectText) ?? "—")")
        return parts.joined(separator: " ")
    }

    // MARK: - Timer (30 Hz only while armed or not expanded)

    private func refreshTimer() {
        let shouldRun = isArmed || model.phase != .expanded
        if shouldRun {
            guard timer == nil, window != nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if let timer {
            timer.invalidate()
            self.timer = nil
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard let window else {
            stopTimer()
            return
        }
        reapplyLoweredMinSizeIfNeeded()
        let now = CACurrentMediaTime()
        let frame = window.frame
        let video = videoScreenRect(in: window)
        lastWindowFrame = frame
        lastVideoScreenRect = video
        let pointer = NSEvent.mouseLocation
        let covered: Bool
        if let video {
            covered = pointerCoveredByForeignWindow(pointer, window: window, videoRect: video, now: now)
        } else {
            covered = false
        }
        let input = DynamicTheaterTickInput(
            now: now,
            windowFrame: frame,
            videoScreenRect: video,
            pointer: pointer,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            isArmed: isArmed,
            isWindowVisible: window.isVisible,
            isWindowMiniaturized: window.isMiniaturized,
            isWindowFullScreen: window.styleMask.contains(.fullScreen),
            hasAttachedSheet: window.attachedSheet != nil,
            pointerCoveredByForeignWindow: covered
        )
        execute(model.tick(input))
        refreshTimer()
    }

    // MARK: - Geometry

    /// The inline video viewport in screen coordinates: the presentation
    /// model's inline surface rect (stage top-left coordinates) converted
    /// through the stage container to window base coordinates and then to
    /// screen (bottom-left) coordinates. Nil unless the surface is steadily
    /// inline with valid geometry.
    private func videoScreenRect(in window: NSWindow) -> CGRect? {
        guard let app, let stage = app.presentation.stageContainer,
              stage.window === window,
              app.presentation.output.phase == .inline,
              let surface = app.presentation.output.surfaceRect else { return nil }
        let rect = surface.rect
        guard rect.width > 1, rect.height > 1 else { return nil }
        let rectInWindow = stage.convert(rect, to: nil)
        let rectInScreen = window.convertToScreen(rectInWindow)
        guard rectInScreen.width > 1, rectInScreen.height > 1 else { return nil }
        return rectInScreen
    }

    /// Pointer-over-foreign-window check, cached 0.25 s like SwifTube. Only
    /// evaluated when the pointer is over the page bands or the bottom
    /// boundary (the only places coverage matters). `CGWindowListCopyWindowInfo`
    /// returning an empty list (e.g. sandbox limits) degrades to "not covered".
    private func pointerCoveredByForeignWindow(_ pointer: CGPoint, window: NSWindow,
                                               videoRect: CGRect, now: TimeInterval) -> Bool {
        let expanded = model.expandedFrame ?? window.frame
        let overPage = DynamicTheaterGeometry.isPointerOverPage(
            pointer, expandedWindowFrame: expanded, videoScreenRect: videoRect
        )
        let nearBoundary = DynamicTheaterGeometry.isPointerNearBottomBoundary(
            pointer, expandedWindowFrame: expanded, videoScreenRect: videoRect
        )
        guard overPage || nearBoundary else { return false }
        if let cached = lastCoveredCheck,
           cached.windowNumber == window.windowNumber,
           abs(cached.pointer.x - pointer.x) < 1,
           abs(cached.pointer.y - pointer.y) < 1,
           now - cached.time < 0.25 {
            return cached.covered
        }
        let covered = Self.topWindowIsForeign(pointer: pointer, window: window)
        lastCoveredCheck = (pointer, window.windowNumber, now, covered)
        return covered
    }

    private static func topWindowIsForeign(pointer: CGPoint, window: NSWindow) -> Bool {
        let topWindowNumber = NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0)
        let ownedWindowNumbers = Set(NSApp.windows.map(\.windowNumber))
        guard topWindowNumber > 0,
              topWindowNumber != window.windowNumber,
              !ownedWindowNumbers.contains(topWindowNumber) else { return false }
        let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        let onScreenWindows: [DynamicTheaterGeometry.OnScreenWindow] = list.compactMap { info in
            guard let number = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? Int else { return nil }
            return DynamicTheaterGeometry.OnScreenWindow(
                windowNumber: number, ownerPID: Int32(pid)
            )
        }
        return DynamicTheaterGeometry.isPointerCoveredByForeignWindow(
            topWindowNumber: topWindowNumber,
            mainWindowNumber: window.windowNumber,
            ownedWindowNumbers: ownedWindowNumbers,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            onScreenWindows: onScreenWindows
        )
    }

    // MARK: - Action execution

    private func execute(_ actions: [DynamicTheaterAction]) {
        for action in actions {
            switch action {
            case .rememberExpandedFrame(let frame):
                if let values = DynamicTheaterWindowRecovery.encode(frame) {
                    defaults.set(values, forKey: DynamicTheaterWindowRecovery.pendingExpandedFrameKey)
                }
            case .clearRecoveryMarker:
                defaults.removeObject(forKey: DynamicTheaterWindowRecovery.pendingExpandedFrameKey)
            case .pinInlineHeight:
                guard pinnedInlineHeight == nil else { break }
                let height = currentStageHeight()
                if height > 1 {
                    pinnedInlineHeight = height
                    flushRootLayout()
                }
            case .unpinInlineHeight:
                if pinnedInlineHeight != nil {
                    pinnedInlineHeight = nil
                    flushRootLayout()
                }
            case .detachFrameAutosave:
                guard let window, savedAutosaveName == nil else { break }
                let name = window.frameAutosaveName
                if !name.isEmpty {
                    savedAutosaveName = name
                    window.setFrameAutosaveName("")
                }
            case .lowerMinSizeIfNeeded(let targetHeight):
                lowerMinSizeIfNeeded(targetHeight: targetHeight)
            case .setFrame(let frame, let animated):
                guard let window else { break }
                reapplyLoweredMinSizeIfNeeded()
                window.setFrame(frame, display: true, animate: animated)
                lastWindowFrame = window.frame
            case .restoreMinSize:
                restoreMinSize()
            case .reattachFrameAutosave(let save):
                reattachFrameAutosave(save: save)
            case .notifyPhase(let next):
                guard lastNotifiedPhase != next else { break }
                lastNotifiedPhase = next
                phase = next
                Log.note("dynamicTheater: phase=\(Self.phaseLabel(next))"
                    + " window=\(Self.rectText(lastWindowFrame))"
                    + " video=\(lastVideoScreenRect.map(Self.rectText) ?? "—")"
                    + " armed=\(isArmed)")
            }
        }
    }

    /// Freezes `PlayerPage`'s inline layout at the current stage height so
    /// the hero viewport stays put while the window's bottom edge moves.
    private func currentStageHeight() -> CGFloat {
        if let bounds = app?.presentation.stageContainer?.bounds, bounds.height > 1 {
            return bounds.height
        }
        return app?.presentation.stageSize.height ?? 0
    }

    /// Forces a synchronous SwiftUI layout pass so the pinned inline height
    /// (or its removal) is applied before the window frame changes.
    private func flushRootLayout() {
        guard let content = window?.contentView else { return }
        content.needsLayout = true
        content.layoutSubtreeIfNeeded()
    }

    /// Lowers whichever height constraint would clamp the shrink target:
    /// `minSize` and/or `contentMinSize` (SwiftUI's
    /// `.windowResizability(.contentMinSize)` can set either), saving the
    /// originals for `restoreMinSize`.
    private func lowerMinSizeIfNeeded(targetHeight: CGFloat) {
        guard let window else { return }
        let clamped = max(1, targetHeight)
        if clamped < window.minSize.height {
            if savedMinSize == nil { savedMinSize = window.minSize }
            window.minSize = NSSize(width: window.minSize.width, height: clamped)
        }
        if clamped < window.contentMinSize.height {
            if savedContentMinSize == nil { savedContentMinSize = window.contentMinSize }
            window.contentMinSize = NSSize(width: window.contentMinSize.width, height: clamped)
        }
        if savedMinSize != nil || savedContentMinSize != nil {
            loweredTargetHeight = clamped
        }
    }

    /// SwiftUI can reassert its `.frame(minWidth:minHeight:)` content minimum
    /// on a root-view layout pass triggered by the shrink itself; while the
    /// window is meant to stay collapsed, lower the constraint again before
    /// each frame write / tick so AppKit cannot clamp the target.
    private func reapplyLoweredMinSizeIfNeeded() {
        guard let window, let target = loweredTargetHeight else { return }
        if window.minSize.height > target {
            window.minSize = NSSize(width: window.minSize.width, height: target)
        }
        if window.contentMinSize.height > target {
            window.contentMinSize = NSSize(width: window.contentMinSize.width, height: target)
        }
    }

    private func restoreMinSize() {
        loweredTargetHeight = nil
        guard let window else {
            savedMinSize = nil
            savedContentMinSize = nil
            return
        }
        if let contentMin = savedContentMinSize {
            window.contentMinSize = contentMin
            savedContentMinSize = nil
        }
        if let minSize = savedMinSize {
            window.minSize = minSize
            savedMinSize = nil
        }
    }

    /// Reattaches the frame autosave name removed at shrink start. The frame
    /// is saved BEFORE reattaching because AppKit immediately restores the
    /// stored frame inside `setFrameAutosaveName(_:)` (same ordering as
    /// SwifTube). No-op when the window had no autosave name.
    private func reattachFrameAutosave(save: Bool) {
        guard let window, let name = savedAutosaveName, !name.isEmpty else {
            savedAutosaveName = nil
            return
        }
        if save { window.saveFrame(usingName: name) }
        window.setFrameAutosaveName(name)
        if save { window.saveFrame(usingName: name) }
        window.contentView?.layoutSubtreeIfNeeded()
        savedAutosaveName = nil
    }

    // MARK: - Window / app lifecycle

    private func installWindowObservers(for window: NSWindow) {
        guard !windowObserversInstalled else { return }
        windowObserversInstalled = true
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.willEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.willCloseNotification,
            NSWindow.willMiniaturizeNotification,
        ]
        for name in names {
            let token = center.addObserver(
                forName: name, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWindowNotification(name) }
            }
            observers.append(token)
        }
    }

    private func handleWindowNotification(_ name: Notification.Name) {
        guard let window else { return }
        let now = CACurrentMediaTime()
        switch name {
        case NSWindow.willEnterFullScreenNotification:
            execute(model.windowWillEnterFullScreen(now: now, windowFrame: window.frame))
            refreshTimer()
        case NSWindow.didExitFullScreenNotification:
            execute(model.windowDidExitFullScreen(now: now, windowFrame: window.frame))
            refreshTimer()
        case NSWindow.willCloseNotification:
            execute(model.windowWillClose(now: now, windowFrame: window.frame))
            stopTimer()
        case NSWindow.willMiniaturizeNotification:
            execute(model.windowWillMiniaturize(now: now, windowFrame: window.frame))
            refreshTimer()
        default:
            break
        }
    }

    private func applicationWillTerminate() {
        guard let window else {
            stopTimer()
            return
        }
        execute(model.appWillTerminate(now: CACurrentMediaTime(), windowFrame: window.frame))
        stopTimer()
    }

    // MARK: - Launch recovery

    /// Applies the pre-shrink recovery marker once when the monitor attaches
    /// to the window (equivalent to SwifTube's onAppear/first-key launch
    /// repair). No marker -> no writes at all (flag-off inertness).
    private func runLaunchRecoveryOnce(on window: NSWindow) {
        guard !didAttemptLaunchRecovery else { return }
        didAttemptLaunchRecovery = true
        let key = DynamicTheaterWindowRecovery.pendingExpandedFrameKey
        guard defaults.object(forKey: key) != nil else { return }
        let saved = DynamicTheaterWindowRecovery.decode(defaults.dictionary(forKey: key))
        let screens = NSScreen.screens.map(\.visibleFrame)
        let decision: DynamicTheaterWindowRecovery.LaunchDecision
        if let saved {
            decision = DynamicTheaterWindowRecovery.launchDecision(
                saved: saved, windowFrame: window.frame, visibleScreens: screens
            )
        } else {
            decision = DynamicTheaterWindowRecovery.launchDecision(
                saved: CGRect(x: 0, y: 0, width: 0, height: 0),
                windowFrame: window.frame, visibleScreens: screens
            )
        }
        switch decision {
        case .none:
            break
        case .clearInvalid:
            defaults.removeObject(forKey: key)
        case .apply(let frame, let needsMove):
            if needsMove {
                window.setFrame(frame, display: true, animate: false)
                lastWindowFrame = window.frame
            }
            let autosaveName = window.frameAutosaveName.isEmpty
                ? DynamicTheaterWindowRecovery.mainWindowAutosaveName
                : window.frameAutosaveName
            window.saveFrame(usingName: autosaveName)
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Logging helpers

    private static func phaseLabel(_ phase: DynamicTheaterWindowPhase) -> String {
        switch phase {
        case .expanded: return "expanded"
        case .shrinking: return "shrinking"
        case .shrunk: return "shrunk"
        case .expanding: return "expanding"
        }
    }

    private static func rectText(_ rect: CGRect) -> String {
        String(format: "x=%.1f y=%.1f w=%.1f h=%.1f",
               Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height))
    }
}
