import Foundation
import PlexKit
import PlaybackKit

/// Scope every sync command belongs to. Commands produced under a different
/// scope than the active one are dropped by the service, never replayed.
public struct SyncScope: Sendable, Equatable, Hashable, Codable {
    public var serverID: String
    public var userID: String

    public init(serverID: String, userID: String) {
        self.serverID = serverID
        self.userID = userID
    }
}

/// A durable, plain-data sync command, emitted by the tracker and sent by the
/// service. Persisting these as-is is the Phase 4 outbox seam.
public struct SyncCommand: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: Sendable, Equatable, Codable {
        case timeline(TimelineReport)
        case scrobble
        /// Explicit undo of a watched state (never emitted by the tracker;
        /// enqueued by the engine for explicit intents).
        case unscrobble
        case refetch
    }

    public var id: Int
    public var ratingKey: String
    public var scope: SyncScope
    public var kind: Kind
    /// True when this timeline report is at/after the completion threshold
    /// (server may auto-complete it); not a wire field.
    public var mayComplete: Bool
    /// The playback session that produced this command, stamped by the
    /// tracker so outbox rows stay grouped per session across restarts.
    public var sessionID: UUID
    /// True for user-initiated intents (mark watched/unwatched) rather than
    /// automatic playback-driven commands.
    public var explicit: Bool

    public init(id: Int, ratingKey: String, scope: SyncScope, kind: Kind, mayComplete: Bool = false,
                sessionID: UUID = UUID(), explicit: Bool = false) {
        self.id = id
        self.ratingKey = ratingKey
        self.scope = scope
        self.kind = kind
        self.mayComplete = mayComplete
        self.sessionID = sessionID
        self.explicit = explicit
    }

    enum CodingKeys: String, CodingKey {
        case id, ratingKey, scope, kind, mayComplete, sessionID, explicit
    }

    /// Tolerant decoding: payloads written before `sessionID`/`explicit`
    /// existed still decode (defaulting to a fresh id and a passive command).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        ratingKey = try container.decode(String.self, forKey: .ratingKey)
        scope = try container.decode(SyncScope.self, forKey: .scope)
        kind = try container.decode(Kind.self, forKey: .kind)
        mayComplete = try container.decodeIfPresent(Bool.self, forKey: .mayComplete) ?? false
        sessionID = try container.decodeIfPresent(UUID.self, forKey: .sessionID) ?? UUID()
        explicit = try container.decodeIfPresent(Bool.self, forKey: .explicit) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(ratingKey, forKey: .ratingKey)
        try container.encode(scope, forKey: .scope)
        try container.encode(kind, forKey: .kind)
        try container.encode(mayComplete, forKey: .mayComplete)
        try container.encode(sessionID, forKey: .sessionID)
        try container.encode(explicit, forKey: .explicit)
    }

    public var timelineReport: TimelineReport? {
        if case .timeline(let report) = kind { return report }
        return nil
    }
}

/// Named semantic event in a playback sync session. `progress`/`tick` update
/// the playhead; the rest are state transitions that usually emit at once.
public enum PlaybackSyncEvent: Sendable, Equatable {
    case started
    case progress(timeMs: Int)
    case paused(timeMs: Int)
    case resumed(timeMs: Int)
    case seeked(timeMs: Int)
    case buffering(Bool, timeMs: Int)
    case ended(timeMs: Int)
    case stopped(timeMs: Int)
    case tick(timeMs: Int)
}

public enum RefetchReason: String, Sendable, Equatable, Codable {
    case confirmComplete
    case afterIgnore
    case afterProgressPastThreshold
    /// A scrobble send failed after its transport retry: the request may or
    /// may not have committed server-side (lost response). Refetch first and
    /// let the count check decide — never re-emit a completion-shaped report
    /// that could auto-complete on top of an applied scrobble (M4).
    case afterScrobbleFailure
}

