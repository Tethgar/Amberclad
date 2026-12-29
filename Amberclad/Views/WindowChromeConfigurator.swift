import AppKit
import SwiftUI

/// Ports SwifTube's native traffic-light padding (`SwifTubeApp.swift`
/// `WindowConfigurator`): the standard titlebar controls container is inset
/// from the top and left window edges by
/// `minimalChromeAnchorHeight / 2 - containerHeight / 2`, which is 5 pt for
/// SwiftTube's 42 pt top-bar anchor and 32 pt native container.
struct WindowChromeConfigurator: NSViewRepresentable {
    /// Window traffic lights are hidden while the player route is on screen
    /// (video playback chrome) and restored on every non-player route.
    var showsTrafficLights: Bool = true

    static let minimalChromeAnchorHeight: CGFloat = 42
    static let nativeTitlebarControlHeight: CGFloat = 32
    /// The app's baseline window minimum (previously supplied by the root
    /// SwiftUI frame; the configurator is now the sole baseline-minimum source
    /// because the non-flipped content container drops SwiftUI's derived
    /// window minimum).
    static let minimumWindowWidth: CGFloat = 540
    static let minimumWindowHeight: CGFloat = 360
    static let minimumWindowSize = NSSize(width: minimumWindowWidth, height: minimumWindowHeight)

    /// Clamps a frame up to the app's baseline minimum size, preserving its
    /// top edge and horizontal origin.
    static func frameClampedToMinimum(_ frame: CGRect) -> CGRect {
        let width = max(frame.width, minimumWindowWidth)
        let height = max(frame.height, minimumWindowHeight)
        guard width != frame.width || height != frame.height else { return frame }
        return CGRect(x: frame.minX, y: frame.maxY - height, width: width, height: height)
    }
    /// Native traffic lights end ~75 pt from the window's left edge after the
    /// 5 pt inset (three 16 pt buttons ending at 70 pt + 5 pt); the title-bar
    /// back button keeps an 8 pt gap after them.
    static let trafficLightTrailingEdge: CGFloat = 75
    /// Top-left title-bar hover region that reveals the hidden traffic lights
    /// on the player route (generous around the three 16pt buttons).
    static let trafficLightRevealWidth: CGFloat = 120
    static let titleBarBackLeading: CGFloat = trafficLightTrailingEdge + 8

    /// Native yellow (miniaturize) traffic-light geometry, ported from
    /// SwifTube's `AppWindowMetrics`: the miniaturize button is centered at
    /// x = 39 in the native 32 pt controls container, shifted right by the
    /// titlebar inset (5 pt for Amberclad's 42 pt anchor) -> center x = 44.
    static let nativeMiniaturizeButtonCenterX: CGFloat = 39
    static var trafficLightCenterX: CGFloat {
        nativeMiniaturizeButtonCenterX
            + max(0, minimalChromeAnchorHeight / 2 - nativeTitlebarControlHeight / 2)
    }

    func makeNSView(context: Context) -> ConfiguratorView {
        let view = ConfiguratorView()
        view.showsTrafficLights = showsTrafficLights
        DispatchQueue.main.async { view.configureWindow() }
        return view
    }

    func updateNSView(_ nsView: ConfiguratorView, context: Context) {
        // SwiftUI re-renders often; only nudge the container position rather
        // than rewriting window style each time.
        nsView.showsTrafficLights = showsTrafficLights
        nsView.refreshPosition()
    }

    static func dismantleNSView(_ nsView: ConfiguratorView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class ConfiguratorView: NSView {
        var showsTrafficLights = true
        nonisolated(unsafe) private var layoutObservers: [NSObjectProtocol] = []
        private weak var minSizeConfiguredWindow: NSWindow?
        /// Containers this view actually hid (main window titlebar controls
        /// and AppKit's native-full-screen helper container can both be
        /// resolved in different states); tracking identities prevents a
        /// stale single flag from skipping the restore after full-screen.
        private let hiddenTitlebarContainers = NSHashTable<NSView>.weakObjects()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeWindowLayout()
            configureWindow()
        }

        /// Passive background view: never intercept pointer/scroll/titlebar
        /// drag events bound for the SwiftUI content above.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            stopObserving()
        }

        func refreshPosition() {
            positionTitlebarControls()
        }

        nonisolated func stopObserving() {
            layoutObservers.forEach(NotificationCenter.default.removeObserver)
            layoutObservers.removeAll()
        }

