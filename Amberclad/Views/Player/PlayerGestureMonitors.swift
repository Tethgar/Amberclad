import AppKit
import PlaybackKit
import SwiftUI

// Step 8 gesture monitors for the persistent player surface:
//
//  • `PlayerPullGestureMonitor` — pull-to-minimize on the player page (scroll
//    toward the top while the page is at its top). Pure eligibility and
//    accumulation come from PlaybackKit's `PullToMinimizeGate`; a pull never
//    pops the route, it only asks the presentation controller to run the
//    minimize morph (the user stays on the page; the surface docks to mini).
//
//  • `MiniPlayerScrollMonitor` — scroll-down restore over the docked mini
//    rect (pure `MiniRestoreScrollGate`). A committed restore is routed back
//    by the controller (`onRestoreCommitted` → `AppState.restorePlayer()`),
//    which pushes the player route again if the user navigated elsewhere.
//
// Both observe `.scrollWheel` through a local event monitor and never bypass
// the model: reduce motion, the release verdict and the pull confirmation gate
// all stay inside `PlayerPresentationModel`. Every controller call uses its
// single monotonic clock. The pull monitor is purely observational (never
// consumes page scrolling); the mini monitor consumes only the events that are
// actively dragging the mini up (plus their momentum tail) so the page beneath
// the docked surface does not scroll while it is being restored.

/// Carries an `NSEvent` from AppKit's main-thread event-monitor callback into a
/// `MainActor.assumeIsolated` block without an actor hop.
private final class MainThreadEventBox: @unchecked Sendable {
    let event: NSEvent

    init(event: NSEvent) {
        self.event = event
    }
}

// MARK: - Pull-to-minimize (player page)

/// Hit-test-transparent monitor placed as the player page's background.
///
/// Port of SwifTube's `WatchMiniPlayerPullMonitor` semantics: eligibility is
/// latched when the scroll gesture begins (pointer inside the page, page at
/// its top, not over a nested `NSScrollView`, never momentum); leaving the top
/// mid-gesture invalidates it; a horizontal takeover or system cancel aborts an
/// active morph. It also observes an enclosing page `NSScrollView` (when the
/// page scrolls) and reports top arrivals to the controller so the model's
/// `topEntryTime` drives the pull-confirmation gate.
struct PlayerPullGestureMonitor: NSViewRepresentable {
    let controller: PlayerPresentationController

    func makeNSView(context: Context) -> PlayerPullMonitorView {
        PlayerPullMonitorView(controller: controller)
    }

    func updateNSView(_ nsView: PlayerPullMonitorView, context: Context) {
        nsView.controller = controller
        nsView.refreshPageScrollObservation()
    }

    static func dismantleNSView(_ nsView: PlayerPullMonitorView, coordinator: ()) {
        nsView.stop()
    }
}

@MainActor
final class PlayerPullMonitorView: NSView {
    weak var controller: PlayerPresentationController?

    private var gate = PullToMinimizeGate()
    private var monitorToken: Any?
    private var wheelResetTask: Task<Void, Never>?
    private var scrollObserver: NSObjectProtocol?
    private weak var observedScrollView: NSScrollView?
    private var reportedAtTop: Bool?

    /// Port of SwifTube's `PullToRefreshTracker.wheelStep`: a discrete mouse
    /// wheel notch has no pixel delta, so each notch counts as a small step.
    private static let wheelStep: CGFloat = 16
    private static let wheelSettleDelay: Duration = .milliseconds(400)

    override var isFlipped: Bool { true }

    init(controller: PlayerPresentationController) {
        self.controller = controller
        super.init(frame: .zero)
        attach()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attach()
        refreshPageScrollObservation()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        refreshPageScrollObservation()
    }

    override func layout() {
        super.layout()
        refreshPageScrollObservation()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stop()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: Attach / detach

    private func attach() {
        guard monitorToken == nil else { return }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let box = MainThreadEventBox(event: event)
            MainActor.assumeIsolated {
                self?.handle(box.event)
            }
            return box.event
        }
    }

