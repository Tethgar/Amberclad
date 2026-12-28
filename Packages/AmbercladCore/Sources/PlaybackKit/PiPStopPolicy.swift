import Foundation

/// App-side guard around `PictureInPictureSession.stop()` (AetherEngine 7.86.0).
///
/// The engine's `PictureInPictureSession.isActive` turns `true` at `willStart`,
/// while AVKit is still bringing the PiP window up, and `didStart` follows when
/// the window is actually open (~0.16 s later on macOS 27.3). A
/// `stopPictureInPicture()` issued inside that start window is dropped by
/// AVKit/PIPAgent: no `willStop`/`didStop` ever arrives and the window stays
/// open (`criterion=pip-stop` in the Step 15 gate run, 2026-12-26: stop at
/// 19:17:58.29, `didStart` at 19:17:58.449 — no stop reached PIPAgent).
///
/// This policy therefore:
/// - defers a stop requested during the start transition (`willStart` …
///   `didStart`) until `didStart`, then hands it to AVKit;
/// - re-issues a stop a bounded number of times (`maxRetries`, every
///   `retryInterval`) if an issued stop is not acknowledged by `willStop`,
///   and re-arms on a new request once those retries are exhausted (the
///   issued stops may have been dropped again);
/// - forgets everything when the window closes (`didStop`, failed start, or
///   `$isActive == false`).
///
/// Pure logic: the caller owns the clock and the actual `stop()` call.
public struct PiPStopPolicy: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case none
        /// Call `PictureInPictureSession.stop()` now.
        case stop
    }

    /// Seconds after a stop call at which a retry is due while still active
    /// with no `willStop`.
    public static let retryInterval: TimeInterval = 0.35
    /// Extra stop issues allowed after the first one.
    public static let maxRetries = 2

    /// True from `willStart` until the window is gone.
    public private(set) var isActive = false
    /// True between `willStart` and `didStart`: AVKit is still starting.
    public private(set) var isStarting = false
    /// A stop was handed to AVKit (or `willStop` arrived) and `didStop` has
    /// not yet been seen.
    public private(set) var isStopping = false
    /// A stop was requested while `isStarting`; it is handed to AVKit at
    /// `didStart`.
    public private(set) var isStopPending = false
    private var retriesRemaining = 0
    private var nextRetryAt: TimeInterval?
    /// `willStop` has been seen for the current stop: AVKit acknowledged it
    /// and the window is closing on its own.
    private var isStopAcknowledged = false

    public init() {}

    /// Whether a timed retry is armed (the host can stop polling once false).
    public var hasArmedRetry: Bool { nextRetryAt != nil }

    /// The caller asked to stop PiP now (chrome Exit PiP, menu item, gate).
    /// With no known window this is a no-op; while a start is in flight the
    /// stop is remembered and handed to AVKit at `didStart`.
    public mutating func requestStop(at now: TimeInterval) -> Action {
        guard isActive else { return .none }
        if isStarting {
            isStopPending = true
            return .none
        }
        if isStopping {
            // While a retry is armed the timed loop owns the re-issue, and
            // once AVKit acknowledged the stop (`willStop`) the window is
            // closing on its own — neither is re-issued by hand. But if the
            // retries were exhausted without acknowledgment, the issued stops
            // may have been dropped again (the original defect): re-arm and
            // re-issue so a later Exit PiP press still works.
            guard !hasArmedRetry, !isStopAcknowledged else { return .none }
            armRetry(at: now)
            return .stop
        }
        isStopping = true
        armRetry(at: now)
        return .stop
    }

    /// A PiP lifecycle event from `PictureInPictureSession`. Engine
    /// replacement events (`replacementStarted`/`replaced`/`replacementFailed`)
    /// do not change the stop state and are not fed here.
    public mutating func handle(_ event: PiPEvent, at now: TimeInterval) -> Action {
        switch event {
        case .willStart:
            // `$isActive` already announced the start; keep a stop that was
            // requested in between (before this event was delivered).
            isActive = true
            isStarting = true
            isStopping = false
            isStopAcknowledged = false
            disarmRetry()
            return .none
        case .didStart:
            isActive = true
            isStarting = false
            guard isStopPending else { return .none }
            isStopPending = false
            isStopping = true
            armRetry(at: now)
            return .stop
        case .failedToStart:
            reset()
            return .none
        case .willStop:
            isStarting = false
            isStopping = true
            isStopPending = false
            isStopAcknowledged = true
            disarmRetry()
            return .none
        case .didStop:
            reset()
            return .none
        }
    }

    /// The engine's `$isActive` changed. It turns `true` at `willStart`, so a
    /// rising edge means a start is in flight even if the `willStart` event
    /// has not been delivered yet; `false` means the window is gone (closed
    /// by its own button, a failed replacement, or a stop).
    public mutating func handleActive(_ active: Bool) {
        if active {
            if !isActive {
                isActive = true
                isStarting = true
                isStopping = false
                isStopAcknowledged = false
            }
            return
        }
        reset()
    }

    /// Called periodically while `hasArmedRetry` is true; returns `.stop`
    /// when a re-issue is due (no `willStop` arrived since the last stop).
    public mutating func retryIfDue(at now: TimeInterval) -> Action {
        guard isActive, isStopping, retriesRemaining > 0,
              let due = nextRetryAt, now >= due else {
            return .none
        }
        retriesRemaining -= 1
        if retriesRemaining > 0 {
            nextRetryAt = now + Self.retryInterval
        } else {
            nextRetryAt = nil
        }
        return .stop
    }

    private mutating func armRetry(at now: TimeInterval) {
        retriesRemaining = Self.maxRetries
        nextRetryAt = now + Self.retryInterval
    }

    private mutating func disarmRetry() {
        retriesRemaining = 0
        nextRetryAt = nil
    }

    private mutating func reset() {
        isActive = false
        isStarting = false
        isStopping = false
        isStopPending = false
        isStopAcknowledged = false
        disarmRetry()
    }
}
