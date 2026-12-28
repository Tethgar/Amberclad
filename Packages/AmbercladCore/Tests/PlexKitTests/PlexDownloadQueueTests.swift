import XCTest
@testable import PlexKit

/// Phase 6 Step 16: the `/downloadQueue` client surface pinned to the live
/// PMS 1.43.6.11212 captures published in `docs/phase-6/fixtures/`. The
/// provisional OpenAPI v1.2.5 guesses are still tolerated, but the captured
/// shapes are asserted exactly. What these tests pin:
///   - queue id lives under `MediaContainer.DownloadQueue[0].id`
///   - add answers `AddedQueueItems[{key, id}]`; item ids are monotonic
///   - items nest under `DownloadQueueItem` with `key`/`queueId`/`status`/
///     `error`/`DecisionResult`/`TranscodeSession`
///   - a Mac-like identity → `status:"error"`, `error:"decisionError"`,
///     `generalDecisionCode:2004` ("Could not construct decision request")
///   - a whitelisted platform → full decision trio + a live TranscodeSession
///     (av1→h264 / opus→aac / mkv→mp4, `context:"static"`)
///   - DELETE answers 204 (empty body — never a decode failure)
///   - media answers 404 (not 503) while the item is still processing
///   - the bearer rides in `X-Plex-Token` headers only, never a URL
final class PlexDownloadQueueTests: XCTestCase {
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

    // MARK: - Captured fixtures (docs/phase-6/fixtures, PMS 1.43.6.11212)

