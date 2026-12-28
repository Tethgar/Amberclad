import CoreGraphics
import Foundation

// Pure scroll-gesture state for the persistent player's inline ↔ mini
// interactions (Phase 5, Wave B, Step 8). Ports SwifTube's
// `WatchMiniPlayerPullEligibility` / `MiniPlayerExpandScrollMonitor` decision
// rules into engine-free, UI-free values so the monitors only translate
// AppKit events and the sequencing is unit-tested in PlaybackKit.

/// Eligibility + accumulation state for the player page's pull-to-minimize
/// scroll gesture.
///
/// Eligibility is latched when the scroll gesture begins: the pointer must be
/// inside the page, the page at its top, not over a nested scroll view, and
/// the event must not be momentum. Leaving the top during the gesture
/// permanently invalidates it — reversing back to the top in the same gesture
/// never starts a minimize. Raw travel accumulates in AppKit's
/// scroll-content direction (positive `scrollingDeltaY` = toward the top);
/// the transition begins once travel crosses the gesture spec's activation
/// distance. The caller still needs the model's release verdict: this gate
/// only decides when to begin/move/end/abort the gesture.
public struct PullToMinimizeGate: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Not eligible (or already invalidated): leave the event to the page.
        case ignore
        /// Eligible and below activation: raw travel is accumulating.
        case accumulate(rawDistance: CGFloat)
        /// Crossed activation: begin the minimize gesture, then move it to
        /// `rawDistance` (cumulative travel since the gesture began).
        case begin(rawDistance: CGFloat)
        /// Transition is active: move it to cumulative `rawDistance`.
        case move(rawDistance: CGFloat)
        /// Transition is active and the gesture ended normally: end it and
        /// let the model decide commit vs cancel from its own tracker.
        case end
        /// Transition is active and must abort (page left the top, nested
        /// scroll view, horizontal takeover, cancelled phase).
        case cancel
        /// Page left the top before activation: no pull from this gesture.
        case dead
    }

    public let activationDistance: CGFloat
    public private(set) var isEligible = false
    public private(set) var didBeginTransition = false
    public private(set) var rawDistance: CGFloat = 0

    public init(activationDistance: CGFloat = PlayerGestureSpec.pull.activationDistance) {
        self.activationDistance = max(0.5, activationDistance)
    }

    /// Clears all state (end, cancel, teardown).
    public mutating func reset() {
        isEligible = false
        didBeginTransition = false
        rawDistance = 0
    }

    /// A scroll gesture began. Eligibility is latched here and nowhere else.
    /// Returns whether the gesture is eligible to become a pull.
    @discardableResult
    public mutating func begin(pointerInside: Bool, pageAtTop: Bool,
                               overNestedScroll: Bool = false,
                               isMomentum: Bool = false) -> Bool {
        didBeginTransition = false
        rawDistance = 0
        isEligible = pointerInside && pageAtTop && !overNestedScroll && !isMomentum
        return isEligible
    }

    /// One scroll sample inside the gesture.
    /// - Parameters:
    ///   - deltaY: AppKit `scrollingDeltaY` (positive = toward the top in
    ///     scroll-content direction; negative samples only reduce accumulated
    ///     travel back toward zero).
    ///   - pageAtTop: whether the page is currently at its top.
    ///   - horizontal: true when the sample is dominated by horizontal travel.
    @discardableResult
    public mutating func sample(deltaY: CGFloat, pageAtTop: Bool,
                                horizontal: Bool = false) -> Decision {
        guard isEligible else { return .ignore }
        guard pageAtTop else {
            let wasTransition = didBeginTransition
            reset()
            return wasTransition ? .cancel : .dead
        }
        if horizontal {
            let wasTransition = didBeginTransition
            reset()
            return wasTransition ? .cancel : .ignore
        }
        let delta = deltaY.isFinite ? deltaY : 0
        rawDistance = max(0, rawDistance + delta)
        if didBeginTransition {
            return .move(rawDistance: rawDistance)
        }
        if rawDistance >= activationDistance {
            didBeginTransition = true
            return .begin(rawDistance: rawDistance)
        }
        return .accumulate(rawDistance: rawDistance)
    }

    /// The scroll gesture ended (trackpad `.ended` or the discrete-wheel
    /// settle timer). Applies the final eligibility check before ending.
    @discardableResult
    public mutating func end(pageAtTop: Bool = true, horizontal: Bool = false) -> Decision {
        guard isEligible else {
            reset()
            return .ignore
        }
        if !pageAtTop || horizontal {
            let wasTransition = didBeginTransition
            reset()
            return wasTransition ? .cancel : .ignore
        }
        let wasTransition = didBeginTransition
        reset()
        return wasTransition ? .end : .ignore
    }

    /// The scroll gesture was cancelled by the system (or the monitor).
    @discardableResult
    public mutating func cancel() -> Decision {
        guard isEligible else {
            reset()
            return .ignore
        }
        let wasTransition = didBeginTransition
        reset()
        return wasTransition ? .cancel : .ignore
    }
}