    /// Detaches the monitor, stops scroll observation and aborts any in-flight
    /// pull gesture (deferred so teardown never mutates SwiftUI state during a
    /// view update).
    func stop() {
        if let monitorToken {
            NSEvent.removeMonitor(monitorToken)
            self.monitorToken = nil
        }
        wheelResetTask?.cancel()
        wheelResetTask = nil
        stopObservingPageScroll()
        let wasActive = gate.didBeginTransition
        gate.reset()
        reportedAtTop = nil
        if wasActive {
            let controller = self.controller
            Task { @MainActor in controller?.gestureCancelled() }
        }
    }

    // MARK: Page scroll position (topEntryTime)

    /// When the page lives inside an `NSScrollView` (the scrolling page layout),
    /// observe its clip view so top arrivals are reported to the controller.
    /// A fixed page with no scroller is always at its top.
    ///
    /// m4: the enclosing scroller is not guaranteed to exist yet in
    /// `viewDidMoveToWindow()` (SwiftUI installs the page inside the scroll
    /// view during a later layout pass). Re-arm whenever the enclosing scroller
    /// changes — superview/window moves, layout, SwiftUI updates — always
    /// removing the previous observer first so no duplicate notifications leak.
    func refreshPageScrollObservation() {
        let scrollView = enclosingScrollView
        if scrollView === observedScrollView, scrollView == nil || scrollObserver != nil {
            return
        }
        stopObservingPageScroll()
        observedScrollView = scrollView
        guard let scrollView else { return }
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportPageTopIfChanged() }
        }
        reportPageTopIfChanged()
    }

    private func stopObservingPageScroll() {
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        observedScrollView = nil
    }

    private func reportPageTopIfChanged() {
        let atTop = currentPageAtTop()
        guard atTop != reportedAtTop else { return }
        reportedAtTop = atTop
        controller?.pageScrollDidChange(pageAtTop: atTop)
    }

    private func currentPageAtTop() -> Bool {
        guard let scrollView = enclosingScrollView else { return true }
        return Self.isAtTop(scrollView)
    }

    /// "At top" for the page's scroller: the clip view sits at the document's
    /// top edge (flipped document views use `minY`; unflipped AppKit documents
    /// measure from the bottom edge).
    static func isAtTop(_ scrollView: NSScrollView) -> Bool {
        guard let document = scrollView.documentView else { return true }
        let clip = scrollView.contentView
        let inset = scrollView.contentInsets.top
        if document.isFlipped {
            return clip.bounds.minY + inset <= 1
        }
        return document.frame.maxY - clip.bounds.maxY + inset <= 1
    }

    /// True when the event hits content inside a scroll view other than the
    /// page's own scroller (horizontal badge strips, rails, embedded lists):
    /// those gestures belong to the nested scroll view, not the page pull.
    private func isOverNestedScroll(_ event: NSEvent) -> Bool {
        guard let contentView = event.window?.contentView,
              let hit = contentView.hitTest(event.locationInWindow) else { return false }
        let pageScroller = enclosingScrollView
        var current: NSView? = hit
        while let view = current {
            if let scrollView = view as? NSScrollView {
                return scrollView !== pageScroller
            }
            current = view.superview
        }
        return false
    }

    // MARK: Event handling

    /// Observes only: pull events always pass through to the page.
    private func handle(_ event: NSEvent) {
        guard let controller, let window, event.window === window,
              !isHiddenOrHasHiddenAncestor else { return }
        // Momentum never starts (or continues) a pull gesture.
        guard event.momentumPhase.isEmpty else { return }
        guard event.hasPreciseScrollingDeltas else {
            handleDiscreteWheel(event, controller: controller)
            return
        }
        let phase = event.phase
        guard !phase.isEmpty else { return }
        let inside = visibleRect.contains(convert(event.locationInWindow, from: nil))
        let atTop = currentPageAtTop()
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let horizontal = abs(dx) > abs(dy) && abs(dx) > 0

        if phase.contains(.cancelled) {
            apply(gate.cancel(), controller: controller)
            return
        }
        if phase.contains(.began) {
            wheelResetTask?.cancel()
            wheelResetTask = nil
            gate.begin(pointerInside: inside, pageAtTop: atTop,
                       overNestedScroll: isOverNestedScroll(event), isMomentum: false)
            return
        }
        if isOverNestedScroll(event) {
            apply(gate.cancel(), controller: controller)
            gate.reset()
            return
        }
        if phase.contains(.ended) {
            apply(gate.end(pageAtTop: atTop, horizontal: horizontal), controller: controller)
            return
        }
        if phase.contains(.changed) || phase.contains(.mayBegin) {
            apply(gate.sample(deltaY: dy, pageAtTop: atTop, horizontal: horizontal),
                  controller: controller)
        }
    }

    /// Discrete mouse wheel (no scroll phases): each notch toward the top is a
    /// step of 16 pt; a 400 ms settle timer ends the gesture.
    private func handleDiscreteWheel(_ event: NSEvent, controller: PlayerPresentationController) {
        let inside = visibleRect.contains(convert(event.locationInWindow, from: nil))
        let atTop = currentPageAtTop()
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let valid = inside && atTop && dy > 0 && abs(dy) >= abs(dx) && !isOverNestedScroll(event)
        if !gate.isEligible {
            guard valid else { return }
            gate.begin(pointerInside: true, pageAtTop: true)
        } else if !valid {
            apply(gate.cancel(), controller: controller)
            gate.reset()
            return
        }
        let decision = gate.sample(deltaY: Self.wheelStep, pageAtTop: true)
        apply(decision, controller: controller)
        scheduleWheelReset(controller: controller)
    }

    private func scheduleWheelReset(controller: PlayerPresentationController) {
        wheelResetTask?.cancel()
        wheelResetTask = Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(for: Self.wheelSettleDelay)
            guard !Task.isCancelled, let self, let controller else { return }
            let decision = self.gate.end(pageAtTop: self.currentPageAtTop())
            self.apply(decision, controller: controller)
        }
    }

    private func apply(_ decision: PullToMinimizeGate.Decision,
                       controller: PlayerPresentationController) {
        switch decision {
        case .ignore, .accumulate, .dead:
            break
        case .begin(let raw):
            controller.gestureBegan(.minimize, trigger: .pull, spec: .pull)
            controller.gestureMoved(rawDistance: raw)
        case .move(let raw):
            controller.gestureMoved(rawDistance: raw)
        case .end:
            controller.gestureEnded()
        case .cancel:
            controller.gestureCancelled()
        }
    }
}

