import Foundation
import PlexKit
import PlaybackKit
import SyncKit

/// Session adapter between `PlaybackCoordinator` and the durable
/// `SyncCoordinator` / `SyncEngine`.
///
/// Phase 4 Wave B Step 6: the tracker, durable outbox, coalescing, settle
/// windows, retries, mirror writes and pacing all live in `SyncEngine`
/// (Wave A). This type only routes the playback session's call shape —
/// `prepare`/`start`, `handle`, `stop`, `scopeChanged` — onto the coordinator.
/// There is no internal tick and no in-memory retry here.
///
/// A generation token is issued synchronously before any async work. Each token
/// also owns its session id, so a late stop can clean up that exact session
/// without accidentally ending a newer session.
@MainActor
final class WatchSyncService {
    struct SessionToken: Sendable, Equatable, Hashable {
        let generation: Int
    }

    private let coordinator: SyncCoordinator
    /// Live lookup: sign-in rotates the device identity (client identifier),
    /// so this must not be captured once at launch.
    private let clientIdentifier: () -> String
    private var generation = 0
    private var current: SessionToken?
    private var sessionIDs: [SessionToken: UUID] = [:]
    /// A stop can land while beginSession is suspended. Keep its position until
    /// that start unwinds, then use it for the late cleanup instead of zero.
    private var startingTokens: Set<SessionToken> = []
    private var finalStopTimes: [SessionToken: Int] = [:]

    init(coordinator: SyncCoordinator, clientIdentifier: @escaping () -> String) {
        self.coordinator = coordinator
        self.clientIdentifier = clientIdentifier
    }

    /// Claims a token before the caller awaits any network/store work. The
    /// coordinator stores this token immediately, closing the nil-token stop
    /// window during `start`.
    func prepare(sessionID: UUID) -> SessionToken {
        generation &+= 1
        let token = SessionToken(generation: generation)
        current = token
        sessionIDs[token] = sessionID
        return token
    }

    /// Starts the engine session and returns false if this token was stopped or
    /// replaced while suspended. A beginSession that completed after invalidation
    /// is ended using this token's own id before returning.
    func start(token: SessionToken, client: PlexServerClient, scope: SyncScope,
               sessionID: UUID, ratingKey: String, durationMs: Int, startTimeMs: Int,
               viewCountAtStart: Int?, policy: WatchPolicy, markers: [PlaybackMarker],
               historyItem: HistoryItemSnapshot? = nil) async -> Bool {
        startingTokens.insert(token)
        defer { startingTokens.remove(token) }
        guard current == token, sessionIDs[token] == sessionID else {
            sessionIDs.removeValue(forKey: token)
            finalStopTimes.removeValue(forKey: token)
            return false
        }
        if coordinator.activeScope != scope {
            // Safety net: a playback session must always have a live
            // scope/transport (AppState activates when the connection is ready).
            await coordinator.activate(
                scope: scope,
                transport: PlexSyncTransport(client: client, clientIdentifier: clientIdentifier()))
        }
        guard current == token else {
            sessionIDs.removeValue(forKey: token)
            finalStopTimes.removeValue(forKey: token)
            return false
        }
        await coordinator.beginSession(
            scope: scope, sessionID: sessionID, ratingKey: ratingKey, durationMs: durationMs,
            startTimeMs: startTimeMs, viewCountAtStart: viewCountAtStart, policy: policy,
            markers: markers, historyItem: historyItem)
        guard current == token else {
            // stop/replacement won the race while beginSession was suspended.
            // End only this session, preserving the position supplied to stop;
            // never clear a newer current token or overwrite it with zero.
            let finalTime = finalStopTimes[token] ?? 0
            await coordinator.endSession(sessionID: sessionID, timeMs: finalTime)
            sessionIDs.removeValue(forKey: token)
            finalStopTimes.removeValue(forKey: token)
            return false
        }
        return true
    }

    /// Semantic event from the coordinator. Callers await to preserve order;
    /// events from a replaced session are dropped by the generation token.
    func handle(_ event: PlaybackSyncEvent, token: SessionToken? = nil) async {
        let effective = token ?? current
        guard let effective, effective == current,
              let sessionID = sessionIDs[effective] else { return }
        await coordinator.handle(event, sessionID: sessionID)
    }

    /// Final `stopped` report (engine `endSession`) for this session only.
    /// A mismatched token is a no-op; a nil token addresses the current session.
    func stop(timeMs: Int, token: SessionToken? = nil) async {
        let effective = token ?? current
        guard let effective,
              let sessionID = sessionIDs.removeValue(forKey: effective) else { return }
        let finalTime = max(0, timeMs)
        finalStopTimes[effective] = finalTime
        let isStarting = startingTokens.contains(effective)
        if effective == current { current = nil }
        await coordinator.endSession(sessionID: sessionID, timeMs: finalTime)
        if !isStarting { finalStopTimes.removeValue(forKey: effective) }
    }

    /// Freezes this session on a scope change. The engine persists the final
    /// `stopped` row and freezes the scope inside
    /// `SyncCoordinator.deactivate(scope:timeout:)`.
    func scopeChanged(token: SessionToken? = nil) async {
        let effective = token ?? current
        guard let effective, effective == current else { return }
        current = nil
        sessionIDs.removeValue(forKey: effective)
    }
}
