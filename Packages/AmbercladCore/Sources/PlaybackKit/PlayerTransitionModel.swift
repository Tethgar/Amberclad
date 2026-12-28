import CoreGraphics
import Foundation

// Portions of this file are adapted from SwifTube, Copyright (c) 2026
// Avaneesh Inamdar, licensed under the MIT License. Only pure geometry,
// spring, and gesture concepts are ported for Amberclad's UI-free
// presentation core; SwifTube's app state, player coordinator, and YouTube
// models are not used.
//
// Amberclad adaptations: `inlineRect(fitting:in:)`, `PlayerGestureSpec`,
// and a height-aware `miniRect(in:)` that also fits very short stages.

/// Per-corner radii for the player surface. Inline and mini players use
/// uniform radii; the full-screen stage uses zero radii.
public struct PlayerCornerRadii: Equatable, Sendable {
    public var topLeading: CGFloat
    public var topTrailing: CGFloat
    public var bottomLeading: CGFloat
    public var bottomTrailing: CGFloat

    public static let zero = PlayerCornerRadii(
        topLeading: 0, topTrailing: 0, bottomLeading: 0, bottomTrailing: 0
    )

    public init(topLeading: CGFloat, topTrailing: CGFloat,
                bottomLeading: CGFloat, bottomTrailing: CGFloat) {
        self.topLeading = topLeading
        self.topTrailing = topTrailing
        self.bottomLeading = bottomLeading
        self.bottomTrailing = bottomTrailing
    }

    /// Same radius on all four corners.
    public static func uniform(_ radius: CGFloat) -> PlayerCornerRadii {
        PlayerCornerRadii(
            topLeading: radius, topTrailing: radius,
            bottomLeading: radius, bottomTrailing: radius
        )
    }

    public var isZero: Bool {
        topLeading <= 0.01 && topTrailing <= 0.01
            && bottomLeading <= 0.01 && bottomTrailing <= 0.01
    }

    /// Clamps every corner so adjacent radii can never exceed half the
    /// smaller rect dimension.
    public func clamped(to rect: CGRect) -> PlayerCornerRadii {
        let limit = max(0, min(rect.width, rect.height) / 2)
        return PlayerCornerRadii(
            topLeading: min(max(0, topLeading), limit),
            topTrailing: min(max(0, topTrailing), limit),
            bottomLeading: min(max(0, bottomLeading), limit),
            bottomTrailing: min(max(0, bottomTrailing), limit)
        )
    }

    /// Component-wise linear interpolation; `t` is clamped to `0...1`.
    public static func lerp(_ a: PlayerCornerRadii, _ b: PlayerCornerRadii, _ t: CGFloat) -> PlayerCornerRadii {
        let clamped = min(max(t, 0), 1)
        return PlayerCornerRadii(
            topLeading: a.topLeading + (b.topLeading - a.topLeading) * clamped,
            topTrailing: a.topTrailing + (b.topTrailing - a.topTrailing) * clamped,
            bottomLeading: a.bottomLeading + (b.bottomLeading - a.bottomLeading) * clamped,
            bottomTrailing: a.bottomTrailing + (b.bottomTrailing - a.bottomTrailing) * clamped
        )
    }

    /// Rounded rectangle path using a top-left coordinate convention. Pass
    /// `verticallyFlipped: true` for non-flipped AppKit/Quartz layers.
    public func path(in rect: CGRect, verticallyFlipped: Bool = false) -> CGPath {
        let radii = clamped(to: rect)
        let path = CGMutablePath()

        path.move(to: CGPoint(x: rect.minX + radii.topLeading, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radii.topTrailing, y: rect.minY))
        if radii.topTrailing > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.minY + radii.topTrailing),
                radius: radii.topTrailing
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radii.bottomTrailing))
        if radii.bottomTrailing > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX - radii.bottomTrailing, y: rect.maxY),
                radius: radii.bottomTrailing
            )
        }
        path.addLine(to: CGPoint(x: rect.minX + radii.bottomLeading, y: rect.maxY))
        if radii.bottomLeading > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX, y: rect.maxY - radii.bottomLeading),
                radius: radii.bottomLeading
            )
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radii.topLeading))
        if radii.topLeading > 0 {
            path.addArc(
                tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                tangent2End: CGPoint(x: rect.minX + radii.topLeading, y: rect.minY),
                radius: radii.topLeading
            )
        }
        path.closeSubpath()

        guard verticallyFlipped else { return path }
        var transform = CGAffineTransform(
            a: 1, b: 0, c: 0, d: -1,
            tx: 0, ty: rect.minY + rect.maxY
        )
        return path.copy(using: &transform) ?? path
    }
}

