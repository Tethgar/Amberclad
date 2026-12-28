import Foundation

/// One decoded PMS notification event from
/// `GET /:/eventsource/notifications?filters=playing,timeline`.
///
/// Live-probe facts (Q1, 2026-12-25, PMS 1.43.6): the stream is SSE
/// (`text/event-stream`), pings frame `data: {}` roughly every 10 s, and a
/// timeline report produced exactly one `playing` frame:
/// `PlaySessionStateNotification{sessionKey, clientIdentifier, guid,
/// ratingKey, url, key, viewOffset, state}` and zero `timeline` frames.
/// PMS echoes session-state notifications to the triggering client's own
/// `clientIdentifier`, so consumers must filter their own echo. Scrobbles and
/// unscrobbles emit nothing — polling remains the mandatory correctness
/// backstop.
public enum PlexNotificationEvent: Sendable, Equatable {
    case playSession(PlaySessionStateNotification)
    /// Tolerated shape (unobserved live this phase); ignored when unknown.
    case timeline(TimelineEntry)
}

/// `PlaySessionStateNotification` payload fields as observed by the probe.
/// All fields are optional/tolerant: missing keys simply prevent an event
/// from being produced, unknown/extra keys are ignored.
public struct PlaySessionStateNotification: Sendable, Equatable, Codable {
    public var sessionKey: String?
    public var clientIdentifier: String?
    public var guid: String?
    public var ratingKey: String?
    public var url: String?
    public var key: String?
    public var viewOffset: Int?
    public var state: String?

    public init(sessionKey: String? = nil, clientIdentifier: String? = nil, guid: String? = nil,
                ratingKey: String? = nil, url: String? = nil, key: String? = nil,
                viewOffset: Int? = nil, state: String? = nil) {
        self.sessionKey = sessionKey
        self.clientIdentifier = clientIdentifier
        self.guid = guid
        self.ratingKey = ratingKey
        self.url = url
        self.key = key
        self.viewOffset = viewOffset
        self.state = state
    }
}

/// Optional `TimelineEntry` notification shape (tolerated, not observed from
/// PMS 1.43.6 despite `filters=playing,timeline`).
public struct TimelineEntry: Sendable, Equatable, Codable {
    public var ratingKey: String?
    public var key: String?
    public var state: String?
    public var time: Int?
    public var duration: Int?
    public var viewOffset: Int?
    public var updated: Int?
    public var identifier: String?

    public init(ratingKey: String? = nil, key: String? = nil, state: String? = nil,
                time: Int? = nil, duration: Int? = nil, viewOffset: Int? = nil,
                updated: Int? = nil, identifier: String? = nil) {
        self.ratingKey = ratingKey
        self.key = key
        self.state = state
        self.time = time
        self.duration = duration
        self.viewOffset = viewOffset
        self.updated = updated
        self.identifier = identifier
    }
}

/// Pure, line-based Server-Sent Events parser (no networking).
///
/// Handles `event:` fields, multi-line `data:` joined with `\n`, `:` comment
/// lines, CRLF/CR/LF tolerance, and dispatches a frame on a blank line.
/// Keep-alive pings (`event: ping` / `data: {}`) parse as a frame but decode
/// to no `PlexNotificationEvent`.
public struct SSEParser: Sendable {
    public struct Frame: Sendable, Equatable {
        public var event: String?
        public var data: String

        public init(event: String? = nil, data: String) {
            self.event = event
            self.data = data
        }
    }

    private var event: String?
    private var dataLines: [String] = []

    public init() {}

    /// Feeds one raw line (newline already removed; a trailing `\r` is
    /// tolerated) and returns a dispatched frame when the line is blank.
    public mutating func consume(line rawLine: String) -> Frame? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            guard !dataLines.isEmpty else {
                event = nil
                return nil
            }
            let frame = Frame(event: event, data: dataLines.joined(separator: "\n"))
            event = nil
            dataLines.removeAll()
            return frame
        }
        if line.hasPrefix(":") { return nil } // comment / keep-alive comment
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = String(line[line.index(after: colon)...])
            if rest.hasPrefix(" ") { rest.removeFirst() }
            value = rest
        } else {
            field = line
            value = ""
        }
        switch field {
        case "event": event = value
        case "data": dataLines.append(value)
        default: break // `id:`, `retry:` and unknown fields are ignored
        }
        return nil
    }

    /// Convenience for fixtures/tests: parses a whole SSE text buffer.
    public static func parse(_ text: String) -> [Frame] {
        var parser = SSEParser()
        var frames: [Frame] = []
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if let frame = parser.consume(line: String(rawLine)) {
                frames.append(frame)
            }
        }
        // Flush a final frame that was not followed by a blank line.
        if let frame = parser.consume(line: "") {
            frames.append(frame)
        }
        return frames
    }
}

extension PlexNotificationEvent {
    /// Tolerantly decodes one SSE frame into a notification event. Returns
    /// nil for pings (`data: {}`), unknown event types, missing payloads, and
    /// payloads without a usable ratingKey — never throws on unknown fields.
    public static func decode(event: String?, data: String) -> PlexNotificationEvent? {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "{}" else { return nil }
        if event?.lowercased() == "ping" { return nil }
        guard let raw = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) else {
            return nil
        }
        guard let object = raw as? [String: Any] else { return nil }

