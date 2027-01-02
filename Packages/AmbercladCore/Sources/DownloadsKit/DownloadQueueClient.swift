import Foundation
import PlexKit

/// The `/downloadQueue` seam for Compatible-variant downloads (Phase 6
/// Step 11). The app injects an adapter over `PlexServerClient` (header-only
/// token, candidate failover via `AppState.serverRequest`); tests inject
/// scripted doubles. Every method maps to one queue HTTP operation; the
/// engine owns the lifecycle (queue id, item association, polling, fetch,
/// cancel/retry) and persists the queue coordinates on the record columns
/// (`queue_item_id` / `queue_status` / `queue_poll_after` / `server_error_text`).
public protocol DownloadQueueClient: Sendable {
    /// Get-or-create this client's download queue; returns the queue id.
    /// The engine persists it per scope (`DownloadsStore.queueState`).
    func ensureQueue() async throws -> String

    /// Add one library item (ratingKey) to the queue; returns the item id.
    func addItem(queueID: String, ratingKey: String) async throws -> String

    /// Current state of one queue item: status, transcode progress/size,
    /// and the server's error text for terminal items.
    func itemState(queueID: String, itemID: String) async throws -> CompatibleQueueItemState

    /// Remove one item from the server's queue (user cancel).
    func deleteItem(queueID: String, itemID: String) async throws

    /// Ask the server to restart a failed/expired item (manual retry);
    /// the engine re-polls afterwards.
    func restartItem(queueID: String, itemID: String) async throws

    /// The item's media request when it is ready to fetch — the token-free
    /// URL + header pair the download transport streams — or `backpressure`
    /// (still transcoding) with the server's `Retry-After` hint. The engine
    /// probes with a one-byte range; the real byte fetch goes through the
    /// regular transfer machinery.
    func mediaRequest(queueID: String, itemID: String) async throws -> CompatibleMediaRequest
}

/// One queue item's state, decoupled from the wire shape (the adapter maps
/// PlexKit's decoded item into this).
public struct CompatibleQueueItemState: Sendable, Equatable {
    public var itemID: String
    public var status: PlexDownloadQueueStatus
    /// Transcode progress — the raw server value (provisional scale until
    /// the live probe); `CompatibleQueuePolicy.clampedProgress` renders it.
    public var progress: Double?
    /// Transcode output size in bytes, when the server reports it — the
    /// expected total the byte fetch validates against (Content-Length via
    /// the range policy; final byte count at completion).
    public var size: Int64?
    /// Container reported by the transcode output, when available. It must not
    /// be confused with the source part's container.
    public var container: String?
    /// Server error text for `error`/`expired` items (nil otherwise).
    public var errorText: String?

    public init(itemID: String, status: PlexDownloadQueueStatus, progress: Double? = nil,
                size: Int64? = nil, container: String? = nil, errorText: String? = nil) {
        self.itemID = itemID
        self.status = status
        self.progress = progress
        self.size = size
        self.container = container
        self.errorText = errorText
    }
}

/// The media-request outcome for one readiness probe.
public enum CompatibleMediaRequest: Sendable, Equatable {
    /// The transcoded file is ready: the token-free URL + headers for the
    /// transport's byte fetch, plus the expected size when known (nil falls
    /// back to the item state's transcode size).
    case ready(url: URL, headers: [String: String], expectedSize: Int64?)
    /// The server is still transcoding: poll again after this many seconds
    /// (nil = the server gave no `Retry-After`; the policy's default cadence
    /// applies).
    case backpressure(retryAfterSeconds: Int?)
}
