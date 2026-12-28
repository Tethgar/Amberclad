import Foundation
import PlexKit

/// A push hint source for remote watch-state/session changes (Phase 4
/// Step 14). Hints are strictly advisory: polling stays the mandatory
/// correctness backstop and continues untouched when the source fails.
public protocol HintSource: Sendable {
    /// Opens one push connection attempt. Returns only after the stream is
    /// connected (HTTP 200 `text/event-stream`), throws on connection
    /// failure, and tears down when the consuming task is cancelled.
    func events() async throws -> AsyncThrowingStream<PlexNotificationEvent, Error>
}

/// PlexKit SSE adapter (`GET /:/eventsource/notifications`). The server
/// token rides only in the `X-Plex-Token` header; the URL carries just
/// `filters`.
public struct SSEHintSource: HintSource {
    public let client: PlexServerClient
    public let filters: [String]

    public init(client: PlexServerClient, filters: [String] = ["playing", "timeline"]) {
        self.client = client
        self.filters = filters
    }

    public func events() async throws -> AsyncThrowingStream<PlexNotificationEvent, Error> {
        try await client.openNotificationStream(filters: filters)
    }
}

/// Mapped push hint: the rating key plus the coarse session state observed
/// in the notification (used for hints/diagnostics; the engine reconciles by
/// fetching authoritative metadata, never by trusting the hint payload).
public struct RemoteHintSignal: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case playing
        case paused
        case stopped
        case buffering
        case seeking
        case unknown
    }

    public var ratingKey: String
    public var state: State
    public var viewOffsetMs: Int?
    public var clientIdentifier: String?
    public var sessionKey: String?
    public var receivedAt: TimeInterval

    public init(ratingKey: String, state: State = .unknown, viewOffsetMs: Int? = nil,
                clientIdentifier: String? = nil, sessionKey: String? = nil,
                receivedAt: TimeInterval = 0) {
        self.ratingKey = ratingKey
        self.state = state
        self.viewOffsetMs = viewOffsetMs
        self.clientIdentifier = clientIdentifier
        self.sessionKey = sessionKey
        self.receivedAt = receivedAt
    }

    /// Engine hint: keys only (engine's `handleRemoteHint` debounces and
    /// reconciles by key through the existing remote-hint path).
    public var remoteHint: RemoteHint {
        RemoteHint(ratingKeys: [ratingKey], receivedAt: receivedAt)
    }
}

/// Pure mapping from PMS notification frames to engine hints.
///
/// PMS echoes a client's own session-state notifications back to its
/// `clientIdentifier` (live probe, Q1) — those own-echo frames are filtered
/// out so a local timeline report never turns into a self-hint. Missing or
/// unknown fields yield nil rather than guessing.
public struct RemoteHintMapper: Sendable {
    public let ownClientIdentifier: String?

    public init(ownClientIdentifier: String? = nil) {
        self.ownClientIdentifier = ownClientIdentifier
    }

    public func hint(for event: PlexNotificationEvent, at now: TimeInterval) -> RemoteHintSignal? {
        switch event {
        case .playSession(let note):
            if let own = ownClientIdentifier, !own.isEmpty,
               let client = note.clientIdentifier, !client.isEmpty, client == own {
                return nil
            }
            guard let key = note.ratingKey, !key.isEmpty else { return nil }
            return RemoteHintSignal(ratingKey: key, state: Self.state(note.state),
                                    viewOffsetMs: note.viewOffset,
                                    clientIdentifier: note.clientIdentifier,
                                    sessionKey: note.sessionKey, receivedAt: now)
        case .timeline(let entry):
            guard let key = entry.ratingKey, !key.isEmpty else { return nil }
            return RemoteHintSignal(ratingKey: key, state: Self.state(entry.state),
                                    viewOffsetMs: entry.viewOffset ?? entry.time,
                                    clientIdentifier: nil, sessionKey: nil, receivedAt: now)
        }
    }

    static func state(_ raw: String?) -> RemoteHintSignal.State {
        switch raw?.lowercased() {
        case "playing": return .playing
        case "paused": return .paused
        case "stopped": return .stopped
        case "buffering": return .buffering
        case "seeking", "seeked": return .seeking
        default: return .unknown
        }
    }
}

/// Drives one push hint source with bounded reconnect backoff and forwards
/// mapped hints to the engine's existing remote-hint entry point.
///
/// - `remoteMode` is reported `.push` only while a stream is connected
///   (`events()` returned), and `.polling` on any connection failure, stream
///   end, or cancellation. Polling is never disabled by this type.
/// - Debouncing is deliberately NOT reimplemented here: mapped hints go to
///   `SyncEngine.handleRemoteHint`, whose existing `RemoteMonitorState`
///   trailing-debounces bursts into one reconcile batch (single
///   implementation, Wave A).
/// - Reconnect backoff: 2 s base, doubling on consecutive connection
///   failures, capped at 30 s; resets to base after a successful connection.
public actor RemoteHintConnection {
    public struct Configuration: Sendable {
        public var filters: [String]
        public var ownClientIdentifier: String?
        public var baseDelay: TimeInterval
        public var maxDelay: TimeInterval

        public init(filters: [String] = ["playing", "timeline"],
                    ownClientIdentifier: String? = nil,
                    baseDelay: TimeInterval = 2, maxDelay: TimeInterval = 30) {
            self.filters = filters
            self.ownClientIdentifier = ownClientIdentifier
            self.baseDelay = max(0, baseDelay)
            self.maxDelay = max(self.baseDelay, maxDelay)
        }
    }

    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void
    public typealias ModeHandler = @Sendable (SyncRemoteMode) async -> Void
    public typealias HintHandler = @Sendable (RemoteHint) async -> Void

    private let source: any HintSource
    private let configuration: Configuration
    private let mapper: RemoteHintMapper
    private let sleep: Sleep
    private let now: @Sendable () -> TimeInterval
    private let onMode: ModeHandler
    private let onHint: HintHandler

    public init(source: any HintSource,
                configuration: Configuration = Configuration(),
                sleep: @escaping Sleep = { delay in
                    let nanos = UInt64(max(0, delay) * 1_000_000_000)
                    try await Task.sleep(nanoseconds: nanos)
                },
                now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
                onMode: @escaping ModeHandler,
                onHint: @escaping HintHandler) {
        self.source = source
        self.configuration = configuration
        self.mapper = RemoteHintMapper(ownClientIdentifier: configuration.ownClientIdentifier)
        self.sleep = sleep
        self.now = now
        self.onMode = onMode
        self.onHint = onHint
    }

    /// Runs the reconnect loop until cancelled (or until the injected sleep
    /// throws). Never throws; failures degrade to `.polling` and retry.
    public func run() async {
        var delay = configuration.baseDelay
        while !Task.isCancelled {
            var connected = false
            do {
                let stream = try await source.events()
                if Task.isCancelled { break }
                connected = true
                await onMode(.push)
                do {
                    for try await event in stream {
                        if Task.isCancelled { break }
                        if let signal = mapper.hint(for: event, at: now()) {
                            await onHint(signal.remoteHint)
                        }
                    }
                } catch {
                    // Stream failure: fall through to `.polling` + backoff.
                }
            } catch {
                // Connection failure: fall through to `.polling` + backoff.
            }
            await onMode(.polling)
            if Task.isCancelled { return }
            let wait = connected ? configuration.baseDelay : delay
            delay = connected
                ? configuration.baseDelay
                : min(configuration.maxDelay, max(configuration.baseDelay, delay * 2))
            do {
                try await sleep(wait)
            } catch {
                return
            }
        }
    }
}
