import XCTest
@testable import PlexKit

/// Phase 4 Step 14: pure SSE parser + tolerant notification decoding +
/// header-only stream request contract. Fixtures encode the live Q1 probe
/// frame (`PlaySessionStateNotification{sessionKey, clientIdentifier, guid,
/// ratingKey, url, key, viewOffset, state}`).
final class SSEParserTests: XCTestCase {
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

    // MARK: - Fixtures (embedded; mirrored under docs/phase-4/fixtures/)

    private let playingFrame = """
    event: playing
    data: {"PlaySessionStateNotification":{"sessionKey":"42","clientIdentifier":"probe-client-id","guid":"plex://episode/5d9c086c8b3e4700b2f0b6a7a2f0e111","ratingKey":"1142","url":"/library/metadata/1142","key":"/library/metadata/1142","viewOffset":257362,"state":"playing"}}

    """

    func testParsesPlayingFrameFromRecordedFixture() throws {
        let frames = SSEParser.parse(playingFrame)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.event, "playing")
        let event = try XCTUnwrap(PlexNotificationEvent.decode(event: frames[0].event,
                                                               data: frames[0].data))
        guard case .playSession(let note) = event else {
            return XCTFail("expected a playSession event")
        }
        XCTAssertEqual(note.sessionKey, "42")
        XCTAssertEqual(note.clientIdentifier, "probe-client-id")
        XCTAssertEqual(note.guid, "plex://episode/5d9c086c8b3e4700b2f0b6a7a2f0e111")
        XCTAssertEqual(note.ratingKey, "1142")
        XCTAssertEqual(note.url, "/library/metadata/1142")
        XCTAssertEqual(note.key, "/library/metadata/1142")
        XCTAssertEqual(note.viewOffset, 257_362)
        XCTAssertEqual(note.state, "playing")

        // PMS historically sends an array payload; accept both shapes
        // tolerantly, plus unknown/extra fields and missing optional keys.
        let arrayJSON = #"{"PlaySessionStateNotification":[{"sessionKey":"7","clientIdentifier":"other-client","ratingKey":"20082","viewOffset":"138348","state":"paused","title":"Ray Gunn","unknownField":true}]}"#
        let arrayEvent = try XCTUnwrap(PlexNotificationEvent.decode(event: "playing", data: arrayJSON))
        guard case .playSession(let arrayNote) = arrayEvent else {
            return XCTFail("expected a playSession event from the array shape")
        }
        XCTAssertEqual(arrayNote.ratingKey, "20082")
        XCTAssertEqual(arrayNote.clientIdentifier, "other-client")
        XCTAssertEqual(arrayNote.viewOffset, 138_348, "stringified numbers are tolerated")
        XCTAssertEqual(arrayNote.state, "paused")
        XCTAssertNil(arrayNote.guid, "missing keys are tolerated")