/// Event-sourced watch-state tracker. Pure, deterministic, clock-injected.
///
/// Contract (live-verified 2026-12-24 on ep `1142`, PMS 1.43.6):
/// - The first emitted report is always a `playing` report at the current
///   position, never a `stopped`/completion-shaped one.
/// - A first report already past the threshold is acked `ignore`; the tracker
///   then refetches and, only if `viewCount` did not increase, emits one
///   explicit `scrobble` (never a duplicate when another path completed it).
/// - Threshold crossing on an established `playing` report: ack `complete`
///   means completion already happened → refetch to confirm, never scrobble;
///   ack `progress` past threshold → refetch, scrobble only if `viewCount`
///   is unchanged. One completion per logical session.
/// - Immediate on play/pause/seek/stop; 10 s heartbeat while playing only;
///   nothing during rebuffering/recovery; never a report at time 0.
/// - `ended`: ensure completion via a final `playing` report at/past the
///   threshold, else a `stopped` report.
/// - Scope is tagged on every command; a scope change freezes the tracker.
/// - `now` is wall-clock **Unix epoch** seconds: it drives both the cadence
///   arithmetic (relative) and each report's `updated` field (absolute).
public struct PlaybackSyncTracker: Sendable {
    public let scope: SyncScope
    public let sessionID: UUID
    public let ratingKey: String
    public let durationMs: Int
    public let policy: WatchPolicy
    public let markers: [PlaybackMarker]
    /// View count observed before playback (nil → 0 / unwatched).
    public private(set) var baselineViewCount: Int
    public let heartbeatInterval: TimeInterval

    public enum Mode: String, Sendable, Equatable, Codable {
        case notStarted
        case playing
        case paused
        case buffering
        case ended
        case stopped
    }

    public struct PendingReport: Sendable, Equatable, Codable {
        public var report: TimelineReport
        public var mayComplete: Bool

        public init(report: TimelineReport, mayComplete: Bool) {
            self.report = report
            self.mayComplete = mayComplete
        }
    }

    /// Complete, versioned snapshot of the tracker's state so a session can
    /// be resumed after a crash or relaunch without changing its completion
    /// guarantees. Persisted in the same transaction as its outbox rows.
    public struct Snapshot: Sendable, Equatable, Codable {
        public static let currentVersion = 1

        public var version: Int = Snapshot.currentVersion
        public var mode: Mode
        public var currentTimeMs: Int
        public var lastEmittedAt: TimeInterval
        public var nextCommandID: Int
        public var pending: [Int: PendingReport]
        public var firstReportSent: Bool
        public var completionHandled: Bool
        public var scrobbleSent: Bool
        public var awaitingRefetch: RefetchReason?
        public var confirmationInFlight: Bool
        public var lastConfirmationAt: TimeInterval?
        public var frozen: Bool
        public var policy: WatchPolicy
        public var markers: [PlaybackMarker]
        public var baselineViewCount: Int
        public var heartbeatInterval: TimeInterval
        public var scope: SyncScope
        public var sessionID: UUID
        public var ratingKey: String
        public var durationMs: Int
    }

    private var mode: Mode = .notStarted
    private var currentTimeMs: Int = 0
    private var lastEmittedAt: TimeInterval
    private var nextCommandID: Int = 1
    private var pending: [Int: PendingReport] = [:]
    private var firstReportSent = false
    private var completionHandled = false
    private var scrobbleSent = false
    private var awaitingRefetch: RefetchReason?
    /// True while a `.afterScrobbleFailure` confirmation refetch has been
    /// issued but neither resolved (`refetchResult`) nor failed
    /// (`refetchFailed`) — prevents a second confirmation in flight (M5).
    private var confirmationInFlight = false
    private var lastConfirmationAt: TimeInterval?
    private var frozen = false

    public init(scope: SyncScope, sessionID: UUID = UUID(), ratingKey: String, durationMs: Int,
                startTimeMs: Int, viewCountAtStart: Int?, policy: WatchPolicy,
                markers: [PlaybackMarker] = [], heartbeatInterval: TimeInterval = 10,
                now: TimeInterval) {
        self.scope = scope
        self.sessionID = sessionID
        self.ratingKey = ratingKey
        self.durationMs = max(0, durationMs)
        self.policy = policy
        self.markers = markers
        self.baselineViewCount = viewCountAtStart ?? 0
        self.heartbeatInterval = heartbeatInterval
        self.currentTimeMs = max(0, startTimeMs)
        self.lastEmittedAt = now - heartbeatInterval // allow an immediate first heartbeat
    }

