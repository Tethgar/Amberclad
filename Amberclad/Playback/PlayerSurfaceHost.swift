import AppKit
import SwiftUI

/// Placeholder anchor for the window-level stage (Phase 5, Option B).
///
/// The Player page renders this transparent view in its 16:9 player slot and
/// nothing else: the persistent `AetherPlayerView` stays in
/// `PlayerStageOverlay` and only its frame is driven to this view's measured
/// window rect. The anchor reports its rect synchronously in `layout()` and
/// `viewDidMoveToWindow()` (and on enclosing `NSScrollView` clip bounds
/// changes while scrolling), so the stage never trails the layout by a frame.
/// It never attaches, moves or owns the engine surface.
struct PlayerAnchorView: NSViewRepresentable {
    let controller: PlayerPresentationController

    func makeNSView(context: Context) -> PlayerAnchorNSView {
        PlayerAnchorNSView(controller: controller)
    }

    func updateNSView(_ nsView: PlayerAnchorNSView, context: Context) {
        nsView.controller = controller
        nsView.measure()
    }

    static func dismantleNSView(_ nsView: PlayerAnchorNSView, coordinator: ()) {
        nsView.stop()
    }
}

/// Flipped NSView that measures its own window rect in the stage's top-left
/// coordinates and reports it to `PlayerPresentationController`.
@MainActor
final class PlayerAnchorNSView: NSView {
    weak var controller: PlayerPresentationController?
    private var clipView: NSView?
    private weak var observedScrollView: NSScrollView?
    private var boundsObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }

    init(controller: PlayerPresentationController) {
        self.controller = controller
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        refreshClipObservation()
        measure()
    }

    /// Measurement-only placeholder: never intercept clicks so the player
    /// page's click-to-play/pause surface above it receives the tap.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            controller?.registerInlineAnchor(self)
        }
        refreshClipObservation()
        measure()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        refreshClipObservation()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            controller?.unregisterInlineAnchor(self)
            stop()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Synchronous AppKit measurement: anchor window rect -> stage coordinates.
    func measure() {
        guard let controller, let stage = controller.stageContainer,
              let window, let stageWindow = stage.window, stageWindow === window,
              bounds.width > 1, bounds.height > 1 else { return }
        let rectInWindow = convert(bounds, to: nil)
        let rectInStage = stage.convert(rectInWindow, from: nil)
        controller.anchorMeasured(rectInStage, role: .inline)
    }

    /// The page may live inside a SwiftUI ScrollView (backed by `NSScrollView`):
    /// scrolling moves the anchor inside the clip view without re-laying out
    /// this view, so observe the clip view's bounds changes (synchronous, posted
    /// during the scroll) to keep the stage glued to the placeholder. Re-arms
    /// whenever the enclosing scroller changes (m4; no duplicate observers).
    private func refreshClipObservation() {
        let scrollView = enclosingScrollView
        if scrollView === observedScrollView, scrollView == nil || boundsObserver != nil {
            return
        }
        removeClipObserver()
        observedScrollView = scrollView
        guard let scrollView else { return }
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clipView = clip
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.measure() }
        }
    }

    private func removeClipObserver() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        clipView = nil
    }

    /// Stops scroll observation (safe to call repeatedly; from
    /// `dismantleNSView` too). Unregisters the placeholder first so a late
    /// measurement can never reach the controller after teardown.
    func stop() {
        controller?.unregisterInlineAnchor(self)
        removeClipObserver()
        observedScrollView = nil
    }
}
