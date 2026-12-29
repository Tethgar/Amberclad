import AppKit
import Observation
import PlaybackKit
import QuartzCore

/// Drives the Step 16 Dynamic Theater window edge (P1 optional, default off).
///
/// Owns the pure `DynamicTheaterWindowModel` on the main actor and executes
/// its actions against the single app window: immediately shrinks the window's
/// bottom edge to the inline video viewport's bottom edge (1 pt crop, or exact
/// video height while Aspect Ratio Lock is on) once playback has started and
/// the player route is steadily inline (user decision 2026-12-28: no dwell
/// timer and no pointer/cursor check). A collapsed window ignores the pointer
/// (user decision 2026-12-27) and re-expands only through the restore paths
/// (preference off, leaving inline / starting a mini-player gesture, full
/// screen, sheet attach, close/terminate) or the video-visibility guard. The
/// flag is gated by `DynamicTheaterGate` (preference on + first frame ready +
/// steady `.inline` + player route on top; PiP is NOT an input — the window
/// stays shrunk during PiP, user decision OQ2).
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
    @ObservationIgnored private var launchRecoveryRanWhileKey = false

    /// Window constraints saved while shrunk (SwiftUI's `.frame(minHeight:)` +
    /// `.windowResizability(.contentMinSize)` may land on either property).
    @ObservationIgnored private var savedMinSize: NSSize?
    @ObservationIgnored private var savedContentMinSize: NSSize?
    @ObservationIgnored private var loweredTargetHeight: CGFloat?
    @ObservationIgnored private var loweredTargetWidth: CGFloat?
    /// Frame autosave name removed while shrunk, reattached on expand.
    @ObservationIgnored private var savedAutosaveName: String?
    @ObservationIgnored private var lastNotifiedPhase: DynamicTheaterWindowPhase = .expanded
    @ObservationIgnored private var lastWindowFrame: CGRect = .zero
    @ObservationIgnored private var lastVideoScreenRect: CGRect?
    /// Active window aspect ratio while the QuickTime-style resize lock is
    /// engaged (nil when unlocked); applied only while settled shrunk.
    @ObservationIgnored private var lockedAspectRatio: CGFloat?
    @ObservationIgnored private var aspectConstraintApplied = false
    /// Suppresses the video-visibility restore guard for a short grace
    /// window after a user live resize ends while SwiftUI's measured video
    /// rect catches up with the new window geometry.
    @ObservationIgnored private var liveResizeGraceDeadline: TimeInterval = 0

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
        // Match SwifTube's RootView.onAppear: attempt launch recovery once the
        // hosting window exists (deferred out of the current view update).
        DispatchQueue.main.async { [weak self, weak candidate] in
            guard let self, let candidate else { return }
            self.attemptLaunchRecovery(on: candidate, fromKeyEvent: false)
        }
        // Arming can arrive before the window attaches (deferred gate update);
        // start the timer now if the controller is already armed.
        refreshTimer()
    }

    /// Current armed state for the monitor bridge's de-duplication check.
    var isCurrentlyArmed: Bool { isArmed }

    /// Arms/disarms Dynamic Theater. Called by the monitor from the pure gate.
    /// Disarming while shrunk restores the window non-animated; disarming
    /// while expanded is a no-op (no timer, no frame write, no defaults write).
    func setArmed(_ armed: Bool) {
        guard armed != isArmed else { return }
        isArmed = armed
        let actions = model.setArmed(armed, now: CACurrentMediaTime(), windowFrame: window?.frame)
        execute(actions)
        maintainAspectLock()
        refreshTimer()
    }

    /// Called from `PlayerPresentationController.onWillLeaveInline` before the
    /// presentation model handles any intent that leaves the steady inline
    /// phase (minimize / full-screen stage / hide / pull-to-minimize gesture).
    /// Always disarms immediately so an immediate-shrink tick cannot resize
    /// the window mid-gesture or mid-transition, restores a collapsed window
    /// non-animated, unpins the page, and re-syncs the presentation stage
    /// bounds to the restored window content so the morph that follows
    /// captures its mini/fullscreen target rect from the expanded window.
    func prepareForLeavingInline() {
        isArmed = false
        let actions = model.setArmed(false, now: CACurrentMediaTime(), windowFrame: window?.frame)
        execute(actions)
        maintainAspectLock()
        refreshTimer()
        if !actions.isEmpty {
            app?.presentation.syncStageBoundsToWindowContent()
        }
        // If the presentation model ignored the leave-inline intent (e.g. an
        // unmeasured morph guard) and stayed steady inline, fall back to armed
        // on the next runloop turn so the controller never latches disarmed.
        // Normal gestures have already moved out of `.inline` by then.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.rearmIfStillEligible() }
        }
    }

    private func rearmIfStillEligible() {
        guard !isArmed, let app, app.playerPreferences.dynamicTheaterEnabled,
              app.isPlayerOnTop, app.presentation.output.phase == .inline,
              let playback = app.playback, playback.firstFrameReady else { return }
        setArmed(true)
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
        let lockOn = app?.playerPreferences.aspectRatioLockEnabled == true
        parts.append("aspectLock=\(lockOn ? "on" : "off")")
        if let lockedAspectRatio {
            parts.append(String(format: "aspect=%.3f", Double(lockedAspectRatio)))
        } else {
            parts.append("aspect=—")
        }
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
        let lockEnabled = app?.playerPreferences.aspectRatioLockEnabled ?? false
        let input = DynamicTheaterTickInput(
            now: now,
            windowFrame: frame,
            videoScreenRect: video,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            isArmed: isArmed,
            isWindowVisible: window.isVisible,
            isWindowMiniaturized: window.isMiniaturized,
            isWindowFullScreen: window.styleMask.contains(.fullScreen),
            hasAttachedSheet: window.attachedSheet != nil,
            aspectRatioLockEnabled: lockEnabled,
            isWindowLiveResize: window.inLiveResize || now < liveResizeGraceDeadline
        )
        execute(model.tick(input))
        maintainAspectLock()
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
                WindowContentViewContainer.fitIfNeeded(on: window)
            case .restoreMinSize:
                clearAspectLock(on: window)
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
                if next == .shrunk {
                    maintainAspectLock()
                }
                if next == .shrunk || next == .expanded {
                    WindowContentViewContainer.fitIfNeeded(on: window)
                }
            }
        }
    }

    // MARK: - QuickTime-style aspect-ratio lock

    /// Keeps the AppKit window aspect constraint in sync with the current
    /// shrink phase and the player-chrome toggle. Active only while settled
    /// shrunk with Dynamic Theater armed; cleared before every restore frame.
    private func maintainAspectLock() {
        guard let window else { return }
        let lockEnabled = app?.playerPreferences.aspectRatioLockEnabled ?? false
        let active = DynamicTheaterAspectLock.isActive(
            phase: phase, gateArmed: isArmed, lockEnabled: lockEnabled
        )
        if active {
            let ratio = lockedAspectRatio ?? currentVideoAspect(in: window)
            guard let ratio else { return }
            if lockedAspectRatio == nil {
                lockedAspectRatio = ratio
                applyAspectConstraint(ratio, to: window)
                normalizeFrameIfNeeded(ratio, on: window)
                logAspectLock(active: true, ratio: ratio)
            } else {
                reassertAspectConstraint(ratio, on: window)
            }
        } else if lockedAspectRatio != nil {
            clearAspectLock(on: window)
        }
    }

    private func currentVideoAspect(in window: NSWindow) -> CGFloat? {
        if let current = videoScreenRect(in: window),
           let ratio = DynamicTheaterAspectLock.aspectRatio(videoScreenRect: current) {
            return ratio
        }
        if let last = lastVideoScreenRect,
           let ratio = DynamicTheaterAspectLock.aspectRatio(videoScreenRect: last) {
            return ratio
        }
        return nil
    }

    private func applyAspectConstraint(_ ratio: CGFloat, to window: NSWindow) {
        window.contentAspectRatio = .zero
        window.aspectRatio = NSSize(width: ratio, height: 1)
        aspectConstraintApplied = true
    }

    private func reassertAspectConstraint(_ ratio: CGFloat, on window: NSWindow) {
        let desired = NSSize(width: ratio, height: 1)
        let current = window.aspectRatio
        // SwiftUI can reassert its own resizability after a layout pass;
        // reinstall the ratio if it was cleared or changed externally.
        if !aspectConstraintApplied
            || abs(current.width - desired.width) > 0.001
            || abs(current.height - desired.height) > 0.001 {
            applyAspectConstraint(ratio, to: window)
        }
    }

    private func normalizeFrameIfNeeded(_ ratio: CGFloat, on window: NSWindow) {
        let current = window.frame
        guard current.width > 1, current.height > 1 else { return }
        let normalized = DynamicTheaterAspectLock.normalizedFrame(
            current,
            aspectRatio: ratio,
            minimumHeight: DynamicTheaterTiming.minimumShrinkHeight
        )
        guard abs(normalized.width - current.width) > 0.5
                || abs(normalized.height - current.height) > 0.5
                || abs(normalized.minY - current.minY) > 0.5 else { return }
        reapplyLoweredMinSizeIfNeeded()
        window.setFrame(normalized, display: true)
        lastWindowFrame = window.frame
        WindowContentViewContainer.fitIfNeeded(on: window)
    }

    private func clearAspectLock(on window: NSWindow?) {
        let wasLocked = lockedAspectRatio != nil
        lockedAspectRatio = nil
        if aspectConstraintApplied {
            aspectConstraintApplied = false
            if let window {
                window.aspectRatio = .zero
                window.resizeIncrements = NSSize(width: 1, height: 1)
            }
        }
        reapplyLoweredMinSizeIfNeeded()
        if wasLocked {
            logAspectLock(active: false, ratio: nil)
        }
    }

    private func logAspectLock(active: Bool, ratio: CGFloat?) {
        let ratioText = ratio.map { String(format: "%.3f", Double($0)) } ?? "—"
        Log.note("dynamicTheater: aspectLock=\(active ? "on" : "off")"
            + " ratio=\(ratioText)"
            + " phase=\(Self.phaseLabel(phase))"
            + " window=\(Self.rectText(window?.frame ?? lastWindowFrame))")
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

    /// Lowest width allowed while shrunk: matches the app's root window
    /// minimum width so QuickTime-style scaling cannot collapse the window
    /// below the app's normal minimum width.
    private static var minimumShrunkWindowWidth: CGFloat {
        WindowChromeConfigurator.minimumWindowWidth
    }

    /// Lowers whichever size constraints would clamp the shrunk window:
    /// `minSize` and/or `contentMinSize` (SwiftUI's
    /// `.windowResizability(.contentMinSize)` can set either), saving the
    /// originals for `restoreMinSize`. The width floor stays at the app's
    /// minimum width; the height floor opens to the Dynamic Theater minimum
    /// so the shrunk window can be scaled down while aspect-locked.
    private func lowerMinSizeIfNeeded(targetHeight: CGFloat) {
        guard let window else { return }
        let targetMinHeight = min(max(1, targetHeight), DynamicTheaterTiming.minimumShrinkHeight)
        let targetMinWidth = max(
            window.minSize.width,
            window.contentMinSize.width,
            Self.minimumShrunkWindowWidth
        )
        if targetMinHeight < window.minSize.height || window.minSize.width < targetMinWidth {
            if savedMinSize == nil { savedMinSize = window.minSize }
            window.minSize = NSSize(width: max(window.minSize.width, targetMinWidth),
                                    height: targetMinHeight)
        }
        if targetMinHeight < window.contentMinSize.height
            || window.contentMinSize.width < targetMinWidth {
            if savedContentMinSize == nil { savedContentMinSize = window.contentMinSize }
            window.contentMinSize = NSSize(width: max(window.contentMinSize.width, targetMinWidth),
                                           height: targetMinHeight)
        }
        if savedMinSize != nil || savedContentMinSize != nil {
            loweredTargetHeight = targetMinHeight
            loweredTargetWidth = targetMinWidth
        }
    }

    /// SwiftUI can reassert its `.frame(minWidth:minHeight:)` content minimum
    /// on a root-view layout pass triggered by the shrink itself; while the
    /// window is meant to stay collapsed, lower the constraint again before
    /// each frame write / tick so AppKit cannot clamp the target.
    private func reapplyLoweredMinSizeIfNeeded() {
        guard let window, let targetHeight = loweredTargetHeight else { return }
        let targetWidth = loweredTargetWidth ?? Self.minimumShrunkWindowWidth
        // AppKit's aspect-ratio live resize enforces the minimum height and
        // derives width from the ratio, so keep the height floor at least the
        // height corresponding to the minimum width while locked.
        let ratioMinHeight = lockedAspectRatio.map { targetWidth / $0 } ?? 0
        let effectiveHeight = max(targetHeight, ratioMinHeight)
        if abs(window.minSize.height - effectiveHeight) > 0.5
            || window.minSize.width < targetWidth {
            window.minSize = NSSize(width: max(window.minSize.width, targetWidth),
                                    height: effectiveHeight)
        }
        if abs(window.contentMinSize.height - effectiveHeight) > 0.5
            || window.contentMinSize.width < targetWidth {
            window.contentMinSize = NSSize(width: max(window.contentMinSize.width, targetWidth),
                                           height: effectiveHeight)
        }
    }

    private func restoreMinSize() {
        loweredTargetHeight = nil
        loweredTargetWidth = nil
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
        WindowContentViewContainer.fitIfNeeded(on: window)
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
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didBecomeKeyNotification,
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
            maintainAspectLock()
            refreshTimer()
        case NSWindow.didEndLiveResizeNotification:
            liveResizeGraceDeadline = now + 0.25
        case NSWindow.didBecomeKeyNotification:
            // SwifTube parity: retry the launch recovery on first key if the
            // earlier availability attempt ran before the window was key and
            // the marker is still pending.
            attemptLaunchRecovery(on: window, fromKeyEvent: true)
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

    /// Applies the pre-shrink recovery marker once the window becomes
    /// available (deferred; SwifTube's `onAppear` path). A first-key
    /// notification retries once if that first attempt ran before the window
    /// was key and the marker is still pending (SwifTube's `didBecomeKey`
    /// path). No marker -> no writes at all (flag-off inertness).
    private func attemptLaunchRecovery(on window: NSWindow, fromKeyEvent: Bool) {
        let key = DynamicTheaterWindowRecovery.pendingExpandedFrameKey
        if didAttemptLaunchRecovery {
            guard fromKeyEvent, window.isKeyWindow, !launchRecoveryRanWhileKey,
                  defaults.object(forKey: key) != nil else { return }
        } else {
            didAttemptLaunchRecovery = true
        }
        if window.isKeyWindow { launchRecoveryRanWhileKey = true }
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
            let target = WindowChromeConfigurator.frameClampedToMinimum(frame)
            if needsMove || target != frame {
                window.setFrame(target, display: true, animate: false)
                WindowContentViewContainer.fitIfNeeded(on: window)
                lastWindowFrame = window.frame
            }
            let autosaveName = window.frameAutosaveName.isEmpty
                ? DynamicTheaterWindowRecovery.mainWindowAutosaveName
                : window.frameAutosaveName
            window.saveFrame(usingName: autosaveName)
            defaults.removeObject(forKey: key)
            Log.note("dynamicTheater: launchRecovery applied frame=\(Self.rectText(window.frame))")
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