/// A player surface frame and its matching corner shape, expressed in the
/// stage container's top-left coordinate space.
public struct PlayerSurfaceRect: Equatable, Sendable {
    public var rect: CGRect
    public var corners: PlayerCornerRadii

    public init(rect: CGRect, corners: PlayerCornerRadii) {
        self.rect = rect
        self.corners = corners
    }

    public static func uniform(_ rect: CGRect, cornerRadius: CGFloat) -> PlayerSurfaceRect {
        PlayerSurfaceRect(rect: rect, corners: .uniform(cornerRadius))
    }
}

/// Pure geometry for the single persistent player surface. All rects are in
/// the root stage's top-left coordinate space unless noted otherwise.
public enum PlayerStageGeometry {
    /// Mini player inset from the stage's bottom-trailing corner.
    public static let miniInset: CGFloat = 18
    /// Mini player maximum width.
    public static let miniMaxWidth: CGFloat = 360
    /// Mini player corner radius.
    public static let miniCornerRadius: CGFloat = 13
    /// Inline player corner radius (PLAN Appendix A).
    public static let inlineCornerRadius: CGFloat = 14
    /// Shared 16:9 surface aspect ratio.
    public static let miniAspectRatio: CGFloat = 16.0 / 9.0
    /// Upper bound for gesture-driven transition progress (rubber band cap).
    public static let progressLimit: CGFloat = 1.08
    /// Restore-peek growth factor (6 percent at full peek).
    public static let peekScale: Double = 0.06
    /// Restore-peek upward lift in points at full peek.
    public static let peekLift: Double = 10
    /// Close animation shrink factor (10 percent at full close).
    public static let closeScale: Double = 0.10
    /// Vertical inset below the top bar used by `fallbackInlineRect`.
    public static let fallbackTopInset: CGFloat = 52
    /// Horizontal/vertical margin used by proxy and fallback rects.
    public static let fallbackMargin: CGFloat = 14
    /// Visible-anchor threshold: a rect at least this fraction visible inside
    /// the stage is used as-is.
    public static let visibleAnchorFraction: CGFloat = 0.25

    /// Bottom-trailing mini player rect: 18 pt inset, max width 360 pt,
    /// 13 pt uniform radius, 16:9. Also fits very short stages so the rect
    /// never grows outside the stage.
    public static func miniRect(in stage: CGRect) -> PlayerSurfaceRect {
        let insetX = min(miniInset, max(0, stage.width) / 2)
        let insetY = min(miniInset, max(0, stage.height) / 2)
        let availableWidth = max(0, stage.width - insetX * 2)
        let availableHeight = max(0, stage.height - insetY * 2)
        let width = min(miniMaxWidth, availableWidth, availableHeight * miniAspectRatio)
        let height = width / miniAspectRatio
        let rect = CGRect(
            x: stage.maxX - insetX - width,
            y: stage.maxY - insetY - height,
            width: width,
            height: height
        )
        return PlayerSurfaceRect(rect: rect, corners: .uniform(miniCornerRadius))
    }

    /// Full-screen stage rect: fills the stage with square corners.
    public static func fullscreenRect(in stage: CGRect) -> PlayerSurfaceRect {
        PlayerSurfaceRect(rect: stage, corners: .zero)
    }