        // Missing ratingKey/key cannot be mapped to an item: skipped, never thrown.
        let missingKey = #"{"PlaySessionStateNotification":{"sessionKey":"1","state":"playing"}}"#
        XCTAssertNil(PlexNotificationEvent.decode(event: "playing", data: missingKey))
        // A metadata path in `key` is enough to derive the ratingKey.
        let derivedKey = #"{"PlaySessionStateNotification":{"key":"/library/metadata/1142","state":"playing"}}"#
        let derived = try XCTUnwrap(PlexNotificationEvent.decode(event: "playing", data: derivedKey))
        guard case .playSession(let derivedNote) = derived else { return XCTFail("expected playSession") }
        XCTAssertEqual(derivedNote.ratingKey, "1142")
    }

    func testIgnoresPingAndComments() {
        let fixture = """
        : keep-alive comment

        event: ping
        data: {}

        data: {}

        event: playing
        data: {"PlaySessionStateNotification":{"sessionKey":"9","clientIdentifier":"other","ratingKey":"1142","viewOffset":250000,"state":"paused"}}

        """
        let frames = SSEParser.parse(fixture)
        // Comments are dropped by the parser; ping frames parse but decode to nil.
        XCTAssertFalse(frames.contains { $0.data.contains("keep-alive") })
        let events = frames.compactMap { PlexNotificationEvent.decode(event: $0.event, data: $0.data) }
        XCTAssertEqual(events.count, 1, "pings and comments never produce notification events")
        guard case .playSession(let note) = events[0] else { return XCTFail("expected playSession") }
        XCTAssertEqual(note.ratingKey, "1142")
        XCTAssertEqual(note.state, "paused")
        XCTAssertEqual(note.viewOffset, 250_000)
    }

    func testParsesTimelineEntryFrame() throws {
        let fixture = """
        event: timeline
        data: {"TimelineEntry":{"ratingKey":"20082","key":"/library/metadata/20082","state":"stopped","time":250000,"duration":9000000,"viewOffset":250000,"updated":1798174000}}

        """
        let frames = SSEParser.parse(fixture)
        XCTAssertEqual(frames.count, 1)
        let event = try XCTUnwrap(PlexNotificationEvent.decode(event: frames[0].event,
                                                               data: frames[0].data))
        guard case .timeline(let entry) = event else {
            return XCTFail("expected a timeline event")
        }
        XCTAssertEqual(entry.ratingKey, "20082")
        XCTAssertEqual(entry.key, "/library/metadata/20082")
        XCTAssertEqual(entry.state, "stopped")
        XCTAssertEqual(entry.time, 250_000)
        XCTAssertEqual(entry.duration, 9_000_000)
        XCTAssertEqual(entry.viewOffset, 250_000)
        XCTAssertEqual(entry.updated, 1_798_174_000)
        XCTAssertNil(entry.identifier)
    }

    func testUnknownEventTypeIgnored() {
        let fixture = """
        event: status
        data: {"SomethingElse":{"foo":"bar"}}

        event: playing
        data: not-json-at-all

        event: playing
        data: [1,2,3]

        """
        let frames = SSEParser.parse(fixture)
        XCTAssertEqual(frames.count, 3)
        XCTAssertNil(PlexNotificationEvent.decode(event: "status", data: frames[0].data))
        XCTAssertNil(PlexNotificationEvent.decode(event: "playing", data: frames[1].data))
        XCTAssertNil(PlexNotificationEvent.decode(event: "playing", data: frames[2].data))
        XCTAssertNil(PlexNotificationEvent.decode(event: "ping", data: "{}"))
        XCTAssertNil(PlexNotificationEvent.decode(event: nil, data: ""))
    }

    func testMultiLineDataJoined() {
        var parser = SSEParser()
        XCTAssertNil(parser.consume(line: "event: note"))
        XCTAssertNil(parser.consume(line: "data: line one"))
        XCTAssertNil(parser.consume(line: "data: line two"))
        XCTAssertNil(parser.consume(line: "id: 7"))
        XCTAssertNil(parser.consume(line: ": a comment"))
        let frame = parser.consume(line: "")
        XCTAssertEqual(frame, SSEParser.Frame(event: "note", data: "line one\nline two"))

        // CRLF tolerance (consume strips a trailing \r; parse normalizes CRLF/CR).
        let crlf = "event: ping\r\ndata: {}\r\n\r\nevent: playing\r\ndata: {}\r\n\r\n"
        let frames = SSEParser.parse(crlf)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].event, "ping")
        XCTAssertEqual(frames[0].data, "{}")
        XCTAssertEqual(frames[1].event, "playing")

        // A frame not followed by a trailing blank line still flushes.
        let unterminated = SSEParser.parse("event: playing\ndata: {}")
        XCTAssertEqual(unterminated.count, 1)
        XCTAssertEqual(unterminated.first?.data, "{}")
    }

    func testStreamRequestHasNoQueryToken() throws {
        let client = makeClient()
        let request = try XCTUnwrap(client.notificationRequest(filters: ["playing", "timeline"]))
        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/:/eventsource/notifications")
        let query = components.queryItems ?? []
        XCTAssertEqual(query.map(\.name), ["filters"], "only the filter rides in the query")
        XCTAssertEqual(query.first?.value, "playing,timeline")
        XCTAssertFalse(url.absoluteString.contains(secretToken), "token never in the URL")
        XCTAssertFalse(url.absoluteString.lowercased().contains("x-plex-token"))
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken,
                       "token rides header-only")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "test-client-id")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
    }

    func testOpenNotificationStreamYieldsDecodedFixtureFrames() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(playingFrame.utf8))
        let client = makeClient()
        let stream = try await client.openNotificationStream(filters: ["playing", "timeline"])
        var events: [PlexNotificationEvent] = []
        for try await event in stream {
            events.append(event)
        }
        XCTAssertEqual(events.count, 1)
        guard case .playSession(let note) = events[0] else { return XCTFail("expected playSession") }
        XCTAssertEqual(note.ratingKey, "1142")
        XCTAssertEqual(note.state, "playing")
        let recorded = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(recorded.url?.path, "/:/eventsource/notifications")
        XCTAssertFalse(recorded.url?.absoluteString.contains(secretToken) ?? true)
        XCTAssertEqual(recorded.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
    }

    func testOpenNotificationStreamSurfacesHTTPErrors() async {
        StubURLProtocol.box.defaultResponse = (401, Data())
        let client = makeClient()
        do {
            _ = try await client.openNotificationStream()
            XCTFail("expected tokenExpired")
        } catch let error as PlexAPIError {
            XCTAssertEqual(error, .tokenExpired)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