/// Eligibility + accumulation state for the docked mini player's scroll-down
/// restore gesture.
///
/// The pointer must be over the mini's rect when the gesture begins; momentum
/// never starts or continues one. Downward scrolling (negative
/// `scrollingDeltaY` in AppKit's scroll-content direction) accumulates travel;
/// a sample scrolling the other way, or dominated by horizontal travel,
/// aborts an active transition. The model still computes the release verdict.
public struct MiniRestoreScrollGate: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        /// Not eligible (or the gesture was aborted): leave the event.
        case ignore
        /// Eligible and below activation: raw travel is accumulating.
        case accumulate(rawDistance: CGFloat)
        /// Crossed activation: begin the restore gesture, then move it to
        /// `rawDistance`.
        case begin(rawDistance: CGFloat)
        /// Transition is active: move it to cumulative `rawDistance`.
        case move(rawDistance: CGFloat)
        /// Transition is active and the gesture ended: let the model decide
        /// commit vs cancel from its own tracker.
        case end
        /// Transition is active and must abort (reverse scroll, horizontal).
        case cancel
    }

    public let activationDistance: CGFloat
    public private(set) var isEligible = false
    public private(set) var didBeginTransition = false
    public private(set) var rawDistance: CGFloat = 0

    public init(activationDistance: CGFloat = PlayerGestureSpec.miniRestore.activationDistance) {
        self.activationDistance = max(0.5, activationDistance)
    }

    public mutating func reset() {
        isEligible = false
        didBeginTransition = false
        rawDistance = 0
    }

    /// A scroll gesture began over the docked mini. Returns eligibility.
    @discardableResult
    public mutating func begin(pointerInside: Bool, isMomentum: Bool = false) -> Bool {
        didBeginTransition = false
        rawDistance = 0
        isEligible = pointerInside && !isMomentum
        return isEligible
    }

    /// One scroll sample. `deltaY` is AppKit `scrollingDeltaY`: downward
    /// scroll (the restore direction for the mini) is negative, so travel
    /// accumulates `-deltaY`.
    @discardableResult
    public mutating func sample(deltaY: CGFloat, horizontal: Bool = false) -> Decision {
        guard isEligible else { return .ignore }
        if horizontal {
            let was = didBeginTransition
            reset()
            return was ? .cancel : .ignore
        }
        let delta = deltaY.isFinite ? deltaY : 0
        guard delta < 0 else {
            let was = didBeginTransition
            reset()
            return was ? .cancel : .ignore
        }
        rawDistance = max(0, rawDistance - delta)
        if didBeginTransition {
            return .move(rawDistance: rawDistance)
        }
        if rawDistance >= activationDistance {
            didBeginTransition = true
            return .begin(rawDistance: rawDistance)
        }
        return .accumulate(rawDistance: rawDistance)
    }

    /// The scroll gesture ended normally.
    @discardableResult
    public mutating func end(horizontal: Bool = false) -> Decision {
        guard isEligible else {
            reset()
            return .ignore
        }
        if horizontal {
            let was = didBeginTransition
            reset()
            return was ? .cancel : .ignore
        }
        let was = didBeginTransition
        reset()
        return was ? .end : .ignore
    }

    /// The scroll gesture was cancelled by the system (or the monitor).
    @discardableResult
    public mutating func cancel() -> Decision {
        guard isEligible else {
            reset()
            return .ignore
        }
        let was = didBeginTransition
        reset()
        return was ? .cancel : .ignore
    }
}
