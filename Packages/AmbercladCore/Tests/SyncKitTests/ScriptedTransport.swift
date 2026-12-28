import Foundation
import XCTest
@testable import SyncKit
@testable import PlexKit

/// Scripted PMS model for engine tests. Models the live-verified rules:
/// - a session's first report past the threshold is acked `ignore`,
/// - an established session's past-threshold `playing` report completes
///   (viewCount +1, viewOffset cleared) once per session,
/// - sub-threshold `playing`/`paused` reports store `viewOffset`,
/// - `stopped` reports near either end are dropped (kept mid-item),
/// - `scrobble`/`unscrobble` apply their server effects,
/// - plus fault injection: `transport`, `http(status)`, `tokenExpired`,
///   `lostResponseAfterApply` (apply then throw), `hang` (never returns),
///   ack overrides (for unknown/progress acks), and `dropWrites` (2xx but the
///   write is silently not applied).
actor ScriptedTransport: SyncTransport {
    struct ItemState: Sendable, Equatable {
        var viewCount: Int = 0
        var viewOffsetMs: Int? = nil
        var lastViewedAt: Int? = nil
        var durationMs: Int = 0
        var completedSessions: Set<UUID> = []
    }

    enum Fault: Sendable {
        case transport
        /// Throws `PlexAPIError.transport(message)` (diagnostic text).
        case transportDiagnostic(String)
        case http(Int)
        case tokenExpired
        /// Apply the server effect, then throw as if the response was lost.
        case lostResponseAfterApply
        /// Suspend forever (cancelled by an engine-side flush timeout).
        case hang
    }

    enum CallKind: Sendable, Equatable {
        case timeline(state: String, timeMs: Int, durationMs: Int, offline: Bool, updated: Int,
                      sessionID: UUID)
        case fetch(ratingKey: String)
        case setWatched(ratingKey: String, watched: Bool)
    }

    struct Call: Sendable, Equatable {
        var kind: CallKind
        var report: TimelineReport?
    }

    private var items: [String: ItemState] = [:]
    private var establishedSessions: Set<UUID> = []
    private var calls: [Call] = []
    private var queuedFaults: [Fault?] = []
    private var queuedAcks: [TimelineAck] = []
    private var thresholdPercent: Int = 95
    private var dropWrites: Bool = false
    private var clock: Int = 10_000

    // MARK: - Configuration

    func setThreshold(_ percent: Int) { thresholdPercent = percent }

    func setItem(_ ratingKey: String, viewCount: Int? = nil, viewOffsetMs: Int? = nil,
                 lastViewedAt: Int? = nil, durationMs: Int? = nil) {
        var item = items[ratingKey] ?? ItemState()
        if let viewCount { item.viewCount = viewCount }
        if let viewOffsetMs { item.viewOffsetMs = viewOffsetMs }
        if let lastViewedAt { item.lastViewedAt = lastViewedAt }
        if let durationMs { item.durationMs = durationMs }
        items[ratingKey] = item
    }

    func setViewCount(_ ratingKey: String, _ count: Int) {
        var item = items[ratingKey] ?? ItemState()
        item.viewCount = count
        items[ratingKey] = item
    }

    func setViewOffset(_ ratingKey: String, _ offsetMs: Int?) {
        var item = items[ratingKey] ?? ItemState()
        item.viewOffsetMs = offsetMs
        items[ratingKey] = item
    }

    func setDropWrites(_ drop: Bool) { dropWrites = drop }

    func queueFault(_ fault: Fault?) { queuedFaults.append(fault) }
    func queueFaults(_ faults: [Fault?]) { queuedFaults.append(contentsOf: faults) }
    func queueAck(_ ack: TimelineAck) { queuedAcks.append(ack) }

    // MARK: - Inspection

    func item(_ ratingKey: String) -> ItemState { items[ratingKey] ?? ItemState() }
    func itemState(_ ratingKey: String) -> ItemState? { items[ratingKey] }
    func allCalls() -> [Call] { calls }
    func resetCalls() { calls.removeAll() }
    func callCount() -> Int { calls.count }

    func timelineCalls() -> [Call] {
        calls.filter { if case .timeline = $0.kind { return true }; return false }
    }

    func fetchCalls() -> [Call] {
        calls.filter { if case .fetch = $0.kind { return true }; return false }
    }

    func setWatchedCalls() -> [Call] {
        calls.filter { if case .setWatched = $0.kind { return true }; return false }
    }

    // MARK: - SyncTransport

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        calls.append(Call(kind: .timeline(state: report.state, timeMs: report.timeMs,
                                          durationMs: report.durationMs, offline: report.offline,
                                          updated: report.updated, sessionID: sessionID),
                          report: report))
        let fault = nextFault()
        try await applyFaultBeforeEffect(fault)
        let override: TimelineAck? = queuedAcks.isEmpty ? nil : queuedAcks.removeFirst()
        let ack = applyTimeline(report, sessionID: sessionID)
        if case .lostResponseAfterApply = fault { throw SyncFailure.transport }
        return override ?? ack
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        calls.append(Call(kind: .fetch(ratingKey: ratingKey), report: nil))
        let fault = nextFault()
        try await applyFaultBeforeEffect(fault)
        let item = items[ratingKey] ?? ItemState()
        if case .lostResponseAfterApply = fault { throw SyncFailure.transport }
        return PlexWatchState(viewCount: item.viewCount,
                              viewOffsetMs: item.viewOffsetMs,
                              lastViewedAt: item.lastViewedAt,
                              durationMs: item.durationMs > 0 ? item.durationMs : nil,
                              mediaType: "episode")
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        calls.append(Call(kind: .setWatched(ratingKey: ratingKey, watched: watched), report: nil))
        let fault = nextFault()
        try await applyFaultBeforeEffect(fault)
        if !dropWrites {
            var item = items[ratingKey] ?? ItemState()
            clock += 1
            if watched {
                item.viewCount += 1
                item.viewOffsetMs = nil
                item.lastViewedAt = clock
            } else {
                item.viewCount = 0
                item.viewOffsetMs = nil
                item.lastViewedAt = nil
            }
            items[ratingKey] = item
        }
        if case .lostResponseAfterApply = fault { throw SyncFailure.transport }
    }

    // MARK: - Internals

    private func nextFault() -> Fault? {
        guard !queuedFaults.isEmpty else { return nil }
        return queuedFaults.removeFirst()
    }

    private func applyFaultBeforeEffect(_ fault: Fault?) async throws {
        switch fault {
        case .none, .lostResponseAfterApply:
            return
        case .transport:
            throw SyncFailure.transport
        case .transportDiagnostic(let message):
            throw PlexAPIError.transport(message)
        case .http(let status):
            throw PlexAPIError.httpError(status: status, body: Data("status \(status)".utf8))
        case .tokenExpired:
            throw PlexAPIError.tokenExpired
        case .hang:
            // Suspends until the engine's bounded-flush timeout cancels this task.
            try await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            throw SyncFailure.transport
        }
    }

    private func isPastThreshold(_ report: TimelineReport) -> Bool {
        guard report.durationMs > 0, report.timeMs > 0 else { return false }
        return report.timeMs * 100 >= report.durationMs * thresholdPercent
    }

    private func applyTimeline(_ report: TimelineReport, sessionID: UUID) -> TimelineAck {
        var item = items[report.ratingKey] ?? ItemState()
        if item.durationMs == 0 { item.durationMs = report.durationMs }
        clock += 1
        let stamp = clock
        switch report.state {
        case "playing":
            if isPastThreshold(report) {
                if item.completedSessions.contains(sessionID) {
                    // Already completed by this session: idempotent complete, no bump.
                    items[report.ratingKey] = item
                    return .complete(viewCount: item.viewCount)
                }
                if !establishedSessions.contains(sessionID) {
                    // A session's first report past the threshold is ignored by PMS.
                    items[report.ratingKey] = item
                    return .ignore
                }
                item.viewCount += 1
                item.viewOffsetMs = nil
                item.lastViewedAt = stamp
                item.completedSessions.insert(sessionID)
                items[report.ratingKey] = item
                return .complete(viewCount: item.viewCount)
            }
            establishedSessions.insert(sessionID)
            item.viewOffsetMs = max(0, report.timeMs)
            item.lastViewedAt = stamp
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        case "paused":
            establishedSessions.insert(sessionID)
            if report.timeMs > 0 {
                item.viewOffsetMs = report.timeMs
                item.lastViewedAt = stamp
            }
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        case "stopped":
            // PMS drops stopped reports near either end (live: under ~2 min, or ≥ ~97 %).
            let tooEarly = report.timeMs < 120_000
            let tooLate = report.durationMs > 0 && report.timeMs * 100 >= report.durationMs * 97
            if report.timeMs > 0, !tooEarly, !tooLate {
                item.viewOffsetMs = report.timeMs
                item.lastViewedAt = stamp
            }
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        default:
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        }
    }
}

