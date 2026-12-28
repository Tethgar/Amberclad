import Foundation

/// A resolved playback source with the headers AetherEngine must send on
/// every fetch. Header values (including `X-Plex-Token`) are only reachable
/// through `forTransport()`; descriptions, mirrors, and diagnostics never
/// print them, and the URL never carries a token.
public struct PlexPlaybackSource: Sendable, Equatable, CustomStringConvertible,
                                 CustomDebugStringConvertible, CustomReflectable {
    public let url: URL
    private let headers: [String: String]

    public init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }

    public func forTransport() -> [String: String] { headers }
    public var headerCount: Int { headers.count }

    /// Host + path only (never the query, which could carry a session id).
    public var hostPathDescription: String {
        "\(url.scheme ?? "?")://\(url.host ?? "?")\(url.port.map { ":\($0)" } ?? "")\(url.path)"
    }

    public var description: String {
        "PlexPlaybackSource(\(hostPathDescription), headers: <redacted: \(headers.count)>)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Parameters of a Plex universal transcode decision request.
public struct PlexDecisionParams: Sendable, Equatable {
    /// `"lan"` or `"wan"`.
    public var location: String
    public var offsetSeconds: Double
    public var subtitles: String
    public var directPlay: Bool
    public var directStream: Bool
    public var mediaBufferSize: Int?

    public init(location: String = "lan", offsetSeconds: Double = 0, subtitles: String = "auto",
                directPlay: Bool = true, directStream: Bool = true, mediaBufferSize: Int? = nil) {
        self.location = location
        self.offsetSeconds = offsetSeconds
        self.subtitles = subtitles
        self.directPlay = directPlay
        self.directStream = directStream
        self.mediaBufferSize = mediaBufferSize
    }
}

/// Legacy (profile-sensitive) vs MDE (`hasMDE=1`) decision requests.
public enum PlexDecisionMode: String, Sendable, Equatable {
    case legacy
    case mde
}

/// Parsed decision response. Codes are 1xxx success, 2xxx general /
/// 3xxx direct-play / 4xxx transcode errors (live-verified 2026-12-24).
public struct PlexDecisionResponse: Sendable, Equatable {
    public var httpStatus: Int
    public var directPlayCode: Int?
    public var directPlayText: String?
    public var transcodeCode: Int?
    public var transcodeText: String?
    public var generalCode: Int?
    public var generalText: String?
    public var mdeCode: Int?
    public var mdeText: String?
    /// First `<Part decision="…">` value ("directplay", "transcode", …).
    public var partDecision: String?
    /// Sanitized raw XML (tokens redacted) for diagnostics only.
    public var sanitizedBody: String

    public init(httpStatus: Int, directPlayCode: Int? = nil, directPlayText: String? = nil,
                transcodeCode: Int? = nil, transcodeText: String? = nil,
                generalCode: Int? = nil, generalText: String? = nil,
                mdeCode: Int? = nil, mdeText: String? = nil,
                partDecision: String? = nil, sanitizedBody: String = "") {
        self.httpStatus = httpStatus
        self.directPlayCode = directPlayCode
        self.directPlayText = directPlayText
        self.transcodeCode = transcodeCode
        self.transcodeText = transcodeText
        self.generalCode = generalCode
        self.generalText = generalText
        self.mdeCode = mdeCode
        self.mdeText = mdeText
        self.partDecision = partDecision
        self.sanitizedBody = sanitizedBody
    }
}

/// Universal transcode decision/start request construction (Phase 0b
/// verified contract, mirrored from `Tools/AmberProbe`):
///
/// - `path` is the raw item key `/library/metadata/{ratingKey}` with
///   unencoded slashes (percent-encoded `%2F` → 400).
/// - The decision endpoint only accepts a whitelisted `X-Plex-Platform`
///   (`Windows`/iOS/Android/tvOS); Mac-like values → 400. The override is
///   scoped to this one request; all other calls keep the honest identity.
/// - `X-Plex-Client-Profile-Name: generic` + encoded
///   `X-Plex-Client-Profile-Extra` directives; `replace=true` only in MDE
///   requests (legacy rejects it with 400).
/// - `hasMDE=1` requires `mediaIndex` and rejects `partIndex=-1`.
public enum PlexPlaybackRequestBuilder {
    /// Profile-extra directive set. `replace=true` is for MDE only.
    public static func profileExtra(hasMDE: Bool) -> String {
        let replace = hasMDE ? "&replace=true" : ""
        return [
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=h264|hevc&audioCodec=aac|ac3|eac3\(replace))",
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mkv&videoCodec=h264|hevc|av1|vc1&audioCodec=aac|ac3|eac3|mp3|opus|truehd|dts|flac\(replace))",
            "add-transcode-target(type=subtitleProfile&context=all&protocol=hls&container=webvtt&subtitleCodec=webvtt\(replace))",
        ].joined(separator: "+")
    }

    /// Percent-encodes a profile-extra value the way Plex Web's
    /// `serializeParams` does when it rides as a query parameter.
    static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Decision URL: manual query so `path=/library/metadata/{rk}` stays
    /// byte-exact (unencoded `/`).
    public static func decisionURL(baseURL: URL, ratingKey: String, mediaIndex: Int, partIndex: Int,
                                   mode: PlexDecisionMode, params: PlexDecisionParams) -> URL? {
        let hasMDE = mode == .mde
        var query = [
            "path=/library/metadata/\(ratingKey)",
            "protocol=hls",
            "directPlay=\(params.directPlay ? 1 : 0)",
            "directStream=\(params.directStream ? 1 : 0)",
            "offset=\(Int(params.offsetSeconds))",
            "location=\(params.location)",
            "context=streaming",
            "subtitles=\(params.subtitles)",
        ]
        if let buffer = params.mediaBufferSize { query.append("mediaBufferSize=\(buffer)") }
        if hasMDE {
            query.append("hasMDE=1")
            query.append("mediaIndex=\(mediaIndex)")
            query.append("partIndex=\(partIndex)")
        } else if mediaIndex != 0 || partIndex != 0 {
            // Legacy mode accepts the indices directly (partIndex must be >= 0).
            query.append("mediaIndex=\(mediaIndex)")
            query.append("partIndex=\(partIndex)")
        }
        query.append("X-Plex-Client-Profile-Extra=\(encodeQueryValue(profileExtra(hasMDE: hasMDE)))")
        let base = baseURL.appendingPathComponent("video/:/transcode/universal/decision")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        // Build percentEncodedQuery manually from already-encoded pieces.
        components.percentEncodedQuery = query.joined(separator: "&")
        return components.url
    }

    /// Decision headers: honest client identity plus the scoped platform
    /// override and generic client profile Plex requires.
    public static func decisionHeaders(identity: PlexIdentity, token: String,
                                       platform: String = "Windows") -> [String: String] {
        var headers = identity.headers(acceptJSON: false, token: token)
        headers["Accept"] = "*/*"
        headers["X-Plex-Platform"] = platform
        switch platform.lowercased() {
        case "windows": headers["X-Plex-Platform-Version"] = "10"
        case "ios", "iphone": headers["X-Plex-Platform-Version"] = "18.0"
        case "android": headers["X-Plex-Platform-Version"] = "14"
        case "tvos", "appletv": headers["X-Plex-Platform-Version"] = "17.0"
        default: break
        }
        headers["X-Plex-Client-Profile-Name"] = "generic"
        headers["X-Plex-Session-Identifier"] = UUID().uuidString
        return headers
    }

    /// HLS transcode start URL (`/video/:/transcode/universal/start.m3u8`).
    /// Experimental: gated behind `.allowPlexConversion` and never used for
    /// Dolby Vision. `directPlay`/`directStream` select the Plex decision
    /// kind (Direct Play remux vs transcode).
    public static func transcodeStartURL(baseURL: URL, ratingKey: String, mediaIndex: Int,
                                         partIndex: Int, session: UUID, offsetSeconds: Double,
                                         location: String, directPlay: Bool, directStream: Bool,
                                         hasMDE: Bool) -> URL? {
        var query = [
            "path=/library/metadata/\(ratingKey)",
            "mediaIndex=\(mediaIndex)",
            "partIndex=\(partIndex)",
            "protocol=hls",
            "directPlay=\(directPlay ? 1 : 0)",
            "directStream=\(directStream ? 1 : 0)",
            "fastSeek=1",
            "session=\(session.uuidString)",
            "offset=\(Int(offsetSeconds))",
            "location=\(location)",
            "context=streaming",
            "X-Plex-Client-Profile-Extra=\(encodeQueryValue(profileExtra(hasMDE: hasMDE)))",
        ]
        if hasMDE { query.insert("hasMDE=1", at: 1) }
        let base = baseURL.appendingPathComponent("video/:/transcode/universal/start.m3u8")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedQuery = query.joined(separator: "&")
        return components.url
    }

    /// `GET /video/:/transcode/universal/stop` teardown for an abandoned
    /// transcode session (only called for sessions we started).
    public static func transcodeStopURL(baseURL: URL, session: UUID) -> URL? {
        let base = baseURL.appendingPathComponent("video/:/transcode/universal/stop")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.percentEncodedQuery = "session=\(session.uuidString)"
        return components.url
    }
}