// MARK: - Scroll-down restore (docked mini)

/// Hit-test-transparent monitor mounted as a background of the stage overlay.
/// When the surface is settled at mini and the pointer is over the mini rect, a
/// downward scroll gesture drives the restore morph (`PlayerGestureSpec.miniRestore`,
/// trigger `.miniScroll`). Momentum never starts or drives it; a committed
/// restore returns to the player route (pushing it if the user navigated away).
struct MiniPlayerScrollMonitor: NSViewRepresentable {
    let controller: PlayerPresentationController

    func makeNSView(context: Context) -> MiniPlayerScrollMonitorView {
        MiniPlayerScrollMonitorView(controller: controller)
    }

    func updateNSView(_ nsView: MiniPlayerScrollMonitorView, context: Context) {
        nsView.controller = controller
    }

    static func dismantleNSView(_ nsView: MiniPlayerScrollMonitorView, coordinator: ()) {
        nsView.stop()
    }
}

@MainActor
final class MiniPlayerScrollMonitorView: NSView {
    weak var controller: PlayerPresentationController?

    private var gate = MiniRestoreScrollGate()
    private var monitorToken: Any?
    private var wheelResetTask: Task<Void, Never>?
    private var suppressMomentum = false

    private static let wheelStep: CGFloat = 16
    private static let wheelSettleDelay: Duration = .milliseconds(400)

    init(controller: PlayerPresentationController) {
        self.controller = controller
        super.init(frame: .zero)
        attach()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attach()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            stop()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // MARK: Attach / detach

    private func attach() {
        guard monitorToken == nil else { return }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let box = MainThreadEventBox(event: event)
            var consumed = false
            MainActor.assumeIsolated {
                consumed = self?.handle(box.event) == nil
            }
            return consumed ? nil : box.event
        }
    }