    /// Inline player rect: a 16:9 surface centered inside `bounds` (the page's
    /// measured placeholder), clamped to `stage`, with 14 pt corners.
    public static func inlineRect(fitting bounds: CGRect, in stage: CGRect) -> PlayerSurfaceRect {
        let available = bounds.intersection(stage)
        guard !available.isNull, available.width > 0, available.height > 0 else {
            return PlayerSurfaceRect(rect: .zero, corners: .uniform(inlineCornerRadius))
        }
        var width = available.width
        var height = width / miniAspectRatio
        if height > available.height {
            height = available.height
            width = height * miniAspectRatio
        }
        let rect = CGRect(
            x: available.midX - width / 2,
            y: available.midY - height / 2,
            width: width,
            height: height
        )
        return PlayerSurfaceRect(rect: rect, corners: .uniform(inlineCornerRadius))
    }

    /// Frame and corner interpolation; progress is clamped to `0...1`.
    public static func interpolate(_ source: PlayerSurfaceRect,
                                   _ target: PlayerSurfaceRect,
                                   progress: Double) -> PlayerSurfaceRect {
        let t = CGFloat(min(max(progress, 0), 1))
        let a = source.rect
        let b = target.rect
        let rect = CGRect(
            x: a.minX + (b.minX - a.minX) * t,
            y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t,
            height: a.height + (b.height - a.height) * t
        )
        return PlayerSurfaceRect(
            rect: rect,
            corners: .lerp(source.corners, target.corners, t)
        )
    }

    /// Small lift/grow preview while a mini-player restore gesture is being
    /// tracked, before the inline anchor exists.
    public static func peekRect(from mini: PlayerSurfaceRect, amount: Double) -> PlayerSurfaceRect {
        let a = CGFloat(min(max(amount, 0), 1))
        let scale = 1 + CGFloat(peekScale) * a
        let width = mini.rect.width * scale
        let height = mini.rect.height * scale
        let lift = CGFloat(peekLift) * a
        let rect = CGRect(
            x: mini.rect.maxX - width,
            y: mini.rect.minY - (height - mini.rect.height) - lift,
            width: width,
            height: height
        )
        return PlayerSurfaceRect(rect: rect, corners: mini.corners)
    }

    /// Shrunk frame for the mini close animation anchored to the mini rect's
    /// bottom-trailing corner.
    public static func closeRect(from mini: PlayerSurfaceRect, progress: Double) -> PlayerSurfaceRect {
        let t = CGFloat(min(max(progress, 0), 1))
        let scale = 1 - CGFloat(closeScale) * t
        let width = mini.rect.width * scale
        let height = mini.rect.height * scale
        let rect = CGRect(
            x: mini.rect.maxX - width,
            y: mini.rect.maxY - height,
            width: width,
            height: height
        )
        return PlayerSurfaceRect(rect: rect, corners: mini.corners)
    }

    /// Maps a raw gesture distance to transition progress, with a capped
    /// rubber band beyond the endpoint. The result never exceeds `limit`,
    /// including sub-endpoint raw progress when a custom `limit < 1` is used.
    public static func rubberProgress(distance: CGFloat,
                                      fullTravel: CGFloat,
                                      limit: CGFloat = progressLimit) -> CGFloat {
        guard fullTravel > 0, distance.isFinite, distance > 0 else { return 0 }
        let cap = max(0, limit)
        let raw = distance / fullTravel
        guard raw > 1 else { return min(raw, cap) }
        let excess = raw - 1
        return min(cap, 1 + excess / (1 + excess * 3))
    }

