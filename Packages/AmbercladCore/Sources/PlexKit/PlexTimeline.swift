import Foundation

/// One playback progress report for `POST /:/timeline` (shape frozen in
/// PLAN.md Appendix C and live-verified on PMS 1.43.6, 2026-12-24).
///
/// `time` is milliseconds into the item; `state` is `playing` / `paused` /
/// `stopped` / `buffering`. `playQueueItemID` is omitted this phase (no play
/// queues yet). Scope (server/user) is carried by the tracker, not the wire
/// format.
public struct TimelineReport: Sendable, Equatable, Codable {
    public var ratingKey: String
    /// Metadata path sent as `key` (e.g. `/library/metadata/1142`).
    public var key: String
    public var state: String
    public var timeMs: Int
    public var durationMs: Int
    public var continuing: Bool?
    public var updated: Int
    public var offline: Bool
    public var playQueueItemID: String?

    public init(ratingKey: String, state: String, timeMs: Int, durationMs: Int,
                continuing: Bool? = nil, updated: Int = Int(Date().timeIntervalSince1970),
                offline: Bool = false, playQueueItemID: String? = nil, key: String? = nil) {
        self.ratingKey = ratingKey
        self.key = key ?? "/library/metadata/\(ratingKey)"
        self.state = state
        self.timeMs = max(0, timeMs)
        self.durationMs = max(0, durationMs)
        self.continuing = continuing
        self.updated = updated
        self.offline = offline
        self.playQueueItemID = playQueueItemID
    }

    /// Query items for the POST. `playQueueItemID` is omitted unless set.
    public var queryItems: [(String, String?)] {
        var items: [(String, String?)] = [
            ("key", key),
            ("ratingKey", ratingKey),
            ("state", state),
            ("time", "\(timeMs)"),
            ("duration", "\(durationMs)"),
            ("updated", "\(updated)"),
            ("offline", offline ? "1" : "0"),
        ]
        if let continuing { items.append(("continuing", continuing ? "1" : "0")) }
        if let playQueueItemID, !playQueueItemID.isEmpty { items.append(("playQueueItemID", playQueueItemID)) }
        return items
    }
}

/// The server's acknowledgment of a timeline report:
/// `<MediaContainer size="0" playbackState="progress|complete|ignore"
/// skipCount="0" viewCount="N" viewOffset="N|-1">`.
/// `viewOffset == -1` means cleared; `viewCount` is the resulting count.
public enum TimelineAck: Sendable, Equatable {
    case progress(viewCount: Int?, viewOffset: Int?)
    case complete(viewCount: Int?)
    case ignore
    case unknown(String)

    public var isComplete: Bool {
        if case .complete = self { return true }
        return false
    }

    public var isIgnore: Bool {
        if case .ignore = self { return true }
        return false
    }
}

/// XML attribute parser for timeline acknowledgments.
final class PlexTimelineAckXMLParser: NSObject, XMLParserDelegate {
    private(set) var containerAttributes: [String: String]?
    private var sawContainer = false

    static func parse(_ data: Data) -> [String: String]? {
        let delegate = PlexTimelineAckXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.containerAttributes
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "MediaContainer", !sawContainer {
            sawContainer = true
            containerAttributes = attributeDict
        }
    }
}

public enum TimelineAckParser {
    /// Tolerant of JSON too (if a server or proxy answers JSON with the same
    /// keys) — XML is what PMS 1.43.6 returns.
    public static func parse(_ data: Data) -> TimelineAck {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let container = (object["MediaContainer"] as? [String: Any]) ?? object
            if let attrs = container as? [String: String] {
                return ack(from: attrs)
            }
            var attrs: [String: String] = [:]
            for (key, value) in container {
                if let string = value as? String { attrs[key] = string }
                else if let number = value as? NSNumber { attrs[key] = number.stringValue }
            }
            if attrs["playbackState"] != nil { return ack(from: attrs) }
        }
        if let attrs = PlexTimelineAckXMLParser.parse(data) {
            return ack(from: attrs)
        }
        return .unknown("unparseable timeline ack")
    }

    static func ack(from attrs: [String: String]) -> TimelineAck {
        let state = attrs["playbackState"]?.lowercased() ?? ""
        let viewCount = attrs["viewCount"].flatMap(Int.init)
        let viewOffset = attrs["viewOffset"].flatMap(Int.init)
        switch state {
        case "progress": return .progress(viewCount: viewCount, viewOffset: viewOffset)
        case "complete": return .complete(viewCount: viewCount)
        case "ignore": return .ignore
        default: return .unknown(state.isEmpty ? "missing playbackState" : state)
        }
    }
}