    /// Restores a tracker from a persisted snapshot. Returns nil when the
    /// snapshot was written by an unknown (newer) version — callers must not
    /// guess at state they cannot interpret.
    public init?(restoring snapshot: Snapshot) {
        guard snapshot.version == Snapshot.currentVersion else { return nil }
        self.scope = snapshot.scope
        self.sessionID = snapshot.sessionID
        self.ratingKey = snapshot.ratingKey
        self.durationMs = max(0, snapshot.durationMs)
        self.policy = snapshot.policy
        self.markers = snapshot.markers
        self.baselineViewCount = snapshot.baselineViewCount
        self.heartbeatInterval = snapshot.heartbeatInterval
        self.mode = snapshot.mode
        self.currentTimeMs = max(0, snapshot.currentTimeMs)
        self.lastEmittedAt = snapshot.lastEmittedAt
        self.nextCommandID = snapshot.nextCommandID
        self.pending = snapshot.pending
        self.firstReportSent = snapshot.firstReportSent
        self.completionHandled = snapshot.completionHandled
        self.scrobbleSent = snapshot.scrobbleSent
        self.awaitingRefetch = snapshot.awaitingRefetch
        self.confirmationInFlight = snapshot.confirmationInFlight
        self.lastConfirmationAt = snapshot.lastConfirmationAt
        self.frozen = snapshot.frozen
    }

    /// Capture every private field needed to continue this session exactly
    /// where it left off.
    public func snapshot() -> Snapshot {
        Snapshot(
            mode: mode,
            currentTimeMs: currentTimeMs,
            lastEmittedAt: lastEmittedAt,
            nextCommandID: nextCommandID,
            pending: pending,
            firstReportSent: firstReportSent,
            completionHandled: completionHandled,
            scrobbleSent: scrobbleSent,
            awaitingRefetch: awaitingRefetch,
            confirmationInFlight: confirmationInFlight,
            lastConfirmationAt: lastConfirmationAt,
            frozen: frozen,
            policy: policy,
            markers: markers,
            baselineViewCount: baselineViewCount,
            heartbeatInterval: heartbeatInterval,
            scope: scope,
            sessionID: sessionID,
            ratingKey: ratingKey,
            durationMs: durationMs
        )
    }

    // MARK: - Facts for diagnostics/tests

    public var isCompletionHandled: Bool { completionHandled }
    public var hasSentScrobble: Bool { scrobbleSent }
    public var hasSentFirstReport: Bool { firstReportSent }
    /// Latest known playhead in milliseconds (the position persisted for
    /// resume/recovery; never zero unless no position was ever observed).
    public var playheadMs: Int { currentTimeMs }
    /// Why a confirmation refetch is pending/resolved, if any.
    public var awaitingRefetchReason: RefetchReason? { awaitingRefetch }
    /// True while a `.afterScrobbleFailure` confirmation refetch is awaiting
    /// its outcome (or the heartbeat re-issue cadence after a failure).
    public var isConfirmationInFlight: Bool { confirmationInFlight }
    public var currentMode: String {
        switch mode {
        case .notStarted: return "notStarted"
        case .playing: return "playing"
        case .paused: return "paused"
        case .buffering: return "buffering"
        case .ended: return "ended"
        case .stopped: return "stopped"
        }
    }
    public var pendingReportIDs: [Int] { pending.keys.sorted() }

    // MARK: - Events

