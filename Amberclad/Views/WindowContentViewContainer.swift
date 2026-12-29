import AppKit
import SwiftUI

/// Ports SwifTube's window-content protection (`NonFlippedWindowContentView`
/// and `WindowContentViewContainer`, MIT): SwiftUI hosts window content in a
/// flipped AppKit view, and autoresizing alone can leave the hosting view
/// taller/wider than the window after Dynamic Theater shrink/expand cycles or
/// a programmatic size clamp. This container keeps the hosted SwiftUI view
/// rigidly pinned to the window's content bounds.
@MainActor
final class NonFlippedWindowContentView: NSView {
    private weak var hostedView: NSView?
    nonisolated(unsafe) private var layoutObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?
    nonisolated(unsafe) private var hostFrameObservation: NSKeyValueObservation?
    private var isFittingHost = false
    private var hostFitScheduled = false

    override var isFlipped: Bool { false }

    deinit {
        layoutObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        hostFrameObservation?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindowIfNeeded()
        scheduleHostFit()
    }

    func install(host: NSView) {
        removeLayoutObservers()
        hostFrameObservation?.invalidate()
        hostFrameObservation = nil
        host.removeFromSuperview()
        addSubview(host)
        hostedView = host
        host.autoresizingMask = [.width, .height]
        host.postsFrameChangedNotifications = true
        self.postsFrameChangedNotifications = true
        fitHostedViewToBounds()

        // KVO catches frame writes from SwiftUI even if the hosting view stops
        // posting AppKit frame-change notifications during a layout pass.
        hostFrameObservation = host.observe(\.frame, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.scheduleHostFit()
            }
        }

        let center = NotificationCenter.default
        // Observe the container itself so an AppKit/SwiftUI overshoot of the
        // window content view is corrected back to the window's content bounds.
        for target in [host, self] {
            layoutObservers.append(center.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: target,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleHostFit()
                }
            })
        }
        observeWindowIfNeeded()
    }

    private func observeWindowIfNeeded() {
        let current = window
        guard current !== observedWindow else {
            if current == nil { removeWindowObservers() }
            return
        }
        removeWindowObservers()
        observedWindow = current
        guard let current else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification,
        ]
        for name in names {
            windowObservers.append(center.addObserver(
                forName: name,
                object: current,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleHostFit()
                }
            })
        }
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        windowObservers.forEach(center.removeObserver)
        windowObservers.removeAll()
        observedWindow = nil
    }

    func fitHostedViewToBounds() {
        guard !isFittingHost else { return }
        isFittingHost = true
        defer { isFittingHost = false }
        clampContainerToWindowIfNeeded()
        guard let host = hostedView ?? subviews.first else { return }
        if !host.postsFrameChangedNotifications {
            host.postsFrameChangedNotifications = true
        }
        let target = bounds
        let needsFit = abs(host.frame.minX - target.minX) > 0.5
            || abs(host.frame.minY - target.minY) > 0.5
            || abs(host.frame.width - target.width) > 0.5
            || abs(host.frame.height - target.height) > 0.5
        guard needsFit else { return }
        host.frame = target
        host.autoresizingMask = [.width, .height]
    }

    /// Defensively keep the container from exceeding the window's content
    /// size; excess height in this non-flipped container clips the top of the
    /// SwiftUI layout.
    private func clampContainerToWindowIfNeeded() {
        guard let window else { return }
        let windowSize = window.frame.size
        let expected = window.contentRect(forFrameRect: window.frame).size
        let targetSize = NSSize(
            width: min(max(1, expected.width), max(1, windowSize.width)),
            height: min(max(1, expected.height), max(1, windowSize.height))
        )
        let oversized = frame.width > targetSize.width + 0.5
            || frame.height > targetSize.height + 0.5
            || bounds.width > targetSize.width + 0.5
            || bounds.height > targetSize.height + 0.5
        guard oversized else { return }
        frame = NSRect(origin: .zero, size: targetSize)
    }

    private func scheduleHostFit() {
        guard !hostFitScheduled else { return }
        hostFitScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hostFitScheduled = false
                self.fitHostedViewToBounds()
            }
        }
    }

    private func removeLayoutObservers() {
        let center = NotificationCenter.default
        layoutObservers.forEach(center.removeObserver)
        layoutObservers.removeAll()
    }

    override func layout() {
        super.layout()
        fitHostedViewToBounds()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitHostedViewToBounds()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        fitHostedViewToBounds()
    }
}

@MainActor
enum WindowContentViewContainer {
    static func installIfNeeded(on window: NSWindow) {
        if let container = window.contentView as? NonFlippedWindowContentView {
            container.fitHostedViewToBounds()
            return
        }
        guard let host = window.contentView else { return }
        let container = NonFlippedWindowContentView(frame: host.frame)
        container.wantsLayer = true
        container.autoresizingMask = [.width, .height]
        window.contentView = container
        container.install(host: host)
        container.fitHostedViewToBounds()
    }

    /// Watchdog hook used after external window-frame changes to verify the
    /// SwiftUI host still matches the window's content bounds.
    static func fitIfNeeded(on window: NSWindow?) {
        guard let container = window?.contentView as? NonFlippedWindowContentView else { return }
        container.fitHostedViewToBounds()
    }
}