        func configureWindow() {
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            // Dynamic Theater temporarily lowers minSize while collapsed. Seed
            // the baseline once per window (SwifTube `AppWindowMetrics`) so a
            // SwiftUI re-render cannot overwrite that temporary constraint.
            if minSizeConfiguredWindow !== window {
                window.minSize = WindowChromeConfigurator.minimumWindowSize
                window.contentMinSize = WindowChromeConfigurator.minimumWindowSize
                minSizeConfiguredWindow = window
            }
            let clamped = WindowChromeConfigurator.frameClampedToMinimum(window.frame)
            if clamped != window.frame {
                window.setFrame(clamped, display: true)
            }
            positionTitlebarControls()
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                // Dynamic Theater port: pin the SwiftUI host to the window's
                // content bounds so shrink/expand and user resizing never
                // leave an oversized hosted view behind. Reparenting the host
                // clears the AppKit-inferred window minimum, so re-seed the
                // baseline minSize immediately after installation (SwifTube
                // `AppWindowMetrics` parity).
                WindowContentViewContainer.installIfNeeded(on: window)
                if window.minSize.width < WindowChromeConfigurator.minimumWindowWidth
                    || window.minSize.height < WindowChromeConfigurator.minimumWindowHeight {
                    window.minSize = WindowChromeConfigurator.minimumWindowSize
                }
                if window.contentMinSize.width < WindowChromeConfigurator.minimumWindowWidth
                    || window.contentMinSize.height < WindowChromeConfigurator.minimumWindowHeight {
                    window.contentMinSize = WindowChromeConfigurator.minimumWindowSize
                }
                let clamped = WindowChromeConfigurator.frameClampedToMinimum(window.frame)
                if clamped != window.frame {
                    window.setFrame(clamped, display: true)
                }
                self?.minSizeConfiguredWindow = window
                self?.positionTitlebarControls()
            }
        }

        private func observeWindowLayout() {
            let center = NotificationCenter.default
            stopObserving()
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didChangeScreenNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ]
            for name in names {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.positionTitlebarControls()
                        if name == NSWindow.didExitFullScreenNotification
                            || name == NSWindow.didEnterFullScreenNotification {
                            // AppKit finishes moving the controls between
                            // windows shortly after the transition.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                                self?.positionTitlebarControls()
                            }
                        }
                    }
                }
                layoutObservers.append(token)
            }
        }

        private func positionTitlebarControls() {
            guard let window,
                  let titlebarView = window.standardWindowButton(.closeButton)?.superview,
                  let container = titlebarView.superview else { return }
            let containerHeight = container.frame.height > 0
                ? container.frame.height
                : WindowChromeConfigurator.nativeTitlebarControlHeight
            let inset = max(0, WindowChromeConfigurator.minimalChromeAnchorHeight / 2 - containerHeight / 2)
            let helperWindow = container.window
            let isFullScreenHelper = helperWindow != nil && helperWindow !== window
            let targetX: CGFloat
            let targetY: CGFloat
            if isFullScreenHelper, let helperWindow {
                targetX = 0
                targetY = max(0, helperWindow.frame.height - containerHeight)
            } else {
                targetX = inset
                targetY = window.frame.height - inset - containerHeight
            }
            if abs(container.frame.origin.x - targetX) > 0.5 {
                container.frame.origin.x = targetX
            }
            if abs(container.frame.origin.y - targetY) > 0.5 {
                container.frame.origin.y = targetY
            }
            applyTrafficLightVisibility(in: container, window: window)
        }

        /// Hides the native traffic lights (and disables their buttons) while
        /// the player route is showing video; restores them when leaving. Only
        /// views hidden by this method are restored, preserving AppKit's own
        /// native-full-screen titlebar helper behaviour otherwise.
        private func applyTrafficLightVisibility(in container: NSView, window: NSWindow) {
            let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            if showsTrafficLights {
                guard hiddenTitlebarContainers.contains(container) else { return }
                hiddenTitlebarContainers.remove(container)
                container.isHidden = false
                container.alphaValue = 1
                for type in buttonTypes {
                    window.standardWindowButton(type)?.isEnabled = true
                }
            } else {
                hiddenTitlebarContainers.add(container)
                container.isHidden = true
                container.alphaValue = 0
                for type in buttonTypes {
                    window.standardWindowButton(type)?.isEnabled = false
                }
            }
        }
    }
}
