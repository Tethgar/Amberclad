import XCTest
@testable import PlexKit

/// Phase 2 PlexKit coverage: markers/chapters/DOVI models, header-only token
/// transport, playback/decision/transcode request contracts, timeline acks,
/// and prefs parsing. Phase 6 adds original-part download request coverage.
final class PlaybackRequestTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func data(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw PlexAPIError.decoding("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    private let identity = PlexIdentity(
        clientIdentifier: "test-client-id", productName: "Amberclad", productVersion: "0.1.0",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple"
    )
    private let secretToken = "super-secret-token-12345"

    private func makeClient() -> PlexServerClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return PlexServerClient(baseURL: URL(string: "https://172-16-0-1.test.plex.direct:32400")!,
                                token: secretToken, identity: identity, session: session)
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.box.reset()
    }

    // MARK: - Models

    func testMarkerChapterAndStreamDecodeFromFixtures() throws {
        let crossing = try PlexJSON.decode(PlexMetadataResponse.self,
                                            from: try data("docs/phase-0/fixtures/episode-crossing.json"))
        let episode = try XCTUnwrap(crossing.container.metadata?.first)
        let markers = try XCTUnwrap(episode.marker)
        XCTAssertEqual(markers.count, 2)
        XCTAssertTrue(markers.allSatisfy { $0.startTimeOffset != nil })
        let intro = try XCTUnwrap(markers.first { $0.type == "intro" })
        XCTAssertEqual(intro.startMs, 60414)
        XCTAssertEqual(intro.endMs, 145183)
        let credits = try XCTUnwrap(markers.first { $0.type == "credits" })
        XCTAssertEqual(credits.startMs, 2518251)
        XCTAssertEqual(credits.finalFlag, true, "`final` attribute decodes")
        let chapters = try XCTUnwrap(episode.chapter)
        XCTAssertEqual(chapters.count, 7)
        XCTAssertEqual(chapters.first?.index, 1)
        XCTAssertEqual(chapters.first?.thumb, "/library/media/3491/chapterImages/1")
        let video = try XCTUnwrap(episode.firstMedia?.firstPart?.streams?.first { $0.streamType == 1 })
        XCTAssertEqual(video.codec, "av1")
        XCTAssertEqual(video.bitDepth, 10)
        XCTAssertEqual(video.colorTrc, "bt709")
        XCTAssertEqual(video.displayTitle, "1080p")
        XCTAssertEqual(video.dolbyVisionProfile, nil)
        XCTAssertFalse(video.isDolbyVision)

        let rayGunn = try PlexJSON.decode(PlexMetadataResponse.self,
                                          from: try data("docs/phase-0/fixtures/item-ray-gunn.json"))
        let rgVideo = try XCTUnwrap(rayGunn.container.metadata?.first?.firstMedia?.firstPart?.streams?.first { $0.streamType == 1 })
        XCTAssertEqual(rgVideo.colorTrc, "smpte2084")
        XCTAssertEqual(rgVideo.colorPrimaries, "bt2020")
        XCTAssertEqual(rgVideo.bitDepth, 10)
        XCTAssertEqual(rgVideo.streamType, 1)

        let cloneWars = try PlexJSON.decode(PlexMetadataResponse.self,
                                             from: try data("docs/phase-0/fixtures/item-clone-wars.json"))
        let cwMedia = try XCTUnwrap(cloneWars.container.metadata?.first?.firstMedia)
        let cwAudio = try XCTUnwrap(cwMedia.parts?.first?.streams?.first { $0.streamType == 2 && $0.codec == "truehd" })
        XCTAssertEqual(cwAudio.channels, 6)
        XCTAssertEqual(cwAudio.audioChannelLayout, "5.1(side)")
    }

    func testDolbyVisionStreamFields() throws {
        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","Media":[{"container":"mkv","videoCodec":"hevc","Part":[{"key":"/library/parts/1/a/file.mkv","Stream":[
          {"streamType":1,"codec":"hevc","DOVIPresent":true,"DOVIProfile":5,"DOVIVersion":"1.0","DOVIBLPresent":true,"DOVIELPresent":false,"DOVIRPUPresent":true,"colorTrc":"smpte2084","bitDepth":10,"width":3840,"height":2160}
        ]}]}]}]}}
        """
        let item = try XCTUnwrap(try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8)).container.metadata?.first)
        let stream = try XCTUnwrap(item.firstMedia?.firstPart?.streams?.first)
        XCTAssertTrue(stream.isDolbyVision)
        XCTAssertEqual(stream.dolbyVisionProfile, 5)
        XCTAssertEqual(stream.DOVILevel, nil)

        let p8 = PlexStream.decodeForTesting(DOVIProfile: 8, DOVIBLCompatID: 4)
        XCTAssertEqual(p8.dolbyVisionProfile, 84)
        let p81 = PlexStream.decodeForTesting(DOVIProfile: 8, DOVIBLCompatID: 1)
        XCTAssertEqual(p81.dolbyVisionProfile, 81)
        let p7 = PlexStream.decodeForTesting(DOVIProfile: 7, ELPresent: true)
        XCTAssertEqual(p7.dolbyVisionProfile, 7)
        let plain = PlexStream.decodeForTesting(DOVIProfile: nil, DOVIBLCompatID: nil)
        XCTAssertFalse(plain.isDolbyVision)
        XCTAssertNil(plain.dolbyVisionProfile)
    }

    // MARK: - Token safety

    func testNoTokenInAnyRequestQuery() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"20082"}]}}"#.utf8))

        _ = try await client.item(ratingKey: "20082")
        _ = try await client.fullItem(ratingKey: "20082")
        _ = try await client.probe()
        _ = try await client.sections()
        let playback = client.playbackRequest(forPartKey: "/library/parts/26594/1797724200/file.mkv")

        let requests = StubURLProtocol.box.requests
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        for request in requests {
            let url = try XCTUnwrap(request.url)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let names = (components?.queryItems ?? []).map(\.name)
            XCTAssertFalse(names.contains("X-Plex-Token"), "query must not carry X-Plex-Token: \(url.absoluteString)")
            XCTAssertFalse(url.absoluteString.contains(secretToken))
            XCTAssertFalse(url.absoluteString.contains("X-Plex-Token"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
        }

        // Original part URL: no query at all, token only in headers.
        let partURL = playback.url
        XCTAssertEqual(partURL.path, "/library/parts/26594/1797724200/file.mkv")
        XCTAssertNil(URLComponents(url: partURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertFalse(partURL.absoluteString.contains(secretToken))
        let headers = playback.forTransport()
        XCTAssertEqual(headers["X-Plex-Token"], secretToken)
        XCTAssertEqual(headers["Accept"], "*/*")
        XCTAssertEqual(headers["X-Plex-Client-Identifier"], "test-client-id")

        // Redacted descriptions never expose headers.
        let descriptions = [String(describing: playback), String(reflecting: playback), "\(playback)"]
        for text in descriptions {
            XCTAssertFalse(text.contains(secretToken), "token leaked in description: \(text)")
            XCTAssertFalse(text.contains("testing"), "headers printed: \(text)")
            XCTAssertTrue(text.contains("redacted"), "headers must be redacted: \(text)")
        }
        let dumped = String(reflecting: Mirror(reflecting: playback))
        XCTAssertFalse(dumped.contains(secretToken))
        XCTAssertTrue(playback.description.contains(partURL.path))
    }

    func testFullItemIncludesMarkersAndChapters() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"Metadata":[{"ratingKey":"1142"}]}}"#.utf8))
        _ = try await client.fullItem(ratingKey: "1142")
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let components = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.path, "/library/metadata/1142")
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["includeMarkers"], "1")
        XCTAssertEqual(query["includeChapters"], "1")
        XCTAssertNil(query["skipRefresh"], "fresh analysis stamps required")
        XCTAssertNil(query["X-Plex-Token"])
    }

    // MARK: - Timeline

    func testTimelineAckParsing() throws {
        let progress = TimelineAckParser.parse(try data("docs/phase-2/fixtures/timeline-ack-progress.xml"))
        XCTAssertEqual(progress, .progress(viewCount: 0, viewOffset: 257362))
        let complete = TimelineAckParser.parse(try data("docs/phase-2/fixtures/timeline-ack-complete.xml"))
        XCTAssertEqual(complete, .complete(viewCount: 1))
        let ignore = TimelineAckParser.parse(try data("docs/phase-2/fixtures/timeline-ack-ignore.xml"))
        XCTAssertEqual(ignore, .ignore)
        XCTAssertTrue(TimelineAckParser.parse(Data("<MediaContainer playbackState=\"weird\"/>".utf8)) == .unknown("weird"))
        XCTAssertTrue(TimelineAckParser.parse(Data("not xml".utf8)) == .unknown("unparseable timeline ack"))

        // -1 viewOffset = cleared
        let cleared = TimelineAckParser.parse(Data("<MediaContainer playbackState=\"complete\" viewCount=\"2\" viewOffset=\"-1\"/>".utf8))
        XCTAssertEqual(cleared, .complete(viewCount: 2))
        let json = TimelineAckParser.parse(Data(#"{"MediaContainer":{"playbackState":"progress","viewCount":0,"viewOffset":123}}"#.utf8))
        XCTAssertEqual(json, .progress(viewCount: 0, viewOffset: 123))
    }

    func testTimelineRequestSnapshot() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (200, Data("<MediaContainer size=\"0\" playbackState=\"progress\" viewCount=\"0\" viewOffset=\"257362\"/>".utf8))
        let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let report = TimelineReport(ratingKey: "1142", state: "playing", timeMs: 257362,
                                    durationMs: 2573627, continuing: nil, updated: 1798160000,
                                    offline: false, playQueueItemID: nil)
        let ack = try await client.sendTimeline(report, sessionID: sessionID, clientIdentifier: "test-client-id")
        XCTAssertEqual(ack, .progress(viewCount: 0, viewOffset: 257362))

        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        let components = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.path, "/:/timeline")
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["key"], "/library/metadata/1142")
        XCTAssertEqual(query["ratingKey"], "1142")
        XCTAssertEqual(query["state"], "playing")
        XCTAssertEqual(query["time"], "257362")
        XCTAssertEqual(query["duration"], "2573627")
        XCTAssertEqual(query["updated"], "1798160000")
        XCTAssertEqual(query["offline"], "0")
        XCTAssertNil(query["playQueueItemID"], "play queue ids omitted this phase")
        XCTAssertNil(query["X-Plex-Token"])
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Session-Identifier"), sessionID.uuidString)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "test-client-id")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
    }

    // MARK: - Decision / transcode contracts

    func testDecisionParsingFromRecordedFixtures() throws {
        let legacy = PlexDecisionXMLParser.parse(try data("docs/phase-2/fixtures/decision-ray-gunn-legacy.xml"))
        XCTAssertEqual(legacy.container["directPlayDecisionCode"], "3000")
        XCTAssertEqual(legacy.container["transcodeDecisionCode"], "1001")
        XCTAssertEqual(legacy.container["generalDecisionCode"], "1001")
        XCTAssertEqual(legacy.container["directPlayDecisionText"], "App cannot direct play this item. No direct play video profile exists for protocol http, with container mkv, and video codec hevc.")
        XCTAssertEqual(legacy.part?["decision"], "transcode")
        XCTAssertNil(legacy.container["mdeDecisionCode"])

        let mde = PlexDecisionXMLParser.parse(try data("docs/phase-2/fixtures/decision-ray-gunn-mde.xml"))
        XCTAssertEqual(mde.container["mdeDecisionCode"], "1000")
        XCTAssertEqual(mde.container["mdeDecisionText"], "Direct play OK.")
        XCTAssertEqual(mde.part?["decision"], "directplay")
        // Fixtures must be sanitized.
        let raw = try String(contentsOf: repoRoot.appendingPathComponent("docs/phase-2/fixtures/decision-ray-gunn-legacy.xml"), encoding: .utf8)
        XCTAssertFalse(raw.contains("X-Plex-Token"))
    }

    func testDecisionRequestContractLegacyAndMDE() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (200, try data("docs/phase-2/fixtures/decision-ray-gunn-legacy.xml"))

        let legacy = try await client.decision(ratingKey: "20082", mode: .legacy)
        XCTAssertEqual(legacy.httpStatus, 200)
        XCTAssertEqual(legacy.directPlayCode, 3000)
        XCTAssertEqual(legacy.transcodeCode, 1001)
        XCTAssertEqual(legacy.generalCode, 1001)
        XCTAssertEqual(legacy.partDecision, "transcode")

        let legacyRequest = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let legacyURL = try XCTUnwrap(legacyRequest.url)
        let legacyComponents = URLComponents(url: legacyURL, resolvingAgainstBaseURL: false)
        XCTAssertEqual(legacyComponents?.path, "/video/:/transcode/universal/decision")
        let legacyQuery = legacyComponents?.percentEncodedQuery ?? ""
        XCTAssertTrue(legacyQuery.contains("path=/library/metadata/20082"), "raw unencoded slashes: \(legacyQuery)")
        XCTAssertFalse(legacyQuery.contains("%2Flibrary"))
        XCTAssertFalse(legacyQuery.contains("hasMDE=1"))
        XCTAssertFalse(legacyQuery.contains("partIndex=-1"))
        XCTAssertFalse(legacyQuery.contains(secretToken))
        XCTAssertEqual(legacyRequest.value(forHTTPHeaderField: "X-Plex-Platform"), "Windows")
        XCTAssertEqual(legacyRequest.value(forHTTPHeaderField: "X-Plex-Platform-Version"), "10")
        XCTAssertEqual(legacyRequest.value(forHTTPHeaderField: "X-Plex-Client-Profile-Name"), "generic")
        XCTAssertNotNil(legacyRequest.value(forHTTPHeaderField: "X-Plex-Session-Identifier"))
        XCTAssertEqual(legacyRequest.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
        // Profile-extra rides URL-encoded in the query; legacy never has replace=true.
        let encodedExtra = try XCTUnwrap(legacyComponents?.queryItems?.first { $0.name == "X-Plex-Client-Profile-Extra" }?.value)
        let decodedExtra = try XCTUnwrap(encodedExtra.removingPercentEncoding)
        XCTAssertTrue(decodedExtra.contains("add-transcode-target("))
        XCTAssertTrue(decodedExtra.contains("|hevc"))
        XCTAssertFalse(decodedExtra.contains("replace=true"))
        XCTAssertFalse(legacyQuery.contains("|"), "profile-extra must be percent-encoded in the query")
        XCTAssertTrue(legacyQuery.contains("%7C"), "pipe is percent-encoded in the query")

        StubURLProtocol.box.defaultResponse = (200, try data("docs/phase-2/fixtures/decision-ray-gunn-mde.xml"))
        let mde = try await client.decision(ratingKey: "20082", mediaIndex: 0, partIndex: 0, mode: .mde)
        XCTAssertEqual(mde.mdeCode, 1000)
        XCTAssertEqual(mde.partDecision, "directplay")
        let mdeURL = try XCTUnwrap(StubURLProtocol.box.requests.last?.url)
        let mdeQuery = URLComponents(url: mdeURL, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        XCTAssertTrue(mdeQuery.contains("hasMDE=1"))
        XCTAssertTrue(mdeQuery.contains("mediaIndex=0"))
        XCTAssertTrue(mdeQuery.contains("partIndex=0"))
        XCTAssertFalse(mdeQuery.contains("partIndex=-1"))
        let mdeExtra = try XCTUnwrap(URLComponents(url: mdeURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "X-Plex-Client-Profile-Extra" }?.value?.removingPercentEncoding)
        XCTAssertTrue(mdeExtra.contains("replace=true"), "MDE profile-extra carries replace=true")
    }

    func testDecisionHTTPErrorIsReturnedNotThrown() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (400, Data("<html>Bad Request</html>".utf8))
        let response = try await client.decision(ratingKey: "20082", mode: .legacy)
        XCTAssertEqual(response.httpStatus, 400)
        XCTAssertNil(response.directPlayCode)
        XCTAssertTrue(response.sanitizedBody.contains("Bad Request"))
    }

    func testTranscodeStartAndStopURLsAreTokenFree() {
        let session = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let base = URL(string: "https://172-16-0-1.test.plex.direct:32400")!
        let start = PlexPlaybackRequestBuilder.transcodeStartURL(
            baseURL: base, ratingKey: "20082", mediaIndex: 0, partIndex: 0, session: session,
            offsetSeconds: 12.5, location: "lan", directPlay: false, directStream: false, hasMDE: true
        )
        let url = start!
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path,
                       "/video/:/transcode/universal/start.m3u8")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        XCTAssertTrue(query.contains("path=/library/metadata/20082"))
        XCTAssertTrue(query.contains("mediaIndex=0"))
        XCTAssertTrue(query.contains("partIndex=0"))
        XCTAssertTrue(query.contains("protocol=hls"))
        XCTAssertTrue(query.contains("session=\(session.uuidString)"))
        XCTAssertTrue(query.contains("directPlay=0"))
        XCTAssertTrue(query.contains("directStream=0"))
        XCTAssertTrue(query.contains("location=lan"))
        XCTAssertTrue(query.contains("offset=12"))
        XCTAssertFalse(query.contains("X-Plex-Token"))
        XCTAssertFalse(url.absoluteString.contains("token"))

        let stop = PlexPlaybackRequestBuilder.transcodeStopURL(baseURL: base, session: session)!
        XCTAssertEqual(URLComponents(url: stop, resolvingAgainstBaseURL: false)?.path,
                       "/video/:/transcode/universal/stop")
        XCTAssertTrue(stop.absoluteString.contains(session.uuidString))
    }

    func testProfileExtraEncoding() {
        let legacy = PlexPlaybackRequestBuilder.profileExtra(hasMDE: false)
        let mde = PlexPlaybackRequestBuilder.profileExtra(hasMDE: true)
        XCTAssertFalse(legacy.contains("replace=true"))
        XCTAssertTrue(mde.contains("replace=true"))
        XCTAssertFalse(legacy.contains("add-direct-play-profile"))
        let encoded = PlexPlaybackRequestBuilder.encodeQueryValue(legacy)
        XCTAssertFalse(encoded.contains("|"))
        XCTAssertFalse(encoded.contains("("))
        XCTAssertFalse(encoded.contains(")"))
        XCTAssertFalse(encoded.contains("+"), "the + directive separator must be encoded too")
        XCTAssertEqual(encoded.removingPercentEncoding, legacy)
    }

    // MARK: - Downloads (Phase 6)

    func testDownloadPartRequestCarriesRangeHeaders() {
        let client = makeClient()
        let partKey = "/library/parts/26594/1797724200/file.mkv"

        let fresh = PlexDownloadRequestBuilder.partRequest(client: client, partKey: partKey)
        XCTAssertEqual(fresh.url.path, partKey)
        XCTAssertNil(URLComponents(url: fresh.url, resolvingAgainstBaseURL: false)?.queryItems,
                     "part URLs never carry a query")
        XCTAssertFalse(fresh.url.absoluteString.contains(secretToken))
        XCTAssertEqual(fresh.headers["X-Plex-Token"], secretToken, "token rides in headers only")
        XCTAssertEqual(fresh.headers["Accept"], "*/*")
        XCTAssertEqual(fresh.headers["X-Plex-Client-Identifier"], "test-client-id")
        XCTAssertNil(fresh.headers["Range"], "a fresh download sends no Range")
        XCTAssertNil(fresh.headers["If-Range"])

        let resumed = PlexDownloadRequestBuilder.partRequest(client: client, partKey: partKey,
                                                             rangeStart: 1_048_576, ifRange: "W/\"abc\"")
        XCTAssertEqual(resumed.headers["Range"], "bytes=1048576-")
        XCTAssertEqual(resumed.headers["If-Range"], "W/\"abc\"")
        XCTAssertEqual(resumed.url, fresh.url, "resume reuses the same URL resolution")
        XCTAssertFalse(resumed.url.absoluteString.contains(secretToken))

        // A zero offset and an empty ETag never emit the optional headers.
        let zero = PlexDownloadRequestBuilder.partRequest(client: client, partKey: partKey, rangeStart: 0)
        XCTAssertNil(zero.headers["Range"])
        let empty = PlexDownloadRequestBuilder.partRequest(client: client, partKey: partKey, ifRange: "")
        XCTAssertNil(empty.headers["If-Range"])

        // Absolute part keys pass through unchanged.
        let absolute = PlexDownloadRequestBuilder.partRequest(client: client,
                                                              partKey: "https://parts.test.plex.direct/parts/file.mkv")
        XCTAssertEqual(absolute.url.absoluteString, "https://parts.test.plex.direct/parts/file.mkv")
    }

    func testDownloadRequestSourceDescriptionStaysRedacted() {
        // The builder reuses playbackRequest(forPartKey:); the value that can
        // cross logging boundaries keeps its redacted description, and the raw
        // header dictionary goes straight to URLRequest, never to a log.
        let source = makeClient().playbackRequest(forPartKey: "/library/parts/26594/file.mkv")
        for text in [String(describing: source), "\(source)"] {
            XCTAssertFalse(text.contains(secretToken), "token leaked in description: \(text)")
            XCTAssertTrue(text.contains("redacted"), text)
        }
    }

    // MARK: - Prefs

    func testServerPrefsParsing() throws {
        let xml = PlexServerPrefsParser.parse(try data("docs/phase-2/fixtures/prefs-sample.xml"))
        XCTAssertEqual(xml.playedThresholdPercent, 95)
        XCTAssertEqual(xml.playedAtBehaviour, 3)
        XCTAssertEqual(xml.onDeckWindow, 16)

        let json = PlexServerPrefsParser.parse(try data("docs/phase-2/fixtures/prefs-sample.json"))
        XCTAssertEqual(json.playedThresholdPercent, 95)
        XCTAssertEqual(json.playedAtBehaviour, 3)
        XCTAssertEqual(json.onDeckWindow, 16)

        let fallback = PlexServerPrefsParser.parse(Data("{}".utf8))
        XCTAssertEqual(fallback.playedThresholdPercent, 90)
        XCTAssertEqual(fallback.playedAtBehaviour, 3)
        XCTAssertEqual(fallback.onDeckWindow, 16)
    }

    func testServerPrefsRequestIsHeaderOnly() async throws {
        let client = makeClient()
        StubURLProtocol.box.defaultResponse = (200, try data("docs/phase-2/fixtures/prefs-sample.json"))
        let prefs = try await client.serverPrefs()
        XCTAssertEqual(prefs.playedThresholdPercent, 95)
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "/:/prefs")
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
    }
}

/// Thread-safe stub protocol with configurable responses and request capture.
/// `defaultHeaders` rides on the stubbed response (Phase 6: 503 Retry-After
/// coverage for the download-queue media endpoint). Enqueued responses take
/// precedence FIFO over `defaultResponse` once (pagination loops: a full page
/// followed by a partial one).
final class StubURLProtocolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var _defaultResponse: (status: Int, body: Data) = (200, Data())
    private var _defaultHeaders: [String: String] = [:]
    private var _queued: [(status: Int, body: Data)] = []

    func reset() { lock.withLock { _requests = []; _defaultResponse = (200, Data()); _defaultHeaders = [:]; _queued = [] } }
    var requests: [URLRequest] { lock.withLock { _requests } }
    func record(_ request: URLRequest) { lock.withLock { _requests.append(request) } }
    var defaultResponse: (status: Int, body: Data) {
        get { lock.withLock { _defaultResponse } }
        set { lock.withLock { _defaultResponse = newValue } }
    }
    var defaultHeaders: [String: String] {
        get { lock.withLock { _defaultHeaders } }
        set { lock.withLock { _defaultHeaders = newValue } }
    }
    func enqueue(_ response: (status: Int, body: Data)) { lock.withLock { _queued.append(response) } }
    /// FIFO queue first, else the default response.
    func nextResponse() -> (status: Int, body: Data) {
        lock.withLock {
            guard !_queued.isEmpty else { return _defaultResponse }
            return _queued.removeFirst()
        }
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let box = StubURLProtocolBox()

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override class func canInit(with request: URLRequest) -> Bool { true }

    override func startLoading() {
        Self.box.record(request)
        let responseSpec = Self.box.nextResponse()
        let headers = Self.box.defaultHeaders
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://localhost")!,
            statusCode: responseSpec.status, httpVersion: "HTTP/1.1",
            headerFields: headers.isEmpty ? nil : headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseSpec.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension PlexStream {
    static func decodeForTesting(DOVIProfile: Int?, DOVIBLCompatID: Int? = nil, ELPresent: Bool? = nil) -> PlexStream {
        var object: [String: Any] = ["streamType": 1, "codec": "hevc"]
        if let DOVIProfile {
            object["DOVIPresent"] = true
            object["DOVIProfile"] = DOVIProfile
        }
        if let DOVIBLCompatID { object["DOVIBLCompatID"] = DOVIBLCompatID }
        if let ELPresent { object["DOVIELPresent"] = ELPresent }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(PlexStream.self, from: data)
    }
}
