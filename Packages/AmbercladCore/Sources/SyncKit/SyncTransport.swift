import Foundation
import PlexKit

/// Network surface the sync engine sends through. The app adapts
/// `PlexServerClient` to this protocol (Wave B); SyncKit tests use scripted
/// doubles. Implementations must never place credentials in URLs or logs.
public protocol SyncTransport: Sendable {
    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck
    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState
    func setWatched(ratingKey: String, watched: Bool) async throws
}

/// Transport failure classes the engine's retry/drop/park policy keys on
/// (PLAN.md Appendix C.2 sender loop). Conforms to `Error` so transports and
/// tests can throw a classified failure directly.
public enum SyncFailure: Error, Sendable, Equatable {
    /// Connectivity/timeout style failure: retry with backoff, never drop.
    case transport
    /// 401/403/498 or an expired token: park the scope, keep rows.
    case auth
    /// 404/410: the item no longer exists on this server — drop the row.
    case notFound
    /// 429: back off and retry.
    case rateLimited
    /// 5xx: retry with backoff, bounded.
    case server(Int)
    /// Other 4xx: mark failed, surface for Retry/Discard.
    case client(Int)
    /// Undecodable/unexpected response: retry, never treat as "unwatched".
    case decoding
}

public enum SyncFailureClassifier {
    /// Maps an error thrown by a `SyncTransport` implementation to the
    /// engine's failure classes.
    ///
    /// `PlexAPIError.invalidResponse`/`.decoding` → `.decoding` (a retryable
    /// read failure — never a false "not watched"); `.tokenExpired` or HTTP
    /// 401/403/498 → `.auth`; HTTP 404/410 → `.notFound`; 429 →
    /// `.rateLimited`; 5xx → `.server`; other 4xx → `.client`.
    public static func classify(_ error: Error) -> SyncFailure {
        if let failure = error as? SyncFailure { return failure }
        guard let plex = error as? PlexAPIError else {
            // Unknown errors (e.g. a raw URLSession failure from a custom
            // transport) are treated as connectivity failures: retry, never drop.
            return .transport
        }
        switch plex {
        case .transport:
            return .transport
        case .tokenExpired:
            return .auth
        case .decoding, .invalidResponse:
            return .decoding
        case .http(let status, _):
            switch status {
            case 401, 403, 498:
                return .auth
            case 404, 410:
                return .notFound
            case 429:
                return .rateLimited
            case 500...599:
                return .server(status)
            case 400...499:
                return .client(status)
            default:
                return .server(status)
            }
        }
    }
}