/// Server watch-state preferences read from `GET /:/prefs`.
/// Defaults match the observed PMS 1.43.6 install when a key is absent.
public struct PlexServerPrefs: Sendable, Equatable {
    /// `LibraryVideoPlayedThreshold` — percent watched that completes a video.
    public var playedThresholdPercent: Int
    /// `LibraryVideoPlayedAtBehaviour` — 1 = never, 2 = at credits marker, 3 = at threshold %.
    public var playedAtBehaviour: Int
    /// `OnDeckWindow` — days for Continue Watching.
    public var onDeckWindow: Int
    public var raw: [String: String]

    public init(playedThresholdPercent: Int = 90, playedAtBehaviour: Int = 3,
                onDeckWindow: Int = 16, raw: [String: String] = [:]) {
        self.playedThresholdPercent = playedThresholdPercent
        self.playedAtBehaviour = playedAtBehaviour
        self.onDeckWindow = onDeckWindow
        self.raw = raw
    }

    public static let defaults = PlexServerPrefs()
}

/// `GET /:/prefs` parser — JSON preferred, XML tolerated.
public enum PlexServerPrefsParser {
    public static func parse(_ data: Data) -> PlexServerPrefs {
        var raw: [String: String] = [:]
        if let object = try? JSONSerialization.jsonObject(with: data) {
            if let dict = object as? [String: Any], let container = dict["MediaContainer"] as? [String: Any] {
                collect(container, into: &raw)
            } else if let dict = object as? [String: Any] {
                collect(dict, into: &raw)
            } else if let array = object as? [[String: Any]] {
                collect(array, into: &raw)
            }
        } else {
            raw = parseXML(data)
        }
        func value(_ key: String) -> Int? {
            raw[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        return PlexServerPrefs(
            playedThresholdPercent: value("LibraryVideoPlayedThreshold") ?? 90,
            playedAtBehaviour: value("LibraryVideoPlayedAtBehaviour") ?? 3,
            onDeckWindow: value("OnDeckWindow") ?? 16,
            raw: raw
        )
    }

    private static func collect(_ dict: [String: Any], into raw: inout [String: String]) {
        if let settings = dict["Setting"] as? [[String: Any]] {
            collect(settings, into: &raw)
            return
        }
        if let id = dict["id"] as? String, let value = dict["value"] {
            raw[id] = "\(value)"
        }
    }

    private static func collect(_ settings: [[String: Any]], into raw: inout [String: String]) {
        for setting in settings {
            if let id = setting["id"] as? String {
                if let value = setting["value"] { raw[id] = "\(value)" }
                else if let value = setting["default"] { raw[id] = "\(value)" }
            }
        }
    }

    private static func parseXML(_ data: Data) -> [String: String] {
        let delegate = PlexPrefsXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.values
    }
}

final class PlexPrefsXMLParser: NSObject, XMLParserDelegate {
    var values: [String: String] = [:]

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "Setting", let id = attributeDict["id"] {
            values[id] = attributeDict["value"] ?? attributeDict["defaultValue"] ?? ""
        }
    }
}

extension PlexServerClient {
    /// `POST /:/timeline` — returns the server's ack (progress / complete /
    /// ignore). Query-only fields; token rides in the identity header.
    public func sendTimeline(_ report: TimelineReport, sessionID: UUID,
                             clientIdentifier: String) async throws -> TimelineAck {
        let components = self.components("/:/timeline", report.queryItems)
        return TimelineAckParser.parse(try await request(components, method: "POST",
                                     extraHeaders: [
                                        "X-Plex-Session-Identifier": sessionID.uuidString,
                                        "X-Plex-Client-Identifier": clientIdentifier,
                                     ]))
    }

    /// `GET /:/prefs` with JSON preferred (Accept: application/json).
    public func serverPrefs() async throws -> PlexServerPrefs {
        let data = try await request(components("/:/prefs"))
        return PlexServerPrefsParser.parse(data)
    }
}
