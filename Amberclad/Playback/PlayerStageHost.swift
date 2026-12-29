import AppKit
import PlaybackKit
import QuartzCore
import SwiftUI

/// Window-level host for the one persistent engine surface (Phase 5, Option B).
///
/// The `AetherPlayerView` is attached ONCE to the masked hero container at
/// stage creation and is never moved between containers or re-bound; the
/// engine's `bind(view:)` is never called again after `PlaybackHost.init`.
/// Presentation only changes the hero container's frame, corner mask, the
/// sibling shadow and the surface opacity — all applied synchronously under
/// `CATransaction.setDisableActions(true)` so no implicit animation fights the
/// spring-driven geometry.
struct PlayerStageView: NSViewRepresentable {
    let host: PlaybackHost
    let controller: PlayerPresentationController

    func makeNSView(context: Context) -> PlayerStageContainerView {
        let container = PlayerStageContainerView(host: host, controller: controller)
        controller.registerStage(container)
        return container
    }

    func updateNSView(_ nsView: PlayerStageContainerView, context: Context) {
        nsView.controller = controller
        controller.stageBoundsChanged(nsView.bounds)
        nsView.apply(controller.output)
    }

    static func dismantleNSView(_ nsView: PlayerStageContainerView, coordinator: ()) {
        // Only unregister: the engine view stays attached to its hero
        // container for the process lifetime (the stage overlay is always
        // mounted in RootView, so this should not run while a session is live).
        nsView.controller?.unregisterStage(nsView)
    }
}

/// Flipped stage container: coordinates are top-left, matching
/// `PlayerSurfaceRect`/`PlayerPresentationOutput` stage space.
@MainActor
final class PlayerStageContainerView: NSView {
    weak var controller: PlayerPresentationController?
    /// The masked hero container that owns the single `AetherPlayerView`.
    let heroContainer = HeroContainerView()
    /// Shadow host kept OUTSIDE the masked hero container (a shadow on a
    /// `masksToBounds` layer would be clipped away).
    private let shadowView = ShadowHostView()

    private var lastApplied: PlayerPresentationOutput?
    private var heroRect: CGRect = .zero
    private var acceptsHits = false

    private static let allCorners: CACornerMask = [
        .layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner
    ]

    override var isFlipped: Bool { true }

    init(host: PlaybackHost, controller: PlayerPresentationController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        configureSubviews()
        // The single persistent surface is attached exactly once, here.
        host.attachSurface(to: heroContainer)
        apply(controller.output)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureSubviews() {
        shadowView.wantsLayer = true
        shadowView.isHidden = true
        if let layer = shadowView.layer {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0
            layer.shadowRadius = 22
            layer.shadowOffset = CGSize(width: 0, height: 10)
            layer.masksToBounds = false
        }
        addSubview(shadowView)

        heroContainer.wantsLayer = true
        heroContainer.isHidden = true
        if let layer = heroContainer.layer {
            layer.backgroundColor = NSColor.black.cgColor
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
            layer.cornerRadius = 0
            layer.maskedCorners = Self.allCorners
        }
        addSubview(heroContainer)
    }

    // MARK: - Layout / window

    override func layout() {
        super.layout()
        controller?.stageBoundsChanged(bounds)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.stageBoundsChanged(bounds)
    }

    // MARK: - Hit testing

    /// Hit-test transparent everywhere except the hero rect, and only while the
    /// presentation output says the surface itself owns pointer events.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard acceptsHits, heroRect.width > 1, heroRect.height > 1 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard heroRect.contains(local) else { return nil }
        // Consume the hit (never let a click on the docked video fall through
        // to the page behind it); the SwiftUI mini chrome/tap layer sits above.
        // Returning self (not a child surface) lets `mouseDown` implement
        // click-the-video-to-toggle-play/pause for the full-screen stage.
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1 else {
            super.mouseDown(with: event)
            return
        }
        controller?.togglePlaybackFromSurfaceClick()
    }

    /// Gate from `PlayerSurfaceHitPolicy` (pure, tested in PlaybackKit):
    /// transparent outside the hero rect and in inline/hidden states;
    /// never swallows clicks during minimize flights; mini/restore follow the
    /// output's opacity-derived gates.
    private func acceptsPointerEvents(_ output: PlayerPresentationOutput) -> Bool {
        PlayerSurfaceHitPolicy.acceptsPointerEvents(output)
    }

