import AppKit
import SwiftUI

/// Reference-counts the window-level `acceptsMouseMovedEvents` flag so the
/// title-bar hover monitor (and future monitors) never restore an older
/// `false` while another observer still needs mouse-moved delivery.
/// Ported from SwifTube `InputMonitors.swift`.
@MainActor
final class WindowMouseMovedObservation {
    private struct State {
        let window: NSWindow
        let previous: Bool
        var count: Int
    }
    private static var states: [ObjectIdentifier: State] = [:]
    private var observedWindowID: ObjectIdentifier?

    func attach(to window: NSWindow?) {
        guard let window else {
            detach()
            return
        }
        let id = ObjectIdentifier(window)
        guard observedWindowID != id else { return }
        detach()
        observedWindowID = id
        if var state = Self.states[id] {
            state.count += 1
            Self.states[id] = state
        } else {
            let previous = window.acceptsMouseMovedEvents
            window.acceptsMouseMovedEvents = true
            Self.states[id] = State(window: window, previous: previous, count: 1)
        }
    }

    func detach() {
        guard let id = observedWindowID else { return }
        observedWindowID = nil
        guard var state = Self.states[id] else { return }
        state.count -= 1
        if state.count <= 0 {
            state.window.acceptsMouseMovedEvents = state.previous
            Self.states.removeValue(forKey: id)
        } else {
            Self.states[id] = state
        }
    }
}

/// Tracks whether the pointer is in the title-bar band. Hidden pills (Back,
/// Search) reveal while hovering near the top of the window; once revealed,
/// the band expands while the search results panel is active so the pointer
/// can travel from the field onto its suggestions. Ported from SwifTube
/// `SwifTubeApp.swift` `TopAreaHoverMonitor`.
struct TopAreaHoverMonitor: NSViewRepresentable {
    /// Grace period for the pointer to move from the top strip down onto a
    /// search result or other revealed chrome before the pills hide again.
    nonisolated static let hideDelay: TimeInterval = 0.35

    let restBand: CGFloat
    let revealedBand: CGFloat
    let isEnabled: Bool
    /// When set, only this leading slice of the top band counts as hovered
    /// (used on the player route so only the top-left traffic-light region
    /// reveals the hidden window controls).
    var revealWidth: CGFloat? = nil
    @Binding var hovering: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onExit = { [weak coordinator = context.coordinator] in
            MainActor.assumeIsolated {
                coordinator?.pointerExited()
            }
        }
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        let wasEnabled = context.coordinator.parent.isEnabled
        let oldRevealWidth = context.coordinator.parent.revealWidth
        context.coordinator.parent = self
        let coordinator = context.coordinator
        if !isEnabled {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { coordinator.hideImmediately() }
            }
        } else if !wasEnabled || oldRevealWidth != revealWidth {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { coordinator.recheckPointer() }
            }
        }
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: Coordinator) {
        coordinator.detach()
        MainActor.assumeIsolated { nsView.releaseObservation() }
    }

    final class MonitorView: NSView {
        var onExit: (() -> Void)?
        private var trackingArea: NSTrackingArea?
        private let mouseObservation = WindowMouseMovedObservation()

        func releaseObservation() {
            mouseObservation.detach()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            mouseObservation.attach(to: window)
        }

        deinit {
            let observation = mouseObservation
            if Thread.isMainThread {
                MainActor.assumeIsolated { observation.detach() }
            } else {
                Task { @MainActor in observation.detach() }
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseExited(with event: NSEvent) {
            onExit?()
        }
    }

    @MainActor
    final class Coordinator {
        var parent: TopAreaHoverMonitor
        private var isRevealed = false
        private weak var view: MonitorView?
        nonisolated(unsafe) private var monitor: Any?
        private var hideWorkItem: DispatchWorkItem?

        init(parent: TopAreaHoverMonitor) {
            self.parent = parent
        }

        func attach(to view: MonitorView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handle(event)
                }
                return event
            }
        }

        func detach() {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) {
            guard let view, let window = view.window else { return }
            guard parent.isEnabled else {
                hideImmediately()
                return
            }
            if event.window === window {
                report(insideTopBand(event.locationInWindow, in: window))
                return
            }
            // In native full screen the system can route pointer events near
            // the top through its separate title-bar helper window instead of
            // the content window. Evaluate from the actual screen pointer.
            guard window.styleMask.contains(.fullScreen) else { return }
            evaluateFullScreenPointer(in: window)
        }

        func pointerExited() {
            guard let view, let window = view.window else {
                report(false)
                return
            }
            if window.styleMask.contains(.fullScreen) {
                evaluateFullScreenPointer(in: window)
                return
            }
            // A tracking-area rebuild can emit a spurious mouseExited while
            // the pointer is still in the band; verify the actual pointer.
            let location = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            report(insideTopBand(location, in: window))
        }

        private func evaluateFullScreenPointer(in window: NSWindow) {
            let location = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            guard location.x >= 0, location.y >= 0,
                  location.x <= window.frame.width, location.y <= window.frame.height else {
                report(false)
                return
            }
            report(insideTopBand(location, in: window))
        }

        func recheckPointer() {
            guard parent.isEnabled, NSApp.isActive,
                  let view, let window = view.window,
                  window.isKeyWindow, window.attachedSheet == nil else {
                report(false)
                return
            }
            let location = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            report(insideTopBand(location, in: window))
        }

        private func insideTopBand(_ location: NSPoint, in window: NSWindow) -> Bool {
            let height = window.contentView?.bounds.height ?? window.frame.height
            let width = window.contentView?.bounds.width ?? window.frame.width
            let revealLimit = parent.revealWidth.map { min(width, $0) } ?? width
            let band = isRevealed ? parent.revealedBand : parent.restBand
            return location.x >= 0
                && location.x <= revealLimit
                && location.y >= height - band
                && location.y <= height
        }

        func report(_ reveal: Bool) {
            guard parent.isEnabled else {
                hideImmediately()
                return
            }
            if reveal {
                hideWorkItem?.cancel()
                hideWorkItem = nil
                isRevealed = true
                guard !parent.hovering else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    parent.hovering = true
                }
                return
            }
            guard isRevealed || parent.hovering else { return }
            guard hideWorkItem == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.hideAfterDelay()
                }
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + TopAreaHoverMonitor.hideDelay, execute: work)
        }

        func hideImmediately() {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            hideAfterDelay()
        }

        private func hideAfterDelay() {
            hideWorkItem = nil
            isRevealed = false
            guard parent.hovering else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                parent.hovering = false
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
