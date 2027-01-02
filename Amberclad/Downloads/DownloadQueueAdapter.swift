import Foundation
import PlexKit
import DownloadsKit

/// The app-side `DownloadQueueClient`: the engine's `/downloadQueue` seam
/// (Phase 6 Step 11) adapted onto `PlexServerClient`'s queue surface (Step
/// 10) through `AppState.serverRequest`, so candidate failover, winner
/// pinning, and token-expiry handling apply exactly as they do to every
/// other server call. The bearer rides in headers only (PlexKit's
/// discipline — never in a URL); the readiness probe is a one-byte range so
/// a still-transcoding item answers the cheap 503 instead of streaming.
///
/// The MainActor hop happens implicitly at each `await session.serverRequest`
/// (the engine calls these off-main through the shared session bridge).
final class PlexDownloadQueueClientAdapter: DownloadQueueClient {
    private let bridge: DownloadSessionBridge

    init(bridge: DownloadSessionBridge) {
        self.bridge = bridge
    }

    /// `POST /downloadQueue` — get-or-create this client's download queue.
    /// The coordinator persists the returned id per scope via the store.
    func ensureQueue() async throws -> String {
        let session = try mainSession()
        // Resolve at call time: sign-in rotates the device identity, and a
        // queue created before that rotation must not reuse the old identifier.
        let clientIdentifier = session.auth.currentIdentity.clientIdentifier
        return try await session.serverRequest { client in
            try await client.downloadQueue(clientIdentifier: clientIdentifier)
        }
    }

    /// `POST /downloadQueue/{queueId}/add?keys=…` — enqueue the library item
    /// and return the server's item id. A bare 200 (no item view) falls back
    /// to the item list and matches by ratingKey.
    func addItem(queueID: String, ratingKey: String) async throws -> String {
        let session = try mainSession()
        let key = "/library/metadata/\(ratingKey)"
        let items = try await session.serverRequest { client in
            try await client.addDownloadQueueItems(queueID: queueID, keys: [key])
        }
        if let first = items.first, !first.id.isEmpty { return first.id }
        let listed = try await session.serverRequest { client in
            try await client.downloadQueueItems(queueID: queueID)
        }
        guard let match = listed.first(where: { $0.ratingKey == ratingKey }),
              !match.id.isEmpty else {
            throw DownloadError.queueFailure("queue add returned no item id")
        }
        return match.id
    }

    /// `GET /downloadQueue/{queueId}/items/{itemId}` — the item's current
    /// state, decoupled from the wire shape (the provisional transcode block
    /// maps onto `CompatibleQueueItemState`'s progress/size/error fields).
    func itemState(queueID: String, itemID: String) async throws -> CompatibleQueueItemState {
        let session = try mainSession()
        let item = try await session.serverRequest { client in
            try await client.downloadQueueItem(queueID: queueID, itemID: itemID)
        }
        return CompatibleQueueItemState(itemID: itemID,
                                        status: item.status,
                                        progress: item.transcodeProgress,
                                        size: item.transcodeSize,
                                        container: item.transcodeSession?.container,
                                        errorText: item.errorText)
    }

    /// `DELETE /downloadQueue/{queueId}/items/{itemId}` — user cancel; the
    /// local bytes are the engine's to clean up.
    func deleteItem(queueID: String, itemID: String) async throws {
        let session = try mainSession()
        try await session.serverRequest { client in
            try await client.deleteDownloadQueueItem(queueID: queueID, itemID: itemID)
        }
    }

    /// `POST …/items/{itemId}/restart` — manual retry; the engine re-polls
    /// afterwards (a gone item is re-added by the cycle).
    func restartItem(queueID: String, itemID: String) async throws {
        let session = try mainSession()
        try await session.serverRequest { client in
            try await client.restartDownloadQueueItem(queueID: queueID, itemID: itemID)
        }
    }

    /// One readiness probe against the item's media endpoint: the token-free
    /// (url, headers) pair for the engine's byte fetch, or `.backpressure`
    /// with the server's `Retry-After` while the transcoder is still working.
    /// The probe's bytes are discarded — the engine re-fetches through the
    /// download transport, which owns Range/If-Range and integrity.
    func mediaRequest(queueID: String, itemID: String) async throws -> CompatibleMediaRequest {
        let session = try mainSession()
        let pair = try await session.serverRequest { client in
            client.downloadQueueMediaRequest(queueID: queueID, itemID: itemID)
        }
        let attempt = try await session.serverRequest { client in
            try await client.downloadQueueMediaAttempt(queueID: queueID, itemID: itemID,
                                                       rangeHeader: "bytes=0-0")
        }
        switch attempt {
        case .backpressure(let retryAfterSeconds):
            return .backpressure(retryAfterSeconds: retryAfterSeconds)
        case .ready:
            return .ready(url: pair.url, headers: pair.headers, expectedSize: nil)
        }
    }

    /// The app session or a redacted store failure — never a silent
    /// original-bytes fallback.
    private func mainSession() throws -> AppState {
        guard let session = bridge.session() else {
            throw DownloadError.storeFailure("downloads: no active app session")
        }
        return session
    }
}
