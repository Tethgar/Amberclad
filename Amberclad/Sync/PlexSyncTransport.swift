import Foundation
import PlexKit
import SyncKit

/// Thread-safe diagnostic telemetry for one scope's transport. Only the
/// redacted ack shape (never URLs, headers, or tokens) is retained so
/// Playback Info can report the last timeline ack the engine received.
final class PlexSyncTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private var ack: String?

    var lastAck: String? {
        lock.lock()
        defer { lock.unlock() }
        return ack
    }

    func record(ack: String) {
        lock.lock()
        self.ack = ack
        lock.unlock()
    }
}

/// App adapter from `PlexServerClient` to the SyncKit transport protocol
/// (Phase 4 Wave B). Credentials stay in `PlexServerClient`'s identity headers;
/// nothing here puts a token in a URL, a query, a log line, or diagnostics.
struct PlexSyncTransport: SyncTransport {
    let client: PlexServerClient
    let clientIdentifier: String
    let telemetry: PlexSyncTelemetry

    init(client: PlexServerClient, clientIdentifier: String,
         telemetry: PlexSyncTelemetry = PlexSyncTelemetry()) {
        self.client = client
        self.clientIdentifier = clientIdentifier
        self.telemetry = telemetry
    }

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        do {
            let ack = try await client.sendTimeline(report, sessionID: sessionID,
                                                    clientIdentifier: clientIdentifier)
            telemetry.record(ack: Self.describe(ack))
            return ack
        } catch {
            telemetry.record(ack: "error: \(Self.redact(error))")
            throw error
        }
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        // `skipRefresh=1` cheap read (verified live on PMS 1.43.6): token in
        // the identity header via PlexServerClient, never in the URL.
        PlexWatchState(try await client.watchStateItem(ratingKey: ratingKey))
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        try await client.setWatched(ratingKey: ratingKey, watched: watched)
    }

    /// Redacted ack description for diagnostics (counts/state only).
    static func describe(_ ack: TimelineAck) -> String {
        switch ack {
        case .progress(let viewCount, let viewOffset):
            return "progress(viewCount: \(viewCount.map(String.init) ?? "-"), viewOffset: \(viewOffset.map(String.init) ?? "-"))"
        case .complete(let viewCount):
            return "complete(viewCount: \(viewCount.map(String.init) ?? "-"))"
        case .ignore:
            return "ignore"
        case .unknown(let raw):
            return "unknown(\(PlexRedactor.redact(raw)))"
        }
    }

    private static func redact(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return PlexRedactor.redact(description)
        }
        return PlexRedactor.redact(String(describing: error))
    }
}