    // MARK: - Geometry / appearance

    /// Applies one derived output. `never isHidden/alpha 0 while a session is
    /// live except the hidden phase / the end of the closing fade.`
    func apply(_ output: PlayerPresentationOutput) {
        guard output != lastApplied else { return }
        lastApplied = output
        acceptsHits = acceptsPointerEvents(output)

        let surface = output.surfaceRect
        let visible = output.phase != .hidden
            && output.surfaceOpacity > 0.001
            && (surface?.rect.width ?? 0) > 1
            && (surface?.rect.height ?? 0) > 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        heroContainer.isHidden = !visible
        shadowView.isHidden = !visible || output.shadowWeight <= 0.001
        guard visible, let surface else {
            heroRect = .zero
            return
        }
        heroRect = surface.rect
        heroContainer.frame = surface.rect
        heroContainer.alphaValue = CGFloat(min(max(output.surfaceOpacity, 0), 1))
        applyCorners(surface.corners, to: heroContainer)
        applyShadow(surface: surface, weight: output.shadowWeight)
    }

    /// Corner radii in top-left convention -> `CALayer.cornerRadius` /
    /// `maskedCorners` / `.continuous` on the (non-flipped) hero container,
    /// whose layer coordinates have maxY at the top.
    private func applyCorners(_ corners: PlayerCornerRadii, to view: NSView) {
        guard let layer = view.layer else { return }
        let clamped = corners.clamped(to: view.bounds)
        let uniform = abs(clamped.topLeading - clamped.topTrailing) < 0.01
            && abs(clamped.topLeading - clamped.bottomLeading) < 0.01
            && abs(clamped.topLeading - clamped.bottomTrailing) < 0.01
        if uniform {
            layer.cornerRadius = clamped.topLeading
            layer.maskedCorners = Self.allCorners
        } else if clamped.topLeading <= 0.01, clamped.topTrailing <= 0.01 {
            // Square top, rounded bottom (mixed radii).
            layer.cornerRadius = max(clamped.bottomLeading, clamped.bottomTrailing)
            layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        } else if clamped.bottomLeading <= 0.01, clamped.bottomTrailing <= 0.01 {
            layer.cornerRadius = max(clamped.topLeading, clamped.topTrailing)
            layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        } else {
            // Mid-morph mixed radii (top ≠ bottom): CALayer exposes one radius
            // value, so use the larger radius on the corners still rounded.
            layer.cornerRadius = max(max(clamped.topLeading, clamped.topTrailing),
                                     max(clamped.bottomLeading, clamped.bottomTrailing))
            var mask: CACornerMask = []
            if clamped.topLeading > 0.01 { mask.insert(.layerMinXMaxYCorner) }
            if clamped.topTrailing > 0.01 { mask.insert(.layerMaxXMaxYCorner) }
            if clamped.bottomLeading > 0.01 { mask.insert(.layerMinXMinYCorner) }
            if clamped.bottomTrailing > 0.01 { mask.insert(.layerMaxXMinYCorner) }
            layer.maskedCorners = mask
        }
    }

    private func applyShadow(surface: PlayerSurfaceRect, weight: Double) {
        guard let layer = shadowView.layer else { return }
        let size = surface.rect.size
        shadowView.frame = CGRect(origin: surface.rect.origin, size: size)
        let bounds = CGRect(origin: .zero, size: size)
        layer.shadowOpacity = Float(0.55 * min(max(weight, 0), 1))
        layer.shadowPath = surface.corners.clamped(to: bounds)
            .path(in: bounds, verticallyFlipped: false)
    }
}

/// Hero container: a NON-flipped view so its layer uses standard bottom-left
/// geometry (`layerMinXMaxYCorner` = visual top-left) for `maskedCorners`.
@MainActor
final class HeroContainerView: NSView {
    override var isFlipped: Bool { false }
}

/// Shadow host: flipped so its layer uses top-left geometry matching the
/// stage (`shadowOffset` positive height = downward, path in top-left space).
@MainActor
final class ShadowHostView: NSView {
    override var isFlipped: Bool { true }
}
