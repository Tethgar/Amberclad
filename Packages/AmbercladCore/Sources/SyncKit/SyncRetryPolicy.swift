import Foundation

/// Retry/backoff schedule for outbox row attempts. Pure and clock-free: the
/// engine injects `now` and the jitter random value.
public struct RetryPolicy: Sendable, Equatable, Codable {
    public var base: TimeInterval
    public var factor: Double
    public var maxDelay: TimeInterval
    public var jitterFraction: Double
    public var maxCompletionAttempts: Int
    public var maxExplicitAttempts: Int

    public init(base: TimeInterval = 1, factor: Double = 2, maxDelay: TimeInterval = 60,
                jitterFraction: Double = 0.2, maxCompletionAttempts: Int = 5,
                maxExplicitAttempts: Int = 3) {
        self.base = base
        self.factor = factor
        self.maxDelay = maxDelay
        self.jitterFraction = jitterFraction
        self.maxCompletionAttempts = maxCompletionAttempts
        self.maxExplicitAttempts = maxExplicitAttempts
    }

    public static let `default` = RetryPolicy()

    /// Delay before retry `attempt` (1-based). Exponential growth
    /// `base * factor^(attempt - 1)` capped at `maxDelay`, then jittered by
    /// `1 + (random * 2 - 1) * jitterFraction` (`random` 0.5 = no jitter).
    /// The result is clamped to `0...maxDelay`.
    public func delay(attempt: Int, random: Double = 0.5) -> TimeInterval {
        guard attempt >= 1 else { return 0 }
        let exponent = Double(min(attempt - 1, 32))
        let grown = base * pow(factor, exponent)
        let capped = min(maxDelay, max(0, grown))
        let clampedRandom = min(max(random, 0), 1)
        let jittered = capped * (1 + (clampedRandom * 2 - 1) * jitterFraction)
        return min(maxDelay, max(0, jittered))
    }

    /// Attempts allowed before giving up: completion-affecting rows use
    /// `maxCompletionAttempts`, explicit intents use `maxExplicitAttempts`.
    public func maxAttempts(explicit: Bool) -> Int {
        max(0, explicit ? maxExplicitAttempts : maxCompletionAttempts)
    }

    /// True once `attempts` (already made) have exhausted the budget.
    public func givesUp(attempts: Int, explicit: Bool) -> Bool {
        attempts >= maxAttempts(explicit: explicit)
    }

    public func canRetry(attempts: Int, explicit: Bool) -> Bool {
        !givesUp(attempts: attempts, explicit: explicit)
    }
}

/// Calibratable timing defaults (PLAN.md Appendix C.2/C.5). All values are
/// overridable; live calibration of the settle windows remains an open task.
public struct SyncTiming: Sendable, Equatable, Codable {
    /// Tracker heartbeat while playing.
    public var heartbeat: TimeInterval
    /// Settle window before confirming a `mayComplete` timeline / scrobble.
    public var settleDelay: TimeInterval
    /// Settle window before confirming an explicit scrobble/unscrobble.
    public var explicitSettleDelay: TimeInterval
    /// Upper bound for the quit-time flush.
    public var terminationFlushTimeout: TimeInterval
    /// Upper bound for flushing the old scope on a scope switch.
    public var scopeSwitchFlushTimeout: TimeInterval
    /// Remote-change polling interval while active.
    public var pollInterval: TimeInterval
    /// Burst debounce for remote invalidation hints.
    public var remoteDebounce: TimeInterval
    /// Mirror progress write throttle during playback.
    public var mirrorWriteInterval: TimeInterval

    public init(heartbeat: TimeInterval = 10, settleDelay: TimeInterval = 1.0,
                explicitSettleDelay: TimeInterval = 1.5, terminationFlushTimeout: TimeInterval = 1.2,
                scopeSwitchFlushTimeout: TimeInterval = 1.5, pollInterval: TimeInterval = 10,
                remoteDebounce: TimeInterval = 0.5, mirrorWriteInterval: TimeInterval = 5) {
        self.heartbeat = heartbeat
        self.settleDelay = settleDelay
        self.explicitSettleDelay = explicitSettleDelay
        self.terminationFlushTimeout = terminationFlushTimeout
        self.scopeSwitchFlushTimeout = scopeSwitchFlushTimeout
        self.pollInterval = pollInterval
        self.remoteDebounce = remoteDebounce
        self.mirrorWriteInterval = mirrorWriteInterval
    }

    public static let `default` = SyncTiming()
}
