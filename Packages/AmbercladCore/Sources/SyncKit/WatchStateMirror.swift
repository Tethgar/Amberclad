import Foundation
import PlexKit

/// Identity of one mirrored item within a scope.
public struct WatchStateKey: Sendable, Equatable, Hashable, Codable {
    public var scope: SyncScope
    public var ratingKey: String

    public init(scope: SyncScope, ratingKey: String) {
        self.scope = scope
        self.ratingKey = ratingKey
    }
}

/// Where a mirror row's local values came from.
public enum WatchStateSource: String, Sendable, Equatable, Codable {
    /// Derived from server metadata (the authoritative mirror copy).
    case server
    /// Local playback session progress/completion.
    case playback
    /// A user mark-watched / mark-unwatched intent.
    case explicit
}

/// One `watch_state` row (PLAN.md Appendix B). `positionMs` / `watched` /
/// `playCount` / `lastViewedAt` are the local optimistic values; the `server*`
/// fields are the last confirmed server values, updated only from server
/// responses, and are what ambiguous sends reconcile against.
///
/// `pending` is true iff at least one unconfirmed outbox row exists for the key.
public struct WatchStateRow: Sendable, Equatable, Codable {
    public var scope: SyncScope
    public var ratingKey: String
    public var metadataKey: String?
    public var mediaType: String?
    public var grandparentKey: String?
    public var parentKey: String?
    public var positionMs: Int
    public var durationMs: Int
    public var watched: Bool
    public var playCount: Int
    public var lastViewedAt: Int?
    public var serverWatched: Bool?
    public var serverPlayCount: Int?
    public var serverViewOffsetMs: Int?
    public var serverLastViewedAt: Int?
    public var serverSyncedAt: Int?
    public var localUpdatedAt: Int
    public var source: WatchStateSource
    public var pending: Bool
    public var title: String?
    public var seriesTitle: String?
    public var episodeCode: String?
    public var artworkKey: String?

    public init(scope: SyncScope, ratingKey: String, metadataKey: String? = nil,
                mediaType: String? = nil, grandparentKey: String? = nil, parentKey: String? = nil,
                positionMs: Int = 0, durationMs: Int = 0, watched: Bool = false, playCount: Int = 0,
                lastViewedAt: Int? = nil, serverWatched: Bool? = nil, serverPlayCount: Int? = nil,
                serverViewOffsetMs: Int? = nil, serverLastViewedAt: Int? = nil,
                serverSyncedAt: Int? = nil, localUpdatedAt: Int = 0,
                source: WatchStateSource = .playback, pending: Bool = false, title: String? = nil,
                seriesTitle: String? = nil, episodeCode: String? = nil, artworkKey: String? = nil) {
        self.scope = scope
        self.ratingKey = ratingKey
        self.metadataKey = metadataKey
        self.mediaType = mediaType
        self.grandparentKey = grandparentKey
        self.parentKey = parentKey
        self.positionMs = max(0, positionMs)
        self.durationMs = max(0, durationMs)
        self.watched = watched
        self.playCount = playCount
        self.lastViewedAt = lastViewedAt
        self.serverWatched = serverWatched
        self.serverPlayCount = serverPlayCount
        self.serverViewOffsetMs = serverViewOffsetMs
        self.serverLastViewedAt = serverLastViewedAt
        self.serverSyncedAt = serverSyncedAt
        self.localUpdatedAt = localUpdatedAt
        self.source = source
        self.pending = pending
        self.title = title
        self.seriesTitle = seriesTitle
        self.episodeCode = episodeCode
        self.artworkKey = artworkKey
    }

    public var key: WatchStateKey { WatchStateKey(scope: scope, ratingKey: ratingKey) }
}

/// The resolved watch state the UI/player should show for one item.
public struct EffectiveWatchState: Sendable, Equatable, Codable {
    public enum PositionSource: String, Sendable, Equatable, Codable {
        case server
        case pendingLocal
        case localOnly
        case activeSession
    }

    public var watched: Bool
    public var playCount: Int
    public var positionMs: Int
    public var lastViewedAt: Int?
    /// True when the resume position exists only locally (not confirmed by the
    /// server — e.g. a short stop below Plex's storage floor) and should be
    /// labeled as local-only rather than promised cross-device.
    public var isLocalOnlyPosition: Bool
    /// Which input supplied `positionMs`.
    public var positionSource: PositionSource

