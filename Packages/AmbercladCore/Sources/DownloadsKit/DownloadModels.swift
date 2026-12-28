import Foundation

/// Offline downloads domain models (Phase 6, PLAN §4). Foundation-only:
/// every type here is plain data that maps 1:1 onto the schema-v2
/// `downloads` / `download_queue_state` tables and survives JSON.
///
/// Time values are integer Unix epoch seconds, mirroring SyncKit's outbox
/// convention and the INTEGER column affinity of the store.

// MARK: - Scope

/// Every download row belongs to exactly one (server, user) scope; every
/// store query carries both (mirrors `SyncScope`).
public struct DownloadScope: Sendable, Hashable, Codable {
    public var serverID: String
    public var userID: String

    public init(serverID: String, userID: String) {
        self.serverID = serverID
        self.userID = userID
    }
}

// MARK: - Discriminators

/// `original` fetches the server's own part bytes; `compatible` asks the
/// server to transcode via `/downloadQueue` and is never labelled original.
public enum DownloadVariant: String, Sendable, Equatable, Hashable, Codable {
    case original
    case compatible

    /// UI label; compatible rows always say transcoded.
    public var label: String {
        switch self {
        case .original: return "Original"
        case .compatible: return "Compatible (transcoded)"
        }
    }
}

/// Row lifecycle. The `.part` file length on disk — never a column — is the
/// resume truth.
public enum DownloadStatus: String, Sendable, Equatable, Hashable, Codable {
    case queued
    case downloading
    case paused
    case completed
    case failed
}

/// Reconciliation outcome on reconnect. Reconciliation never deletes files.
public enum DownloadAvailability: String, Sendable, Equatable, Hashable, Codable {
    case unknown
    case ok
    case restricted
    case remoteRemoved
    case sourceChanged
}

/// Where the bytes live: the app container or a user-selected folder
/// (security-scoped bookmark).
public enum DownloadRootKind: String, Sendable, Equatable, Hashable, Codable {
    case container
    case custom
}

/// Failure classification mapped from HTTP/transport/file-system outcomes.
/// `transient` kinds keep the `.part` for an automatic retry; the others
/// remove it (the source will not fix itself).
public enum DownloadFailureKind: String, Sendable, Equatable, Hashable, Codable {
    case diskFull
    case permissionDenied
    case sizeMismatch
    case auth
    case restricted
    case remoteRemoved
    case network
    case serverError

    /// Whether an automatic retry after backoff is worthwhile.
    public var isTransient: Bool {
        switch self {
        case .network, .serverError, .diskFull: return true
        case .permissionDenied, .sizeMismatch, .auth, .restricted, .remoteRemoved: return false
        }
    }

    /// Redacted, user-facing description (no URLs, headers or tokens).
    public var userMessage: String {
        switch self {
        case .diskFull: return "Not enough disk space for this download."
        case .permissionDenied: return "Amberclad can't write to the download folder. Check the folder or pick a new one."
        case .sizeMismatch: return "The server's file changed size during the download. It was not kept."
        case .auth: return "Your Plex session expired or was revoked. Sign in again, then retry."
        case .restricted: return "This item is no longer available to your account."
        case .remoteRemoved: return "This item was removed from the server."
        case .network: return "The connection to the server failed."
        case .serverError: return "The server returned an error."
        }
    }
}

// MARK: - Errors

/// Engine/store errors. Every message is redacted: no URLs, headers, or
/// tokens ever appear (PLAN §9).
public enum DownloadError: Error, LocalizedError, Equatable {
    case insufficientSpace(required: Int64, available: Int64)
    case sizeMismatch(expected: Int64, observed: Int64)
    case itemNotFound(id: String)
    case invalidTransition(status: DownloadStatus, attempted: String)
    case storeFailure(String)
    case transferFailure(String)
    case queueFailure(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientSpace(let required, let available):
            return "Not enough disk space: \(required) bytes needed, \(available) available."
        case .sizeMismatch(let expected, let observed):
            return "Download size mismatch: expected \(expected) bytes, server offered \(observed)."
        case .itemNotFound(let id):
            return "No download with id \(id)."
        case .invalidTransition(let status, let attempted):
            return "Cannot \(attempted) a download in state \(status.rawValue)."
        case .storeFailure(let detail):
            return "Download store error: \(detail)"
        case .transferFailure(let detail):
            return "Download transfer failed: \(detail)"
        case .queueFailure(let detail):
            return "Compatible-queue error: \(detail)"
        }
    }
}