/// XML attribute parser for `/video/:/transcode/universal/decision`.
final class PlexDecisionXMLParser: NSObject, XMLParserDelegate {
    private(set) var containerAttributes: [String: String] = [:]
    private(set) var firstPartAttributes: [String: String]?
    private var sawContainer = false

    static func parse(_ data: Data) -> (container: [String: String], part: [String: String]?) {
        let parser = PlexDecisionXMLParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return (parser.containerAttributes, parser.firstPartAttributes)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "MediaContainer", !sawContainer {
            sawContainer = true
            containerAttributes = attributeDict
        } else if elementName == "Part", firstPartAttributes == nil {
            firstPartAttributes = attributeDict
        }
    }
}

extension PlexServerClient {
    /// `GET /video/:/transcode/universal/decision` — read-only pre-check used
    /// only when `.allowPlexConversion` is enabled for non-DV content.
    public func decision(ratingKey: String, mediaIndex: Int = 0, partIndex: Int = 0,
                         mode: PlexDecisionMode = .legacy,
                         params: PlexDecisionParams = PlexDecisionParams()) async throws -> PlexDecisionResponse {
        guard let url = PlexPlaybackRequestBuilder.decisionURL(
            baseURL: baseURL, ratingKey: ratingKey, mediaIndex: mediaIndex, partIndex: partIndex,
            mode: mode, params: params
        ) else {
            throw PlexAPIError.invalidResponse("could not build decision URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        let headers = PlexPlaybackRequestBuilder.decisionHeaders(identity: identity, token: token)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("decision")
        }
        let body = PlexRedactor.redact(String(data: data.prefix(16_384), encoding: .utf8) ?? "")
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 498 { throw PlexAPIError.tokenExpired }
            return PlexDecisionResponse(httpStatus: http.statusCode, sanitizedBody: body)
        }
        let parsed = PlexDecisionXMLParser.parse(data)
        let attrs = parsed.container
        func int(_ name: String) -> Int? { attrs[name].flatMap(Int.init) }
        return PlexDecisionResponse(
            httpStatus: http.statusCode,
            directPlayCode: int("directPlayDecisionCode"),
            directPlayText: attrs["directPlayDecisionText"],
            transcodeCode: int("transcodeDecisionCode"),
            transcodeText: attrs["transcodeDecisionText"],
            generalCode: int("generalDecisionCode"),
            generalText: attrs["generalDecisionText"],
            mdeCode: int("mdeDecisionCode"),
            mdeText: attrs["mdeDecisionText"],
            partDecision: parsed.part?["decision"],
            sanitizedBody: body
        )
    }