    public mutating func handle(_ event: PlaybackSyncEvent, now: TimeInterval) -> [SyncCommand] {
        guard !frozen else { return [] }
        switch event {
        case .started:
            guard mode == .notStarted else { return [] }
            mode = .playing
            return emitTimeline(state: "playing", timeMs: currentTimeMs, now: now, force: true)

        case .progress(let timeMs):
            guard mode == .playing else { return [] }
            currentTimeMs = max(0, timeMs)
            return heartbeatIfDue(now: now)

        case .tick(let timeMs):
            guard mode == .playing else { return [] }
            currentTimeMs = max(0, timeMs)
            return heartbeatIfDue(now: now)

        case .paused(let timeMs):
            guard mode == .playing || mode == .buffering || mode == .notStarted else { return [] }
            mode = .paused
            currentTimeMs = max(0, timeMs)
            return emitTimeline(state: "paused", timeMs: currentTimeMs, now: now, force: true)

        case .resumed(let timeMs):
            guard mode == .paused || mode == .buffering || mode == .playing else { return [] }
            mode = .playing
            currentTimeMs = max(0, timeMs)
            return emitTimeline(state: "playing", timeMs: currentTimeMs, now: now, force: true)

        case .seeked(let timeMs):
            guard mode == .playing || mode == .paused else { return [] }
            currentTimeMs = max(0, timeMs)
            let state = mode == .paused ? "paused" : "playing"
            return emitTimeline(state: state, timeMs: currentTimeMs, now: now, force: true)

        case .buffering(let buffering, let timeMs):
            currentTimeMs = max(0, timeMs)
            if buffering {
                guard mode == .playing || mode == .paused || mode == .notStarted else { return [] }
                mode = .buffering
            } else if mode == .buffering {
                mode = .playing
                // Recovery does not emit a report; resumes cleanly on the
                // next heartbeat/state change (plan: none during recovery).
            }
            return []

        case .ended(let timeMs):
            guard mode != .ended && mode != .stopped else { return [] }
            let atEnd = max(currentTimeMs, max(0, timeMs))
            currentTimeMs = atEnd
            mode = .ended
            if completionHandled {
                return []
            }
            if policy.isPastThreshold(timeMs: atEnd, durationMs: durationMs, markers: markers) {
                return emitTimeline(state: "playing", timeMs: atEnd, now: now, force: true)
            }
            return emitTimeline(state: "stopped", timeMs: atEnd, now: now, force: true,
                                continuing: false)

        case .stopped(let timeMs):
            // `.ended` already produced the final report (playing-at-threshold
            // or stopped); a later user-exit stop must not emit a second one
            // with a contradictory `continuing` value.
            guard mode != .stopped, mode != .ended else { return [] }
            currentTimeMs = max(0, timeMs)
            mode = .stopped
            let pastThreshold = policy.isPastThreshold(timeMs: currentTimeMs, durationMs: durationMs,
                                                       markers: markers)
            return emitTimeline(state: "stopped", timeMs: currentTimeMs, now: now, force: true,
                                continuing: pastThreshold ? false : true)
        }
    }

    // MARK: - Acks and refetch

    /// Keeps the pending-report map aligned when the outbox coalescer replaces
    /// a pending row's command ID in place. The row and tracker must acknowledge
    /// the same ID or the old entry becomes an unbounded zombie.
    public mutating func reconcilePendingCommand(from oldCommandID: Int, to newCommandID: Int) {
        guard !frozen, oldCommandID != newCommandID,
              let report = pending.removeValue(forKey: oldCommandID) else { return }
        if pending[newCommandID] == nil { pending[newCommandID] = report }
    }

    /// Applies the server ack for a previously emitted timeline command.
    public mutating func acknowledge(commandID: Int, ack: TimelineAck, now: TimeInterval = 0) -> [SyncCommand] {
        guard !frozen, let pendingReport = pending.removeValue(forKey: commandID) else { return [] }
        switch ack {
        case .complete(let viewCount):
            if let viewCount { baselineViewCount = max(baselineViewCount, viewCount) }
            guard !completionHandled else { return [] }
            // The server completed the item on its own: confirm by refetch,
            // never also scrobble.
            markCompletionHandled()
            awaitingRefetch = .confirmComplete
            return [makeCommand(.refetch)]
        case .progress(let viewCount, _):
            if let viewCount, viewCount > baselineViewCount { baselineViewCount = viewCount }
            guard pendingReport.mayComplete, !completionHandled else { return [] }
            // An established session past the threshold normally acks
            // `complete`; a `progress` ack means the position was stored but
            // the count did not move yet. Refetch and scrobble only if the
            // count is still unchanged.
            awaitingRefetch = firstReportSent ? .afterProgressPastThreshold : .afterIgnore
            return [makeCommand(.refetch)]
        case .ignore:
            guard pendingReport.mayComplete, !completionHandled else { return [] }
            // A first report past the threshold is ignored by PMS; fall back
            // to explicit scrobble after a refetch confirms no count bump.
            awaitingRefetch = .afterIgnore
            return [makeCommand(.refetch)]
        case .unknown:
            return []
        }
    }