// MARK: - Record

/// One row of the `downloads` table: one item version / part / variant.
/// Multi-part items create one record per part, grouped in the UI by
/// `ratingKey`. `partKey` is diagnostics only — the engine re-resolves the
/// part key from live metadata by `ratingKey` before every start/resume.
public struct DownloadRecord: Sendable, Equatable, Hashable, Identifiable, Codable {
    public var id: String
    public var scope: DownloadScope
    public var ratingKey: String
    public var mediaType: String?
    public var parentRatingKey: String?
    public var grandparentRatingKey: String?
    public var librarySectionID: Int?
    public var title: String?
    public var seriesTitle: String?
    public var episodeCode: String?
    public var year: Int?
    public var durationMS: Int?
    public var variant: DownloadVariant
    public var mediaIndex: Int
    public var partIndex: Int
    public var partCount: Int
    /// Last resolved part key — diagnostics only, never trusted for a request.
    public var partKey: String?
    /// Expected total bytes (`Part.size` / `Content-Range` total).
    public var partSize: Int64?
    /// Total reported by the server on the active transfer.
    public var observedTotal: Int64?
    public var container: String?
    /// "Original" | "Compatible (<bitrate> kbps)" — never "original" for compatible.
    public var profileLabel: String?
    public var rootKind: DownloadRootKind
    /// Final file path, relative to its root.
    public var relativePath: String?
    /// `.part` path, relative to its root (the resume-offset truth).
    public var tempRelativePath: String?
    public var artworkPosterPath: String?
    public var artworkBackdropPath: String?
    /// Validated final byte count.
    public var byteCount: Int64?
    /// Local SHA-256 captured on completion; verifiable on demand.
    public var sha256: String?
    public var etag: String?
    public var lastModified: String?
    public var status: DownloadStatus
    public var availability: DownloadAvailability
    public var failureKind: DownloadFailureKind?
    /// Redacted, user-facing.
    public var errorMessage: String?
    public var attempts: Int
    public var nextAttemptAt: Int?
    // Compatible-queue columns (nil for original downloads).
    public var queueItemID: String?
    public var queueStatus: String?
    public var queuePollAfter: Int?
    public var serverErrorText: String?
    /// Immutable item capture written at enqueue (JSON BLOB in the store).
    public var snapshot: DownloadSnapshot
    public var createdAt: Int
    public var startedAt: Int?
    /// Doubles as the "downloaded date".
    public var completedAt: Int?
    public var updatedAt: Int