/// Shared defaults for SyncEngine tests.
enum EngineTestDefaults {
    static let scope = SyncScope(serverID: "server-1", userID: "123456787")
    static let otherScope = SyncScope(serverID: "server-2", userID: "123456787")
    static let key = "1142"
    static let duration = 2_573_627 // The Crossing S2E18, ms
    static let belowThreshold = 257_362 // 10 %
    static let midItem = 1_000_000 // 38.9 %
    static let pastThreshold = 2_450_000 // 95.2 %
    static let policy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3)
    static let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    static let historyItem = HistoryItemSnapshot(ratingKey: "1142", mediaType: "episode",
                                                 title: "The Crossing",
                                                 seriesTitle: "Star Trek: Enterprise",
                                                 episodeCode: "S2 · E18",
                                                 durationMs: 2_573_627)

    static func begin(_ engine: SyncEngine, scope: SyncScope = scope, sessionID: UUID = sessionID,
                      ratingKey: String = key, durationMs: Int = duration,
                      startTimeMs: Int, viewCountAtStart: Int? = 0,
                      policy: WatchPolicy = policy, historyItem: HistoryItemSnapshot? = historyItem,
                      now: TimeInterval) async {
        await engine.beginSession(scope: scope, sessionID: sessionID, ratingKey: ratingKey,
                                  durationMs: durationMs, startTimeMs: startTimeMs,
                                  viewCountAtStart: viewCountAtStart, policy: policy,
                                  historyItem: historyItem, now: now)
    }
}

func makeEngine(store: SyncInMemoryStore, transport: ScriptedTransport,
                timing: SyncTiming = SyncTiming(),
                random: @escaping @Sendable () -> Double = { 0.5 }) -> SyncEngine {
    SyncEngine(store: store, transportProvider: { _ in transport }, timing: timing, random: random)
}