    public init(watched: Bool, playCount: Int, positionMs: Int, lastViewedAt: Int?,
                isLocalOnlyPosition: Bool, positionSource: PositionSource) {
        self.watched = watched
        self.playCount = playCount
        self.positionMs = max(0, positionMs)
        self.lastViewedAt = lastViewedAt
        self.isLocalOnlyPosition = isLocalOnlyPosition
        self.positionSource = positionSource
    }
}

/// Read-path merge between the server, the local mirror, and live playback.
public enum WatchStateMerge {
    /// Resolves the effective watch state for one item.
    ///
    /// Precedence (PLAN.md Appendix C.1/C.3):
    /// 1. An active session's playhead is never overwritten.
    /// 2. A pending explicit intent (`.explicit` source while a local mutation
    ///    is pending) wins for watched / play count / last viewed.
    /// 3. A pending local position wins for resume; a local-only position (the
    ///    server has no offset at all, e.g. it dropped a short `stopped`
    ///    report) is kept and flagged `isLocalOnlyPosition`.
    /// 4. Otherwise the server wins: watched, play count, resume offset and
    ///    last viewed all come from the server read (or the mirror's
    ///    last-confirmed `server*` cache when no fresh read is supplied).
    ///
    /// - Parameters:
    ///   - server: fresh server watch state, or nil to use the mirror's cache.
    ///   - local: the mirror row for the key, if one exists.
    ///   - hasPendingLocal: true when an unconfirmed outbox row exists for the key.
    ///   - activePlayheadMs: the live engine playhead of an active session for
    ///     the key (nil when none is playing).
    public static func effective(server: PlexWatchState?, local: WatchStateRow?,
                                 hasPendingLocal: Bool,
                                 activePlayheadMs: Int?) -> EffectiveWatchState {
        let serverWatched: Bool
        let serverPlayCount: Int
        let serverPosition: Int
        let serverLastViewedAt: Int?
        if let server {
            serverWatched = server.isWatched
            serverPlayCount = server.viewCount ?? 0
            serverPosition = max(0, server.viewOffsetMs ?? 0)
            serverLastViewedAt = server.lastViewedAt
        } else if let local {
            serverWatched = local.serverWatched ?? local.watched
            serverPlayCount = local.serverPlayCount ?? local.playCount
            serverPosition = max(0, local.serverViewOffsetMs ?? 0)
            serverLastViewedAt = local.serverLastViewedAt ?? local.lastViewedAt
        } else {
            serverWatched = false
            serverPlayCount = 0
            serverPosition = 0
            serverLastViewedAt = nil
        }

        var watched = serverWatched
        var playCount = serverPlayCount
        var lastViewedAt = serverLastViewedAt

        // A pending explicit intent wins for watched state (e.g. mark watched
        // shows watched, pending unscrobble shows unwatched + cleared lastViewedAt).
        if hasPendingLocal, let local, local.source == .explicit {
            watched = local.watched
            playCount = local.playCount
            lastViewedAt = local.lastViewedAt
        }

        let positionMs: Int
        let positionSource: EffectiveWatchState.PositionSource
        let isLocalOnly: Bool
        if let activePlayheadMs, activePlayheadMs > 0 {
            positionMs = activePlayheadMs
            positionSource = .activeSession
            isLocalOnly = false
        } else if hasPendingLocal, let local, local.source == .explicit {
            // An explicit intent owns the local position too. In particular,
            // its zero position means “start at the beginning”, not “resume
            // the stale server offset”.
            positionMs = local.positionMs
            positionSource = .pendingLocal
            isLocalOnly = false
        } else if hasPendingLocal, let local, local.positionMs > 0 {
            positionMs = local.positionMs
            positionSource = .pendingLocal
            isLocalOnly = false
        } else if serverPosition > 0 {
            positionMs = serverPosition
            positionSource = .server
            isLocalOnly = false
        } else if let local, local.positionMs > 0, !watched {
            // The server has no offset at all (it dropped the short stop):
            // keep this Mac's resume point, clearly flagged as local-only. A
            // watched item never resumes from a stale local position.
            positionMs = local.positionMs
            positionSource = .localOnly
            isLocalOnly = true
        } else {
            positionMs = 0
            positionSource = .server
            isLocalOnly = false
        }

        return EffectiveWatchState(watched: watched, playCount: playCount, positionMs: positionMs,
                                   lastViewedAt: lastViewedAt, isLocalOnlyPosition: isLocalOnly,
                                   positionSource: positionSource)
    }
}