    /// Applies a metadata refetch result (`viewCount`) requested by a
    /// `.refetch` command.
    public mutating func refetchResult(viewCount: Int?) -> [SyncCommand] {
        guard !frozen, let reason = awaitingRefetch else { return [] }
        awaitingRefetch = nil
        confirmationInFlight = false
        let count = viewCount ?? 0
        switch reason {
        case .confirmComplete:
            if count > baselineViewCount { baselineViewCount = count }
            return []
        case .afterIgnore, .afterProgressPastThreshold:
            if count > baselineViewCount {
                // Completion already counted (another device, retry, …):
                // never scrobble on top.
                baselineViewCount = count
                markCompletionHandled()
                return []
            }
            // A `.complete` ack may have landed while this refetch was in
            // flight; the server already completed the item — never scrobble.
            guard !completionHandled else { return [] }
            guard !scrobbleSent else { return [] }
            scrobbleSent = true
            markCompletionHandled()
            return [makeCommand(.scrobble)]
        case .afterScrobbleFailure:
            if count > baselineViewCount {
                // The failed scrobble had in fact committed server-side:
                // completion is already counted — never scrobble on top and
                // never re-emit a completion-shaped report (M4).
                baselineViewCount = count
                markCompletionHandled()
                return []
            }
            // Confirmed not applied: retry the scrobble exactly once through
            // the normal completion marks.
            guard !completionHandled, !scrobbleSent else { return [] }
            scrobbleSent = true
            markCompletionHandled()
            return [makeCommand(.scrobble)]
        }
    }

    /// Marks the explicit scrobble as delivered (in-memory success); the
    /// service refetches separately for the UI refresh.
    public mutating func scrobbleDelivered() {
        scrobbleSent = true
        markCompletionHandled()
        awaitingRefetch = nil
    }

    /// Reconciles an externally observed view count (reconnect / remote
    /// reconciliation / explicit refresh). If the server already counted a
    /// completion (`viewCount > baseline`), the session's completion is
    /// handled and any pending confirmation is cleared — an already-watched
    /// remote item must never get a queued completion replayed on top.
    /// Otherwise this is a no-op.
    public mutating func noteExternalViewCount(_ viewCount: Int) -> [SyncCommand] {
        guard !frozen, viewCount > baselineViewCount else { return [] }
        baselineViewCount = viewCount
        markCompletionHandled()
        awaitingRefetch = nil
        confirmationInFlight = false
        return []
    }

    /// The confirmation refetch failed before it could resolve (transport,
    /// HTTP error, decode). Clear the pending-confirmation slot so the next
    /// heartbeat can retry the completion flow. Without this the threshold
    /// suppression would strand the session: every at/after-threshold report
    /// would be rejected for the rest of the session and completion silently
    /// lost. Duplicate protection is unaffected — a retried report still has
    /// to pass its ack, and a scrobble still requires a refetch that shows
    /// the count unchanged.
    public mutating func refetchFailed() {
        guard !frozen else { return }
        // `.afterScrobbleFailure` must stay pending: clearing it would let the
        // next heartbeat emit a completion-shaped report that could
        // auto-complete on top of a scrobble whose response was merely lost
        // (M4 double-count). The confirmation is re-issued instead, on the
        // heartbeat cadence (M5) — clearing the in-flight marker here lets
        // the next due heartbeat retry it.
        confirmationInFlight = false
        if awaitingRefetch == .afterScrobbleFailure { return }
        awaitingRefetch = nil
    }

    /// The explicit scrobble send failed after the service's transport
    /// retry. The request may or may not have committed server-side (a lost
    /// response looks identical to a failure), so recovery must **confirm
    /// before re-emitting anything**: roll the completion marks back, mark a
    /// `.afterScrobbleFailure` confirmation pending, and return one `.refetch`
    /// command for the service to send. `refetchResult` then either sees the
    /// count bump (the scrobble applied → completion handled, nothing more —
    /// a re-emitted past-threshold report could otherwise auto-complete and
    /// double-count) or confirms the count unchanged (→ one `.scrobble`
    /// retry; the `scrobbleSent` guard still prevents duplicates). The
    /// confirmation refetch is stamped `now` and marked in flight; if it
    /// fails, the heartbeat cadence re-issues it (M5) while the slot stays
    /// pending.
    public mutating func scrobbleDeliveryFailed(now: TimeInterval) -> [SyncCommand] {
        guard !frozen else { return [] }
        scrobbleSent = false
        completionHandled = false
        awaitingRefetch = .afterScrobbleFailure
        lastConfirmationAt = now
        confirmationInFlight = true
        return [makeCommand(.refetch)]
    }