    /// Repo root from this test file's location (the same idiom
    /// `CompatibleQueueTests` uses to read published fixtures).
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    /// Reads a published capture. A missing/corrupt fixture fails the test —
    /// these files are the regression guard for the model tightening.
    private func capturedFixture(_ name: String) throws -> Data {
        let url = repoRoot.appendingPathComponent("docs/phase-6/fixtures/\(name)")
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("captured fixture missing: \(url.path)")
            throw PlexAPIError.transport("fixture \(name) missing")
        }
        return try Data(contentsOf: url)
    }

    private func lastRequest() throws -> URLRequest {
        try XCTUnwrap(StubURLProtocol.box.requests.last)
    }

    private func components(of request: URLRequest) throws -> URLComponents {
        try XCTUnwrap(URLComponents(url: request.url ?? URL(string: "https://localhost")!,
                                    resolvingAgainstBaseURL: false))
    }

    // MARK: - Get/create queue (queue id under DownloadQueue[0])

    func testQueueIDComesFromDownloadQueueArray() async throws {
        // The captured create shape nests the queue id under
        // `DownloadQueue[0].id` — not under `id`/`ID`.
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-create.json"))
        let queueID = try await makeClient().downloadQueue(clientIdentifier: identity.clientIdentifier)
        XCTAssertEqual(queueID, "1", "the queue id resolves from DownloadQueue[0].id")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue")
        XCTAssertNil(try components(of: request).queryItems, "no query — queue scoping rides in headers")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "test-client-id")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
        XCTAssertFalse(request.url!.absoluteString.contains(secretToken), "token never in the URL")
    }

    func testQueueIDToleratesProvisionalIDKeys() async throws {
        // The pre-capture guesses (`ID`, lowercase `id`) still resolve.
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"ID":"77"}}"#.utf8))
        let queueID = try await makeClient().downloadQueue(clientIdentifier: "cid")
        XCTAssertEqual(queueID, "77")
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"id":78}}"#.utf8))
        let numeric = try await makeClient().downloadQueue(clientIdentifier: "cid")
        XCTAssertEqual(numeric, "78", "numeric id under the lowercase key still resolves")
    }

    func testQueueIDMissingIsDecodingError() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{}}"#.utf8))
        do {
            _ = try await makeClient().downloadQueue(clientIdentifier: "cid")
            XCTFail("expected a decoding error when no queue id is present")
        } catch let error as PlexAPIError {
            guard case .decoding = error else { return XCTFail("expected .decoding, got \(error)") }
        }
    }

    // MARK: - Add items (AddedQueueItems, monotonic ids)

    func testAddItemsShapeAndRepeatedKeysQuery() async throws {
        // The captured add answers `AddedQueueItems[{key, id}]`.
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-add.json"))
        let added = try await makeClient().addDownloadQueueItems(
            queueID: "1", keys: ["/library/metadata/1142"])
        XCTAssertEqual(added.count, 1, "the captured add answers AddedQueueItems[{key,id}]")
        let item = try XCTUnwrap(added.first)
        XCTAssertEqual(item.id, "2", "the server handed out monotonic item id 2")
        XCTAssertEqual(item.libraryKey, "/library/metadata/1142")
        XCTAssertEqual(item.ratingKey, "1142", "ratingKey derives from the library key")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue/1/add")
        let query = try components(of: request).queryItems?.map { "\($0.name)=\($0.value ?? "")" }
        XCTAssertEqual(query, ["keys=/library/metadata/1142"], "keys repeat, one per item")
        XCTAssertFalse(request.url!.absoluteString.contains(secretToken))
    }

    func testItemIDsAreMonotonicAcrossCapturedSequence() async throws {
        // create → queue 1; add → item 2; items → item 3. The server never
        // reuses an item id after a delete, so the captured sequence strictly
        // increases — this pins the monotonic guarantee the engine relies on.
        let create = try PlexJSON.decode(PlexDownloadQueueResponse.self,
                                         from: try capturedFixture("download-queue-create.json"))
        XCTAssertEqual(create.container.resolvedQueueID, "1")

        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-add.json"))
        let added = try await makeClient().addDownloadQueueItems(queueID: "1",
                                                                 keys: ["/library/metadata/1142"])
        let addedID = try XCTUnwrap(added.first).id
        XCTAssertEqual(addedID, "2")

        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-items-processing.json"))
        let listed = try await makeClient().downloadQueueItems(queueID: "1")
        let listedID = try XCTUnwrap(listed.first).id
        XCTAssertEqual(listedID, "3")
        XCTAssertGreaterThan(Int(listedID) ?? 0, Int(addedID) ?? 0,
                             "item ids increase; the server never reuses one")
    }

    // MARK: - Item decoding (captured error + processing shapes)

    func testMacIdentityItemIsDecisionError() async throws {
        // A Mac-like X-Plex-Platform hits the decision whitelist: the item
        // lands at status "error", error "decisionError", and the decision
        // carries only generalDecisionCode 2004.
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-items-error.json"))
        let items = try await makeClient().downloadQueueItems(queueID: "1")
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.id, "2")
        XCTAssertEqual(item.status, .error)
        XCTAssertTrue(item.status.isTerminal)
        XCTAssertFalse(item.status.isInProgress)
        XCTAssertEqual(item.errorCategory, "decisionError", "the captured error category")
        XCTAssertEqual(item.libraryKey, "/library/metadata/1142")
        XCTAssertEqual(item.queueID, "1")
        XCTAssertEqual(item.ratingKey, "1142")
        XCTAssertEqual(item.decision?.generalDecisionCode, 2004)
        XCTAssertEqual(item.decision?.generalDecisionText, "Could not construct decision request")
        XCTAssertNil(item.decision?.directPlayDecisionCode,
                     "a decision error carries no direct-play/transcode codes")
        XCTAssertNil(item.transcodeSession, "a decision-error item never gets a transcode session")
        XCTAssertEqual(item.errorText, "Could not construct decision request",
                       "the decision's general text is the user-facing error")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue/1/items")
    }

    func testWhitelistedPlatformItemTranscodes() async throws {
        // A whitelisted platform (Windows in the capture) gets a successful
        // decision and a live TranscodeSession: av1→h264 / opus→aac /
        // mkv→mp4 under context "static".
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-items-processing.json"))
        let items = try await makeClient().downloadQueueItems(queueID: "1")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.id, "3")
        XCTAssertEqual(item.status, .processing)
        XCTAssertFalse(item.status.isTerminal)
        XCTAssertTrue(item.status.isInProgress)
        XCTAssertEqual(item.queueID, "1")
        XCTAssertEqual(item.libraryKey, "/library/metadata/1142")
        XCTAssertEqual(item.ratingKey, "1142")

        // The full decision trio.
        XCTAssertEqual(item.decision?.generalDecisionCode, 1001)
        XCTAssertEqual(item.decision?.generalDecisionText, "Direct play not available; Conversion OK.")
        XCTAssertEqual(item.decision?.directPlayDecisionCode, 3000)
        XCTAssertEqual(item.decision?.directPlayDecisionText,
                       "App cannot direct play this item. No direct play video profile exists for protocol http, with container mkv, and video codec av1.")
        XCTAssertEqual(item.decision?.transcodeDecisionCode, 1001)
        XCTAssertEqual(item.decision?.transcodeDecisionText, "Direct play not available; Conversion OK.")

        // The live transcode session — engine-facing conveniences forward.
        let session = try XCTUnwrap(item.transcodeSession)
        XCTAssertEqual(item.transcodeProgress, session.progress, "progress forwards from the session")
        XCTAssertNotNil(item.transcodeProgress)
        XCTAssertEqual(item.transcodeSize, 150_994_992)
        XCTAssertEqual(item.transcodeSpeed, session.speed)
        XCTAssertFalse(item.transcodeComplete)
        // Codec mapping + offline context.
        XCTAssertEqual(session.container, "mp4")
        XCTAssertEqual(session.videoCodec, "h264")
        XCTAssertEqual(session.audioCodec, "aac")
        XCTAssertEqual(session.sourceVideoCodec, "av1")
        XCTAssertEqual(session.sourceAudioCodec, "opus")
        XCTAssertEqual(session.context, "static", "the offline download context")
        XCTAssertEqual(session.videoDecision, "transcode")
        XCTAssertEqual(session.audioDecision, "transcode")
        XCTAssertFalse(session.error)
        XCTAssertFalse(session.throttled)
        XCTAssertFalse(session.offlineTranscode)
        XCTAssertEqual(session.duration, 2_573_627)
        XCTAssertEqual(session.remaining, 428)
        XCTAssertEqual(item.errorText, "Direct play not available; Conversion OK.")
    }

    func testSingleItemEndpoint() async throws {
        // The single-item endpoint answers the same DownloadQueueItem shape.
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-items-error.json"))
        let item = try await makeClient().downloadQueueItem(queueID: "1", itemID: "2")
        XCTAssertEqual(item.id, "2")
        XCTAssertEqual(item.status, .error)
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue/1/items/2")
    }

    // MARK: - Tolerance (provisional shapes still decode)

    func testUnknownStatusIsToleratedAsInProgress() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"DownloadQueueItem":[{"id":"9","status":"queued"}]}}"#.utf8))
        let item = try await makeClient().downloadQueueItem(queueID: "1", itemID: "9")
        XCTAssertEqual(item.status, .unknown(raw: "queued"), "unknown values decode, never fail")
        XCTAssertTrue(item.status.isInProgress, "unknown counts as still-working — keep polling")
        XCTAssertFalse(item.status.isTerminal)
        // Case/whitespace tolerance on the known values, incl. the new `.done`.
        XCTAssertEqual(PlexDownloadQueueStatus.parse(" Processing "), .processing)
        XCTAssertEqual(PlexDownloadQueueStatus.parse("DONE"), .done)
        XCTAssertEqual(PlexDownloadQueueStatus.parse("available"), .available)
        XCTAssertTrue(PlexDownloadQueueStatus.parse("done").isTerminal, "done is a final success state")
    }

    func testSparseItemNeverThrows() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"DownloadQueueItem":[{}]}}"#.utf8))
        let item = try await makeClient().downloadQueueItem(queueID: "1", itemID: "1")
        XCTAssertEqual(item.id, "")
        XCTAssertEqual(item.status, .unknown(raw: ""), "missing status stays unknown, not an error")
        XCTAssertNil(item.errorText)
        XCTAssertNil(item.transcodeProgress)
        XCTAssertFalse(item.transcodeComplete)
        XCTAssertNil(item.libraryKey)
        XCTAssertNil(item.queueID)
    }

    func testProvisionalMetadataListStillDecodes() async throws {
        // The pre-capture `Metadata` listing and lowercase `transcodeSession`
        // guesses are still tolerated alongside the captured keys.
        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"Metadata":[{"id":"11","status":"available"}]}}"#.utf8))
        let items = try await makeClient().downloadQueueItems(queueID: "1")
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.id, "11")
        XCTAssertEqual(items.first?.status, .available)

        StubURLProtocol.box.defaultResponse = (200, Data(#"{"MediaContainer":{"DownloadQueueItem":[{"id":"19","status":"processing","transcodeSession":{"size":"500","progress":1.0,"complete":true}}]}}"#.utf8))
        let legacy = try await makeClient().downloadQueueItem(queueID: "1", itemID: "19")
        XCTAssertEqual(legacy.transcodeSize, 500, "numeric strings decode for byte sizes")
        XCTAssertEqual(legacy.transcodeProgress, 1.0)
        XCTAssertTrue(legacy.transcodeComplete, "the lowercase transcodeSession still decodes")
    }

    // MARK: - Delete (204 empty body) / restart

    func testDeleteItemAccepts204EmptyBody() async throws {
        // The captured DELETE answers 204 with an empty body — the client
        // must not try to decode it (no crash, no decode error). Contract
        // pin: this behavior predates the Step 16 tightening; the test locks
        // the captured shape rather than discriminating the new decoders.
        StubURLProtocol.box.defaultResponse = (204, Data())
        try await makeClient().deleteDownloadQueueItem(queueID: "1", itemID: "2")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue/1/items/2")
        XCTAssertFalse(request.url!.absoluteString.contains(secretToken))
    }

    func testRestartItem() async throws {
        StubURLProtocol.box.defaultResponse = (200, Data())
        try await makeClient().restartDownloadQueueItem(queueID: "1", itemID: "2")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(try components(of: request).path, "/downloadQueue/1/items/2/restart")
    }

    // MARK: - Media request: header-only pair + 404-while-processing

    func testMediaRequestBuilderIsHeaderOnly() {
        let (url, headers) = makeClient().downloadQueueMediaRequest(queueID: "1", itemID: "2")
        XCTAssertEqual(url.path, "/downloadQueue/1/items/2/media")
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                     "the media URL never carries a query")
        XCTAssertFalse(url.absoluteString.contains(secretToken), "token never in the URL")
        XCTAssertEqual(headers["X-Plex-Token"], secretToken)
        XCTAssertEqual(headers["Accept"], "*/*")
        XCTAssertEqual(headers["X-Plex-Client-Identifier"], "test-client-id")
    }

    func testMediaWhileProcessingIs404BackpressureNotHTTPErrors() async throws {
        // Observed on PMS 1.43.6: while the item is still processing the media
        // endpoint answers 404 — NOT the 503 + Retry-After the OpenAPI sketch
        // guessed, and NOT a thrown HTTP error. "Not ready": keep polling.
        StubURLProtocol.box.defaultResponse = (404, Data("gone".utf8))
        let attempt = try await makeClient().downloadQueueMediaAttempt(queueID: "1", itemID: "2")
        guard case .backpressure(let retryAfter) = attempt else {
            return XCTFail("expected backpressure for 404-while-processing, got \(attempt)")
        }
        XCTAssertNil(retryAfter, "a 404 carries no Retry-After hint — the status cadence applies")
        let request = try lastRequest()
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), nil, "no range probe unless asked")
    }

    func testMedia503SurfacesRetryAfter() async throws {
        // The provisional 503 + Retry-After shape is still honored when a
        // server emits it (tolerance; not observed on PMS 1.43.6).
        StubURLProtocol.box.defaultResponse = (503, Data())
        StubURLProtocol.box.defaultHeaders = ["Retry-After": "30"]
        let attempt = try await makeClient().downloadQueueMediaAttempt(queueID: "1", itemID: "2",
                                                                       rangeHeader: "bytes=0-0")
        guard case .backpressure(let retryAfter) = attempt else {
            return XCTFail("expected backpressure, got \(attempt)")
        }
        XCTAssertEqual(retryAfter, 30)
        let request = try lastRequest()
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-0")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken)
    }

    func testMediaReadyReturnsBytes() async throws {
        // The ready-state shape was never observed this pass (the bounded
        // capture never finished the transcode); 2xx still returns bytes.
        // Contract pin on the provisional shape — not a discriminator of the
        // Step 16 changes (which targeted 404-during-processing).
        let body = Data("file-bytes".utf8)
        StubURLProtocol.box.defaultResponse = (200, body)
        let attempt = try await makeClient().downloadQueueMediaAttempt(queueID: "1", itemID: "2")
        guard case .ready(let data) = attempt else {
            return XCTFail("expected ready, got \(attempt)")
        }
        XCTAssertEqual(data, body)
    }

    func testMediaAttemptMapsAuthAndHTTPErrors() async throws {
        // 401 → tokenExpired; a generic non-2xx (403) → the redacted HTTP
        // error. (404 is now backpressure, so it is not used here.)
        StubURLProtocol.box.defaultResponse = (403, Data("forbidden".utf8))
        do {
            _ = try await makeClient().downloadQueueMediaAttempt(queueID: "1", itemID: "2")
            XCTFail("expected an HTTP error for 403")
        } catch let error as PlexAPIError {
            guard case .http(let status, _) = error else { return XCTFail("expected .http, got \(error)") }
            XCTAssertEqual(status, 403)
        }
        StubURLProtocol.box.defaultResponse = (401, Data())
        do {
            _ = try await makeClient().downloadQueueMediaAttempt(queueID: "1", itemID: "2")
            XCTFail("expected tokenExpired for 401")
        } catch let error as PlexAPIError {
            guard error == .tokenExpired else { return XCTFail("expected .tokenExpired, got \(error)") }
        }
    }

    // MARK: - Retry-After parser

    func testRetryAfterParser() {
        XCTAssertEqual(PlexRetryAfter.seconds(from: "30"), 30)
        XCTAssertEqual(PlexRetryAfter.seconds(from: " 30 "), 30, "whitespace tolerated")
        XCTAssertEqual(PlexRetryAfter.seconds(from: "0"), 0)
        XCTAssertNil(PlexRetryAfter.seconds(from: ""))
        XCTAssertNil(PlexRetryAfter.seconds(from: nil))
        XCTAssertNil(PlexRetryAfter.seconds(from: "abc"), "non-numeric falls back to nil")
        XCTAssertNil(PlexRetryAfter.seconds(from: "-5"), "negative is malformed")
        // HTTP-date form is not supported — nil keeps the caller on its
        // default poll delay rather than guessing.
        XCTAssertNil(PlexRetryAfter.seconds(from: "Wed, 21 Oct 2015 07:28:00 GMT"))
    }

    // MARK: - Token hygiene across the whole surface

    func testNoTokenInAnyRequestURL() async throws {
        let client = makeClient()
        // Each call gets the fixture it needs to succeed; the point is the
        // URL/header discipline, not the body.
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-create.json"))
        _ = try await client.downloadQueue(clientIdentifier: "cid")
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-add.json"))
        _ = try await client.addDownloadQueueItems(queueID: "1", keys: ["/library/metadata/1142"])
        StubURLProtocol.box.defaultResponse = (200, try capturedFixture("download-queue-items-error.json"))
        _ = try await client.downloadQueueItems(queueID: "1")
        _ = try await client.downloadQueueItem(queueID: "1", itemID: "2")
        // delete/restart discard the body, so any 200 works.
        try await client.deleteDownloadQueueItem(queueID: "1", itemID: "2")
        try await client.restartDownloadQueueItem(queueID: "1", itemID: "2")
        let requests = StubURLProtocol.box.requests
        XCTAssertGreaterThan(requests.count, 5)
        for request in requests {
            XCTAssertFalse(request.url!.absoluteString.contains(secretToken),
                           "token leaked into \(request.url!.absoluteString)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), secretToken,
                           "every request carries the bearer in the header")
        }
    }
}
