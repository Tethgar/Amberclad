import Foundation

/// Why a reconciliation pass was requested. Lifecycle/reconnect/manual
/// triggers poll immediately; `.timer` only when the poll interval is due.
public enum ReconcileReason: String, Sendable, Equatable, Codable {
    case launch
    case wake
    case activation
    case reconnect
    case manualRefresh
    case timer
    case afterAmbiguousSend
}

/// A remote invalidation hint: one or more keys changed server-side (from a
/// push source or a manual refresh). Hints are advisory only; correctness
/// never depends on them (polling is the backstop).
public struct RemoteHint: Sendable, Equatable, Codable {
    public var ratingKeys: [String]
    public var receivedAt: TimeInterval

    public init(ratingKeys: [String], receivedAt: TimeInterval = 0) {
        self.ratingKeys = ratingKeys
        self.receivedAt = receivedAt
    }

    public static func hint(for ratingKey: String, at receivedAt: TimeInterval) -> RemoteHint {
        RemoteHint(ratingKeys: [ratingKey], receivedAt: receivedAt)
    }
}

/// Pure remote-change monitor logic: when the periodic poll is due and how
/// hint bursts debounce into one reconcile batch. Clock-injected and
/// deterministic.
public struct RemoteMonitorState: Sendable, Equatable {
    /// Whether the scope is active (app foregrounded/playback-capable) and may poll.
    public var isActive: Bool
    /// Poll interval while active (10 s by default, PLAN.md Appendix C.5).
    public var pollInterval: TimeInterval
    /// Hint debounce window (500 ms by default).
    public var debounceInterval: TimeInterval
    /// When the last poll/reconcile actually ran; nil means "poll now".
    public var lastPollAt: TimeInterval?
    /// Keys accumulated since the last consumed hint batch.
    public var pendingHintKeys: Set<String>
    /// When the pending hint batch becomes due (trailing debounce).
    public var hintDueAt: TimeInterval?
    /// True when a consumed hint changed something the hub list should reload.
    public var hubInvalidationPending: Bool
    /// Keys with an active local playback session; hints never overwrite the
    /// active playhead for these keys.
    public var activeRatingKeys: Set<String>

    public init(pollInterval: TimeInterval = SyncTiming.default.pollInterval,
                debounceInterval: TimeInterval = SyncTiming.default.remoteDebounce) {
        self.isActive = false
        self.pollInterval = pollInterval
        self.debounceInterval = debounceInterval
        self.lastPollAt = nil
        self.pendingHintKeys = []
        self.hintDueAt = nil
        self.hubInvalidationPending = false
        self.activeRatingKeys = []
    }

    /// Activate/deactivate the monitor. Activation makes a poll due
    /// immediately; deactivation pauses polling and drops pending hints.
    public mutating func setActive(_ active: Bool, now: TimeInterval) {
        let wasActive = isActive
        isActive = active
        if active {
            if !wasActive { lastPollAt = nil }
        } else {
            pendingHintKeys.removeAll()
            hintDueAt = nil
        }
    }

    /// Reconnect / manual refresh / wake: poll as soon as possible.
    public mutating func requestImmediatePoll() {
        lastPollAt = nil
    }

    public func pollDue(now: TimeInterval) -> Bool {
        guard isActive else { return false }
        guard let lastPollAt else { return true }
        return now - lastPollAt >= pollInterval
    }

    public mutating func notePoll(now: TimeInterval) {
        lastPollAt = now
    }

    public mutating func setActiveKey(_ ratingKey: String, active: Bool) {
        if active {
            activeRatingKeys.insert(ratingKey)
        } else {
            activeRatingKeys.remove(ratingKey)
        }
    }

    /// Records a hint; a burst of hints collapses into one batch that becomes
    /// due `debounceInterval` after the last hint.
    public mutating func noteHint(_ hint: RemoteHint, now: TimeInterval) {
        let keys = hint.ratingKeys.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return }
        pendingHintKeys.formUnion(keys)
        hintDueAt = now + debounceInterval
        hubInvalidationPending = true
    }

    /// Keys whose hint batch is due, or nil when nothing is due yet.
    public func dueHintKeys(now: TimeInterval) -> [String]? {
        guard let hintDueAt, now >= hintDueAt, !pendingHintKeys.isEmpty else { return nil }
        return pendingHintKeys.sorted()
    }

    /// Drains the accumulated hint keys (after `dueHintKeys(now:)` reported them due).
    public mutating func consumeHintKeys() -> [String] {
        let keys = pendingHintKeys.sorted()
        pendingHintKeys.removeAll()
        hintDueAt = nil
        return keys
    }

    /// Whether a hint batch touches a key with an active local session. Such a
    /// hint may refresh watched state but must never overwrite the playhead.
    public func touchesActiveKey(_ keys: [String]) -> Bool {
        !activeRatingKeys.isDisjoint(with: keys)
    }

    /// Returns and clears the pending hub-invalidation flag.
    public mutating func takeHubInvalidation() -> Bool {
        defer { hubInvalidationPending = false }
        return hubInvalidationPending
    }
}