    /// Scope changed (server switch, sign-out, Home-user switch): freeze and
    /// drop every pending report. Commands after this call are always empty.
    public mutating func scopeChanged() {
        frozen = true
        pending.removeAll()
        awaitingRefetch = nil
    }

    // MARK: - Emission

    private mutating func heartbeatIfDue(now: TimeInterval) -> [SyncCommand] {
        guard mode == .playing else { return [] }
        var commands: [SyncCommand] = []
        if now - lastEmittedAt >= heartbeatInterval {
            commands = emitTimeline(state: "playing", timeMs: currentTimeMs, now: now, force: true)
        }
        // M5: a `.afterScrobbleFailure` confirmation whose refetch failed
        // keeps its slot (clearing it would re-open the M4 double-count
        // window), so nothing else would ever re-issue it and the session's
        // completion would be stranded. The heartbeat cadence re-issues the
        // confirmation itself — paced from the last attempt, and only once
        // the previous one failed or resolved. Completion-shaped reports stay
        // suppressed until the confirmation lands.
        if awaitingRefetch == .afterScrobbleFailure, !confirmationInFlight,
           now - (lastConfirmationAt ?? now - heartbeatInterval) >= heartbeatInterval {
            lastConfirmationAt = now
            confirmationInFlight = true
            commands.append(makeCommand(.refetch))
        }
        return commands
    }

    private mutating func emitTimeline(state: String, timeMs: Int, now: TimeInterval, force: Bool,
                                       continuing: Bool? = nil) -> [SyncCommand] {
        guard !frozen else { return [] }
        // Never report time 0 (and never a report before the first real
        // position is known).
        guard timeMs > 0, durationMs > 0 else { return [] }
        // One completion per logical session: after the server completed or
        // we scrobbled, do not send further reports that could count again.
        if completionHandled {
            return []
        }
        // The first emitted report must be a `playing` report.
        let effectiveState: String
        if !firstReportSent {
            guard state == "playing" else { return [] }
            effectiveState = "playing"
        } else {
            effectiveState = state
        }
        let mayComplete = policy.isPastThreshold(timeMs: timeMs, durationMs: durationMs, markers: markers)
        // While a completion confirmation (refetch) is in flight, do not emit
        // another threshold report: a second `mayComplete` report could be
        // completed server-side while the pending refetch/scrobble path also
        // counts the item — a duplicate. Position-only reports below the
        // threshold still flow; the next heartbeat retries once confirmed.
        if mayComplete, awaitingRefetch != nil {
            return []
        }
        let report = TimelineReport(
            ratingKey: ratingKey,
            state: effectiveState,
            timeMs: timeMs,
            durationMs: durationMs,
            continuing: continuing,
            updated: Int(now),
            offline: false,
            playQueueItemID: nil
        )
        let command = makeCommand(.timeline(report), mayComplete: mayComplete)
        pending[command.id] = PendingReport(report: report, mayComplete: mayComplete)
        lastEmittedAt = now
        firstReportSent = true
        return [command]
    }

    /// Single place where a completion becomes "handled". The engine records
    /// the one `completed` history event by observing `isCompletionHandled`
    /// before/after the tracker call that flipped it, so every confirmed
    /// completion transition must go through here.
    private mutating func markCompletionHandled() {
        completionHandled = true
    }

    private mutating func makeCommand(_ kind: SyncCommand.Kind, mayComplete: Bool = false) -> SyncCommand {
        nextCommandID += 1
        return SyncCommand(id: nextCommandID - 1, ratingKey: ratingKey, scope: scope, kind: kind,
                           mayComplete: mayComplete, sessionID: sessionID)
    }
}