    func stop() {
        if let monitorToken {
            NSEvent.removeMonitor(monitorToken)
            self.monitorToken = nil
        }
        wheelResetTask?.cancel()
        wheelResetTask = nil
        suppressMomentum = false
        let wasActive = gate.didBeginTransition
        gate.reset()
        if wasActive {
            let controller = self.controller
            Task { @MainActor in controller?.gestureCancelled() }
        }
    }

    // MARK: Event handling

    /// Returns `nil` to consume the event (only while it is actively driving
    /// the restore, or during the momentum tail of a gesture that did).
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let controller, let window, event.window === window,
              !isHiddenOrHasHiddenAncestor else { return event }

        // Momentum never starts (or feeds) a restore, and the momentum tail of
        // a gesture that dragged the mini is swallowed so the page beneath does
        // not start scrolling after the release.
        if !event.momentumPhase.isEmpty {
            if suppressMomentum {
                if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                    suppressMomentum = false
                }
                return nil
            }
            return event
        }

        let inside = pointerInsideMini(event, controller: controller)
        guard event.hasPreciseScrollingDeltas else {
            return handleDiscreteWheel(event, inside: inside, controller: controller)
        }
        let phase = event.phase
        guard !phase.isEmpty else { return event }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let horizontal = abs(dx) > abs(dy) && abs(dx) > 0

        if phase.contains(.cancelled) {
            let wasActive = gate.didBeginTransition
            apply(gate.cancel(), controller: controller)
            if wasActive { suppressMomentum = false }
            return event
        }
        if phase.contains(.began) {
            wheelResetTask?.cancel()
            wheelResetTask = nil
            suppressMomentum = false
            gate.begin(pointerInside: inside, isMomentum: false)
            return event
        }
        if phase.contains(.ended) {
            let wasActive = gate.didBeginTransition
            let decision = gate.end(horizontal: horizontal)
            apply(decision, controller: controller)
            if wasActive { suppressMomentum = true }
            return wasActive ? nil : event
        }
        guard phase.contains(.changed) || phase.contains(.mayBegin) else { return event }
        let decision = gate.sample(deltaY: dy, horizontal: horizontal)
        apply(decision, controller: controller)
        switch decision {
        case .begin, .move:
            suppressMomentum = true
            return nil
        case .cancel:
            return nil
        case .ignore, .accumulate, .end:
            return event
        }
    }

    /// Discrete mouse wheel (no scroll phases): each downward notch is a step
    /// of 16 pt over the docked mini; a 400 ms settle timer ends the gesture.
    private func handleDiscreteWheel(_ event: NSEvent, inside: Bool,
                                     controller: PlayerPresentationController) -> NSEvent? {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let valid = dy < 0 && abs(dy) >= abs(dx)
        if !gate.isEligible {
            guard inside, valid else { return event }
            gate.begin(pointerInside: true, isMomentum: false)
        } else if !valid {
            let wasActive = gate.didBeginTransition
            apply(gate.cancel(), controller: controller)
            gate.reset()
            return wasActive ? nil : event
        }
        apply(gate.sample(deltaY: -Self.wheelStep), controller: controller)
        wheelResetTask?.cancel()
        wheelResetTask = Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(for: Self.wheelSettleDelay)
            guard !Task.isCancelled, let self, let controller else { return }
            self.apply(self.gate.end(), controller: controller)
        }
        return nil
    }

    private func pointerInsideMini(_ event: NSEvent,
                                   controller: PlayerPresentationController) -> Bool {
        guard let rect = controller.miniRestoreRectInWindow() else { return false }
        return rect.contains(event.locationInWindow)
    }

    private func apply(_ decision: MiniRestoreScrollGate.Decision,
                       controller: PlayerPresentationController) {
        switch decision {
        case .ignore, .accumulate:
            break
        case .begin(let raw):
            controller.gestureBegan(.restore, trigger: .miniScroll, spec: .miniRestore)
            controller.gestureMoved(rawDistance: raw)
        case .move(let raw):
            controller.gestureMoved(rawDistance: raw)
        case .end:
            controller.gestureEnded()
        case .cancel:
            controller.gestureCancelled()
        }
    }
}