    public init(id: String, scope: DownloadScope, ratingKey: String,
                mediaType: String? = nil,
                parentRatingKey: String? = nil,
                grandparentRatingKey: String? = nil,
                librarySectionID: Int? = nil,
                title: String? = nil,
                seriesTitle: String? = nil,
                episodeCode: String? = nil,
                year: Int? = nil,
                durationMS: Int? = nil,
                variant: DownloadVariant = .original,
                mediaIndex: Int = 0,
                partIndex: Int = 0,
                partCount: Int = 1,
                partKey: String? = nil,
                partSize: Int64? = nil,
                observedTotal: Int64? = nil,
                container: String? = nil,
                profileLabel: String? = nil,
                rootKind: DownloadRootKind = .container,
                relativePath: String? = nil,
                tempRelativePath: String? = nil,
                artworkPosterPath: String? = nil,
                artworkBackdropPath: String? = nil,
                byteCount: Int64? = nil,
                sha256: String? = nil,
                etag: String? = nil,
                lastModified: String? = nil,
                status: DownloadStatus = .queued,
                availability: DownloadAvailability = .unknown,
                failureKind: DownloadFailureKind? = nil,
                errorMessage: String? = nil,
                attempts: Int = 0,
                nextAttemptAt: Int? = nil,
                queueItemID: String? = nil,
                queueStatus: String? = nil,
                queuePollAfter: Int? = nil,
                serverErrorText: String? = nil,
                snapshot: DownloadSnapshot,
                createdAt: Int = 0,
                startedAt: Int? = nil,
                completedAt: Int? = nil,
                updatedAt: Int = 0) {
        self.id = id
        self.scope = scope
        self.ratingKey = ratingKey
        self.mediaType = mediaType
        self.parentRatingKey = parentRatingKey
        self.grandparentRatingKey = grandparentRatingKey
        self.librarySectionID = librarySectionID
        self.title = title
        self.seriesTitle = seriesTitle
        self.episodeCode = episodeCode
        self.year = year
        self.durationMS = durationMS
        self.variant = variant
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.partCount = partCount
        self.partKey = partKey
        self.partSize = partSize
        self.observedTotal = observedTotal
        self.container = container
        self.profileLabel = profileLabel
        self.rootKind = rootKind
        self.relativePath = relativePath
        self.tempRelativePath = tempRelativePath
        self.artworkPosterPath = artworkPosterPath
        self.artworkBackdropPath = artworkBackdropPath
        self.byteCount = byteCount
        self.sha256 = sha256
        self.etag = etag
        self.lastModified = lastModified
        self.status = status
        self.availability = availability
        self.failureKind = failureKind
        self.errorMessage = errorMessage
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.queueItemID = queueItemID
        self.queueStatus = queueStatus
        self.queuePollAfter = queuePollAfter
        self.serverErrorText = serverErrorText
        self.snapshot = snapshot
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.updatedAt = updatedAt
    }

    /// True when the download can be played offline right now.
    public var isPlayable: Bool {
        status == .completed && relativePath != nil && availability != .remoteRemoved
    }
}

// MARK: - Queue state / progress / preferences

/// The per-scope `/downloadQueue` id (one queue per server+user), plus when
/// it was last written.
public struct DownloadQueueState: Sendable, Equatable, Hashable, Codable {
    public var queueID: String
    public var updatedAt: Int

    public init(queueID: String, updatedAt: Int) {
        self.queueID = queueID
        self.updatedAt = updatedAt
    }
}

/// Transfer progress for the UI. `receivedBytes` is the current `.part`
/// size (resume-aware), not just this session's chunks.
public struct DownloadProgress: Sendable, Equatable, Hashable {
    public var receivedBytes: Int64
    public var totalBytes: Int64?

    public init(receivedBytes: Int64, totalBytes: Int64? = nil) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
    }

    /// 0...1 when a total is known, nil otherwise.
    public var fraction: Double? {
        guard let total = totalBytes, total > 0 else { return nil }
        return Double(min(receivedBytes, total)) / Double(total)
    }
}

/// User preferences for downloads (Settings → Downloads). Defaults:
/// original variant, Compatible off until the live probe pass verifies the
/// `/downloadQueue` fixtures, auto-resume on, two concurrent transfers.
public struct DownloadPreferences: Sendable, Equatable, Hashable, Codable {
    public var defaultVariant: DownloadVariant
    /// Default OFF: the Compatible API shapes are provisional until captured
    /// live (PLAN §7 Step 10/§10).
    public var compatibleEnabled: Bool
    public var autoResumeOnLaunch: Bool
    /// Bounded 1...3 concurrent transfers.
    public var maxConcurrent: Int

    public init(defaultVariant: DownloadVariant = .original,
                compatibleEnabled: Bool = false,
                autoResumeOnLaunch: Bool = true,
                maxConcurrent: Int = 2) {
        self.defaultVariant = defaultVariant
        self.compatibleEnabled = compatibleEnabled
        self.autoResumeOnLaunch = autoResumeOnLaunch
        self.maxConcurrent = min(3, max(1, maxConcurrent))
    }
}