    /// Safeguard geometry for a full player scrolled mostly or entirely
    /// offscreen before minimizing: a 16:9 proxy pinned to the nearest
    /// vertical stage edge instead of an invisible rect outside the window.
    public static func visibleAnchorRect(_ rect: CGRect, in stage: CGRect) -> CGRect {
        guard stage.width > 0, stage.height > 0, rect.width > 0, rect.height > 0 else { return rect }
        let intersection = rect.intersection(stage)
        let visible = !intersection.isNull && intersection.width > 1 && intersection.height > 1
        let visibleFraction = visible ? intersection.height / rect.height : 0
        if visible, visibleFraction >= visibleAnchorFraction {
            return rect
        }

        let margin = fallbackMargin
        let width = min(rect.width, max(0, stage.width - margin * 2))
        let height = width / miniAspectRatio
        guard width > 1, height > 1 else { return rect }
        let x = min(
            max(rect.midX - width / 2, stage.minX + margin),
            max(stage.minX + margin, stage.maxX - margin - width)
        )
        let y: CGFloat
        if rect.midY < stage.midY {
            y = stage.minY + margin
        } else {
            y = max(stage.minY + margin, stage.maxY - margin - height)
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// Emergency restore endpoint if the destination inline anchor never
    /// arrives (for example a very slow layout pass): a 16:9 surface below
    /// the top bar band. Always fits inside `stage`, even for tiny stages
    /// (height clamps to the available height rather than overflowing).
    public static func fallbackInlineRect(in stage: CGRect) -> PlayerSurfaceRect {
        let insetX = min(fallbackMargin, max(0, stage.width) / 2)
        let top = min(fallbackTopInset, max(0, stage.height) / 2)
        let bottomInset = min(fallbackMargin, max(0, stage.height - top) / 2)
        let availableWidth = max(0, stage.width - insetX * 2)
        let availableHeight = max(0, stage.height - top - bottomInset)
        let width = min(availableWidth, availableHeight * miniAspectRatio)
        let height = width / miniAspectRatio
        let rect = CGRect(
            x: stage.minX + insetX,
            y: stage.minY + top,
            width: width,
            height: height
        )
        return PlayerSurfaceRect(rect: rect, corners: .uniform(inlineCornerRadius))
    }
}

/// Damped spring configuration. `response` is the period of the undamped
/// oscillator (roughly how long the move takes) and `dampingFraction` controls
/// overshoot (1 = critically damped).
public struct PlayerSpringSpec: Equatable, Sendable {
    public let response: Double
    public let dampingFraction: Double

    public init(response: Double, dampingFraction: Double) {
        self.response = response
        self.dampingFraction = dampingFraction
    }

    public var stiffness: Double {
        let omega = 2 * Double.pi / max(response, 0.05)
        return omega * omega
    }

    public var damping: Double {
        2 * max(dampingFraction, 0.01) * sqrt(stiffness)
    }

    public static let programmaticMinimize = PlayerSpringSpec(response: 0.34, dampingFraction: 0.88)
    public static let programmaticRestore = PlayerSpringSpec(response: 0.40, dampingFraction: 0.86)
    public static let minimizeRelease = PlayerSpringSpec(response: 0.36, dampingFraction: 0.86)
    public static let restoreRelease = PlayerSpringSpec(response: 0.40, dampingFraction: 0.84)
    public static let cancel = PlayerSpringSpec(response: 0.30, dampingFraction: 0.92)
    public static let close = PlayerSpringSpec(response: 0.22, dampingFraction: 0.90)
    public static let fullscreen = PlayerSpringSpec(response: 0.36, dampingFraction: 0.88)
}

/// Pure, deterministic damped-spring integrator for a single progress value.
/// Advances in fixed sub-steps so large frame gaps cannot destabilize it.
public struct PlayerSpringSolver: Equatable, Sendable {
    public let spec: PlayerSpringSpec
    public var position: Double
    public var velocity: Double
    public var target: Double
    public private(set) var elapsed: Double = 0

    public static let settlePositionTolerance: Double = 0.0008
    public static let settleVelocityTolerance: Double = 0.01
    public static let maximumDuration: Double = 1.2
    static let maximumStep: Double = 1.0 / 20.0
    static let maximumSubstep: Double = 1.0 / 240.0

    public init(position: Double, velocity: Double, target: Double, spec: PlayerSpringSpec) {
        self.spec = spec
        self.position = position
        self.velocity = velocity
        self.target = target
    }

    public var isSettled: Bool {
        abs(position - target) <= Self.settlePositionTolerance
            && abs(velocity) <= Self.settleVelocityTolerance
    }

    /// Advances by `dt` seconds. Returns `true` once the spring has settled
    /// (or reached `maximumDuration`), at which point position snaps to
    /// `target` and velocity to zero.
    @discardableResult
    public mutating func advance(by dt: TimeInterval) -> Bool {
        guard dt > 0, dt.isFinite else { return isSettled }
        let clampedStep = min(dt, Self.maximumStep)
        elapsed += clampedStep
        var remaining = clampedStep
        let k = spec.stiffness
        let c = spec.damping

        while remaining > 0 {
            let h = min(Self.maximumSubstep, remaining)
            let acceleration = -k * (position - target) - c * velocity
            velocity += acceleration * h
            position += velocity * h
            remaining -= h
        }

        if isSettled || elapsed >= Self.maximumDuration {
            position = target
            velocity = 0
            return true
        }
        return false
    }
}

/// Result of a finished interactive gesture: the last preview progress, the
/// release velocity (progress per second), the projected landing progress,
/// and whether the gesture should commit to the target endpoint.
public struct PlayerGestureRelease: Equatable, Sendable {
    public let progress: CGFloat
    public let velocity: CGFloat
    public let projected: CGFloat
    public let shouldCommit: Bool

    public init(progress: CGFloat, velocity: CGFloat, projected: CGFloat, shouldCommit: Bool) {
        self.progress = progress
        self.velocity = velocity
        self.projected = projected
        self.shouldCommit = shouldCommit
    }

    public static let cancelled = PlayerGestureRelease(progress: 0, velocity: 0, projected: 0, shouldCommit: false)
}

/// Decides whether an upward pull needs the two-bump safeguard. It only does
/// right after the page reached the top (within the last half second), when a
/// continuing scroll/momentum could otherwise dock the player accidentally.
/// An idle page at the top minimizes on the first pull.
public enum WatchPullTriggerPolicy {
    public static let recentTopEntryWindow: TimeInterval = 0.5

    public static func requiresConfirmation(topEntryTime: TimeInterval?,
                                            now: TimeInterval) -> Bool {
        guard let topEntryTime else { return false }
        let elapsed = now - topEntryTime
        return elapsed >= 0 && elapsed <= recentTopEntryWindow
    }
}

/// Requires two deliberate upward pull gestures before minimizing when the top
/// was just reached: the first arms the action for a short window, the second
/// confirms it. A pull from an idle top minimizes immediately.
public struct WatchPullConfirmationGate: Equatable, Sendable {
    public static let defaultWindow: TimeInterval = 3.0
    public private(set) var armedUntil: TimeInterval?

    public init() {}

    /// Returns whether a committed pull may minimize now. When confirmation is
    /// required and no live arm exists, arms the gate for `window` seconds and
    /// returns `false`.
    public mutating func shouldMinimize(at time: TimeInterval,
                                        requiresConfirmation: Bool = true,
                                        window: TimeInterval = defaultWindow) -> Bool {
        if let armedUntil {
            if time <= armedUntil {
                self.armedUntil = nil
                return true
            }
            self.armedUntil = nil
        }
        guard requiresConfirmation else { return true }
        armedUntil = time + window
        return false
    }

    public mutating func cancel() {
        armedUntil = nil
    }

    public var isArmed: Bool { armedUntil != nil }
}

/// Accumulates one continuous pull/restore gesture into progress and release
/// velocity, then projects forward to decide whether to commit or cancel. Raw
/// distance always follows gesture travel toward the target endpoint.
public struct PlayerGestureTracker: Equatable, Sendable {
    public let fullTravel: CGFloat
    public let activationDistance: CGFloat
    public let commitThreshold: CGFloat
    public let projectionHorizon: TimeInterval

    public private(set) var isTracking = false
    public private(set) var rawDistance: CGFloat = 0
    public private(set) var progress: CGFloat = 0
    public private(set) var velocity: CGFloat = 0
    private var previousRawDistance: CGFloat = 0
    private var lastTime: TimeInterval = 0
    private var hasSample = false

    public init(fullTravel: CGFloat = 160,
                activationDistance: CGFloat = 4,
                commitThreshold: CGFloat = 0.45,
                projectionHorizon: TimeInterval = 0.14) {
        self.fullTravel = fullTravel
        self.activationDistance = activationDistance
        self.commitThreshold = commitThreshold
        self.projectionHorizon = projectionHorizon
    }

    /// True once the dead zone has been crossed and the gesture is driving the
    /// transition.
    public var isActive: Bool {
        isTracking && rawDistance >= activationDistance
    }

    public mutating func begin(at time: TimeInterval) {
        isTracking = true
        rawDistance = 0
        progress = 0
        velocity = 0
        previousRawDistance = 0
        lastTime = time
        hasSample = false
    }

    /// Updates with cumulative raw gesture distance. Returns whether the dead
    /// zone has been crossed and the gesture is actively driving the surface.
    @discardableResult
    public mutating func update(rawDistance: CGFloat, at time: TimeInterval) -> Bool {
        guard isTracking else { return false }
        let distance = rawDistance.isFinite ? max(0, rawDistance) : 0
        self.rawDistance = distance
        progress = PlayerStageGeometry.rubberProgress(distance: distance, fullTravel: fullTravel)

        let dt = time - lastTime
        if !hasSample {
            hasSample = true
            previousRawDistance = distance
            lastTime = time
            velocity = 0
        } else if dt > 0.0005 {
            let rawInstant = (distance - previousRawDistance) / fullTravel / CGFloat(dt)
            let instantaneous = min(6, max(-6, rawInstant))
            // Light smoothing removes pointer jitter while keeping release
            // velocity responsive.
            velocity = velocity == 0 ? instantaneous : velocity * 0.55 + instantaneous * 0.45
            previousRawDistance = distance
            lastTime = time
        }
        return isActive
    }

    /// Ends the gesture and returns the release verdict. Always stops tracking.
    public mutating func end(at time: TimeInterval) -> PlayerGestureRelease {
        guard isTracking else { return .cancelled }
        let timeSinceSample = time - lastTime
        let releaseVelocity: CGFloat = hasSample && timeSinceSample <= 0.12 ? velocity : 0
        let projected = progress + releaseVelocity * CGFloat(projectionHorizon)
        let release = PlayerGestureRelease(
            progress: progress,
            velocity: releaseVelocity,
            projected: projected,
            shouldCommit: isActive && projected >= commitThreshold
        )
        cancel()
        return release
    }

    public mutating func cancel() {
        isTracking = false
        rawDistance = 0
        progress = 0
        velocity = 0
        previousRawDistance = 0
        lastTime = 0
        hasSample = false
    }
}

/// Configuration for one interactive player gesture.
public struct PlayerGestureSpec: Equatable, Sendable {
    public var fullTravel: CGFloat
    public var activationDistance: CGFloat
    public var commitThreshold: CGFloat
    public var projectionHorizon: TimeInterval

    public init(fullTravel: CGFloat, activationDistance: CGFloat,
                commitThreshold: CGFloat, projectionHorizon: TimeInterval) {
        self.fullTravel = fullTravel
        self.activationDistance = activationDistance
        self.commitThreshold = commitThreshold
        self.projectionHorizon = projectionHorizon
    }

    /// Pull gesture from the inline player toward the mini player.
    public static let pull = PlayerGestureSpec(
        fullTravel: 240, activationDistance: 6, commitThreshold: 0.5, projectionHorizon: 0.12
    )

    /// Scroll-down / pull gesture from the mini player toward restore.
    public static let miniRestore = PlayerGestureSpec(
        fullTravel: 180, activationDistance: 4, commitThreshold: 0.35, projectionHorizon: 0.14
    )

    public func makeTracker() -> PlayerGestureTracker {
        PlayerGestureTracker(
            fullTravel: fullTravel,
            activationDistance: activationDistance,
            commitThreshold: commitThreshold,
            projectionHorizon: projectionHorizon
        )
    }
}
