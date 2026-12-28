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
/// `start`, `handle`, `stop`, `scopeChanged` — onto the coordinator. There is
/// no internal tick and no in-memory retry here.
///
/// A generation token (issued by `start`) keys every call: a late `stop` or
/// event from a replaced session can never end or mutate the next session.
@MainActor
final class WatchSyncService {
    struct SessionToken: Sendable, Equatable {
        let generation: Int
    }

    private let coordinator: SyncCoordinator
    /// Live lookup: sign-in rotates the device identity (client identifier),
    /// so this must not be captured once at launch.
    private let clientIdentifier: () -> String
    private var generation = 0
    private var current: SessionToken?
    private var sessionID: UUID?

    init(coordinator: SyncCoordinator, clientIdentifier: @escaping () -> String) {
        self.coordinator = coordinator
        self.clientIdentifier = clientIdentifier
    }

    /// Starts (or resumes) the engine session. Returns the generation token
    /// that keys this session's `handle`/`stop`/`scopeChanged` calls.
    func start(client: PlexServerClient, scope: SyncScope, sessionID: UUID, ratingKey: String,
               durationMs: Int, startTimeMs: Int, viewCountAtStart: Int?, policy: WatchPolicy,
               markers: [PlaybackMarker], historyItem: HistoryItemSnapshot? = nil) async -> SessionToken {
        generation &+= 1
        let token = SessionToken(generation: generation)
        current = token
        self.sessionID = sessionID
        if coordinator.activeScope != scope {
            // Safety net: a playback session must always have a live
            // scope/transport (AppState activates when the connection is ready).
            await coordinator.activate(
                scope: scope,
                transport: PlexSyncTransport(client: client, clientIdentifier: clientIdentifier()))
        }
        await coordinator.beginSession(
            scope: scope, sessionID: sessionID, ratingKey: ratingKey, durationMs: durationMs,
            startTimeMs: startTimeMs, viewCountAtStart: viewCountAtStart, policy: policy,
            markers: markers, historyItem: historyItem)
        return token
    }

    /// Semantic event from the coordinator. Callers await to preserve order;
    /// events from a replaced session are dropped by the generation token.
    func handle(_ event: PlaybackSyncEvent, token: SessionToken? = nil) async {
        guard token == nil || token == current, let sessionID else { return }
        await coordinator.handle(event, sessionID: sessionID)
    }

    /// Final `stopped` report (engine `endSession`) for this session only.
    func stop(timeMs: Int, token: SessionToken? = nil) async {
        guard let token, token == current, let sessionID else { return }
        current = nil
        self.sessionID = nil
        await coordinator.endSession(sessionID: sessionID, timeMs: max(0, timeMs))
    }

    /// Freezes this session on a scope change. The engine persists the final
    /// `stopped` row and freezes the scope inside
    /// `SyncCoordinator.deactivate(scope:timeout:)`.
    func scopeChanged(token: SessionToken? = nil) async {
        guard token == nil || token == current else { return }
        current = nil
        sessionID = nil
    }
}