    /// Builds a Plex HLS transcode source (experimental; gated by planner).
    public func transcodeSource(ratingKey: String, mediaIndex: Int, partIndex: Int,
                                session: UUID, offsetSeconds: Double, location: String,
                                directPlay: Bool, directStream: Bool,
                                hasMDE: Bool) -> PlexPlaybackSource? {
        guard let url = PlexPlaybackRequestBuilder.transcodeStartURL(
            baseURL: baseURL, ratingKey: ratingKey, mediaIndex: mediaIndex, partIndex: partIndex,
            session: session, offsetSeconds: offsetSeconds, location: location,
            directPlay: directPlay, directStream: directStream, hasMDE: hasMDE
        ) else { return nil }
        var headers = identity.headers(token: token)
        headers["Accept"] = "*/*"
        headers["X-Plex-Session-Identifier"] = session.uuidString
        return PlexPlaybackSource(url: url, headers: headers)
    }

    /// Best-effort stop for an abandoned experimental transcode session.
    public func stopTranscode(sessionID: UUID) async {
        guard let url = PlexPlaybackRequestBuilder.transcodeStopURL(baseURL: baseURL, session: sessionID) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        for (key, value) in identity.headers(acceptJSON: false, token: token) { request.setValue(value, forHTTPHeaderField: key) }
        _ = try? await session.data(for: request)
    }
}
