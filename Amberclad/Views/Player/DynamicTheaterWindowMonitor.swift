import AppKit
import SwiftUI

/// Thin hit-test-transparent bridge that mounts the Step 16 Dynamic Theater
/// controller in `PlayerStageOverlay`'s background (P1 optional, default off).
///
/// The representable does almost nothing itself: it reports its hosting window
/// to `DynamicTheaterWindowController` and forwards the pure gate's `isEnabled`
/// state (`DynamicTheaterGate.isArmed`). All timing/geometry decisions live in
/// the unit-tested `DynamicTheaterWindowModel` (PlaybackKit) and all AppKit
/// work lives in the controller. No event monitor, no permissions.
struct DynamicTheaterWindowMonitor: NSViewRepresentable {
    let controller: DynamicTheaterWindowController
    let isEnabled: Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.controller = controller
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.controller = controller
        nsView.scheduleArmedUpdate(isEnabled)
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.controller = nil
    }

    @MainActor
    final class MonitorView: NSView {
        weak var controller: DynamicTheaterWindowController?
        private var lastScheduledEnabled: Bool?

        override var isFlipped: Bool { true }

        /// Hit-test transparent: never intercepts pointer events.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controller?.windowDidBecomeAvailable(window)
        }

        /// Arming/disarming is forwarded on the next main-runloop turn so a
        /// restore (which unpins the inline page and can move the window) never
        /// mutates observed state synchronously inside a SwiftUI view update.
        func scheduleArmedUpdate(_ enabled: Bool) {
            let controller = controller
            let actual = controller?.isCurrentlyArmed
            guard lastScheduledEnabled != enabled || actual != enabled else { return }
            lastScheduledEnabled = enabled
            DispatchQueue.main.async { [weak controller] in
                MainActor.assumeIsolated {
                    controller?.setArmed(enabled)
                }
            }
        }
    }
}