        if let payload = object["PlaySessionStateNotification"] {
            if let note = Self.playSession(from: payload) {
                return .playSession(note)
            }
        }
        if let payload = object["TimelineEntry"] {
            if let entry = Self.timeline(from: payload) {
                return .timeline(entry)
            }
        }
        return nil
    }

    private static func playSession(from raw: Any) -> PlaySessionStateNotification? {
        if let array = raw as? [[String: Any]] {
            for dict in array {
                if let note = playSession(fromDict: dict) { return note }
            }
            return nil
        }
        if let dict = raw as? [String: Any] {
            return playSession(fromDict: dict)
        }
        return nil
    }

    private static func playSession(fromDict dict: [String: Any]) -> PlaySessionStateNotification? {
        let keyPath = Self.string(dict["key"])
        guard let ratingKey = Self.string(dict["ratingKey"]) ?? Self.ratingKey(fromMetadataPath: keyPath) else {
            return nil
        }
        return PlaySessionStateNotification(
            sessionKey: Self.string(dict["sessionKey"]),
            clientIdentifier: Self.string(dict["clientIdentifier"]),
            guid: Self.string(dict["guid"]),
            ratingKey: ratingKey,
            url: Self.string(dict["url"]),
            key: keyPath,
            viewOffset: Self.int(dict["viewOffset"]),
            state: Self.string(dict["state"])
        )
    }

    private static func timeline(from raw: Any) -> TimelineEntry? {
        if let array = raw as? [[String: Any]] {
            for dict in array {
                if let entry = timeline(fromDict: dict) { return entry }
            }
            return nil
        }
        if let dict = raw as? [String: Any] {
            return timeline(fromDict: dict)
        }
        return nil
    }

    private static func timeline(fromDict dict: [String: Any]) -> TimelineEntry? {
        let keyPath = Self.string(dict["key"])
        guard let ratingKey = Self.string(dict["ratingKey"]) ?? Self.ratingKey(fromMetadataPath: keyPath) else {
            return nil
        }
        return TimelineEntry(
            ratingKey: ratingKey,
            key: keyPath,
            state: Self.string(dict["state"]),
            time: Self.int(dict["time"]),
            duration: Self.int(dict["duration"]),
            viewOffset: Self.int(dict["viewOffset"]),
            updated: Self.int(dict["updated"]),
            identifier: Self.string(dict["identifier"])
        )
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String {
            return string.isEmpty ? nil : string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func ratingKey(fromMetadataPath path: String?) -> String? {
        guard let path else { return nil }
        let marker = "/library/metadata/"
        guard let range = path.range(of: marker) else { return nil }
        let rest = path[range.upperBound...]
        let key = rest.prefix { $0 != "/" && $0 != "?" }
        return key.isEmpty ? nil : String(key)
    }
}

extension PlexServerClient {
    /// Builds the notification-stream request: `GET /:/eventsource/notifications`
    /// with `filters` in the query. The token is header-only
    /// (`X-Plex-Token`), never in the URL/query.
    func notificationRequest(filters: [String] = ["playing", "timeline"]) -> URLRequest? {
        let components = self.components("/:/eventsource/notifications", [
            ("filters", filters.joined(separator: ",")),
        ])
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // Long-lived stream: no per-request timeout; the hint source owns
        // reconnect/backoff.
        request.timeoutInterval = 3_600
        for (key, value) in identity.headers(acceptJSON: false) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        return request
    }

    /// Opens the PMS notification SSE stream and returns once the server has
    /// accepted the connection (HTTP 2xx). Frames parse through `SSEParser`
    /// and decode to `PlexNotificationEvent`; pings/unknown event types are
    /// skipped. Cancelling the consumer stops the underlying bytes task.
    public func openNotificationStream(
        filters: [String] = ["playing", "timeline"]
    ) async throws -> AsyncThrowingStream<PlexNotificationEvent, Error> {
        guard let request = notificationRequest(filters: filters) else {
            throw PlexAPIError.invalidResponse("could not build notification URL")
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("server")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: Data())
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var parser = SSEParser()
                var lineBytes: [UInt8] = []
                func dispatch(_ line: String) {
                    guard let frame = parser.consume(line: line),
                          let event = PlexNotificationEvent.decode(event: frame.event,
                                                                   data: frame.data) else { return }
                    continuation.yield(event)
                }
                do {
                    // Byte-level line splitting (SSE needs blank lines to
                    // dispatch frames; CRLF/CR/LF tolerated).
                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A {
                            if lineBytes.last == 0x0D { lineBytes.removeLast() }
                            dispatch(String(decoding: lineBytes, as: UTF8.self))
                            lineBytes.removeAll(keepingCapacity: true)
                        } else {
                            lineBytes.append(byte)
                        }
                    }
                    if !Task.isCancelled {
                        if !lineBytes.isEmpty {
                            dispatch(String(decoding: lineBytes, as: UTF8.self))
                        }
                        dispatch("") // flush a final frame without a trailing blank line
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: Self.streamError(error))
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private static func streamError(_ error: Error) -> Error {
        if let plex = error as? PlexAPIError { return plex }
        let message = PlexRedactor.redact(String(describing: error))
        return PlexAPIError.transport(message)
    }
}
