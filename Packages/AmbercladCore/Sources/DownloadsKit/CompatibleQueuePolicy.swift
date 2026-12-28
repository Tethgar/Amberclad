import Foundation
import PlexKit

/// Pure policy for the Compatible-variant queue lifecycle (Phase 6 Step 11,
/// PLAN §7): poll cadence, queue-status → row-status mapping, 503
/// `Retry-After` handling, and the DV Profile 5 block predicate. No side
/// effects — every rule here is testable without a server, and the engine's
/// queue cycle is a thin driver over these functions.
public enum CompatibleQueuePolicy {
    /// Poll cadence (seconds) while the server decides/waits.
    public static let pollIntervalDefault: TimeInterval = 10
    /// Faster cadence once the server is actively transcoding.
    public static let pollIntervalProcessing: TimeInterval = 5
    /// Floor for `Retry-After`-driven waits: never poll faster than this.
    public static let minPollInterval: TimeInterval = 1
    /// Cap for `Retry-After`-driven waits: a long hint must not stall the
    /// row's feedback for hours.
    public static let maxRetryAfter: TimeInterval = 300

    /// Next poll delay for a non-terminal queue status.
    public static func pollInterval(for status: PlexDownloadQueueStatus) -> TimeInterval {
        switch status {
        case .processing: return pollIntervalProcessing
        default: return pollIntervalDefault // deciding / waiting / available / unknown
        }
    }

    /// Queue status → row status. `nil` = keep polling (the row stays
    /// `.queued`); `.available`/`.done` map to `.downloading` (the server has
    /// finished preparing the item — the byte fetch starts); `error`/`expired`
    /// map to `.failed` (manual retry only — retry restarts the item
    /// server-side, then re-polls).
    public static func mapStatus(_ status: PlexDownloadQueueStatus) -> DownloadStatus? {
        switch status {
        case .available, .done: return .downloading
        case .error, .expired: return .failed
        case .deciding, .waiting, .processing, .unknown: return nil
        }
    }

    /// Display label for the row's `queue_status` column; unknown raw values
    /// pass through so the UI shows what the server actually said.
    public static func queueStatusLabel(_ status: PlexDownloadQueueStatus) -> String {
        switch status {
        case .unknown(let raw): return raw.isEmpty ? "unknown" : raw
        case .deciding: return "deciding"
        case .waiting: return "waiting"
        case .processing: return "processing"
        case .done: return "done"
        case .available: return "available"
        case .error: return "error"
        case .expired: return "expired"
        }
    }

    /// Clamp a raw transcode progress value into 0...1 for the UI (the
    /// server's scale is provisional until the live probe).
    public static func clampedProgress(_ progress: Double?) -> Double? {
        guard let progress else { return nil }
        return min(1, max(0, progress))
    }

    /// 503 backpressure with a `Retry-After` hint: the hint clamped into
    /// 1...300 s. `nil` = no usable hint (non-503 status, or the server sent
    /// none) — the caller falls back to the status's poll cadence.
    public static func retryDelay(statusCode: Int, retryAfterSeconds: Int?) -> TimeInterval? {
        guard statusCode == 503, let retryAfterSeconds else { return nil }
        let hint = Double(retryAfterSeconds)
        return min(max(hint, minPollInterval), maxRetryAfter)
    }

    /// DV Profile 5 cannot be transcoded (Plex's own limitation), so the
    /// Compatible variant is blocked client-side for such items — before any
    /// queue request is issued. DownloadsKit cannot depend on PlaybackKit,
    /// so this mirrors its tolerant DOVI projection: `PlexStream.dolbyVisionProfile`
    /// already tolerates agents that omit `DOVIPresent` but set `DOVIProfile`,
    /// and Profile 5 is the single-layer RPU case.
    public static func isBlockedDolbyVisionProfile5(_ item: PlexMetadata,
                                                     mediaIndex: Int = 0,
                                                     partIndex: Int = 0) -> Bool {
        let media = item.media?.indices.contains(mediaIndex) == true
            ? item.media?[mediaIndex] : item.media?.first
        let part: PlexPart? = {
            guard let parts = media?.parts, !parts.isEmpty else { return nil }
            return parts.indices.contains(partIndex) ? parts[partIndex] : parts.first
        }()
        let streams = part?.streams ?? media?.streams ?? []
        let video = streams.first { ($0.streamType ?? 0) == 1 }
        guard let video else { return false }
        return video.dolbyVisionProfile == 5
    }
}
