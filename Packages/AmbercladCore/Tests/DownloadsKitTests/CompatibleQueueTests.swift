import XCTest
import PlexKit
@testable import DownloadsKit

// MARK: - Scripted /downloadQueue client (Phase 6 Step 11)

/// Queue-client test double. Item ids are handed out in order (`item-1`,
/// `item-2`, …) so tests can pre-script states against the id the first
/// `addItem` will return. Scripts are consumed one entry per call; an
/// exhausted (or unscripted) item either throws `gone` (itemState) or falls
/// back to `.backpressure` (mediaRequest) — matching the server behaviours
/// the engine's cycle already handles.
final class ScriptedQueueClient: DownloadQueueClient, @unchecked Sendable {
    private let lock = NSLock()
    private var ensureQueueCalls = 0
    private var addedItems: [(queueID: String, ratingKey: String)] = []
    private var deletedItems: [(queueID: String, itemID: String)] = []
    private var restartedItems: [(queueID: String, itemID: String)] = []
    private var itemStateScripts: [String: [CompatibleQueueItemState]] = [:]
    private var stickyItemStates: [String: CompatibleQueueItemState] = [:]
    private var mediaScripts: [String: [CompatibleMediaRequest]] = [:]
    private var itemStateFailures: Set<String> = []
    private var itemStateCalls = 0
    private var itemCounter = 0

    /// States returned in order for `itemID`; when exhausted the call throws
    /// `gone` (the server dropped the item).
    func scriptItemStates(_ itemID: String, _ states: [CompatibleQueueItemState]) {
        lock.lock(); itemStateScripts[itemID] = states; lock.unlock()
    }

    /// One state returned forever for `itemID` (never exhausted).
    func stickyItemState(_ itemID: String, _ state: CompatibleQueueItemState) {
        lock.lock(); stickyItemStates[itemID] = state; lock.unlock()
    }

    /// Media outcomes in order for `itemID`; when exhausted the call returns
    /// `.backpressure(nil)` (still transcoding, no hint).
    func scriptMedia(_ itemID: String, _ outcomes: [CompatibleMediaRequest]) {
        lock.lock(); mediaScripts[itemID] = outcomes; lock.unlock()
    }

    /// `itemState` throws for `itemID` (models a gone/dropped item).
    func failItemState(_ itemID: String) {
        lock.lock(); itemStateFailures.insert(itemID); lock.unlock()
    }

    // Every protocol method below is a thin async wrapper over a synchronous
    // helper, keeping the NSLock calls out of async lexical contexts (the
    // ScriptedDownloadTransport idiom).

    func ensureQueue() async throws -> String {
        takeEnsureQueue()
    }

    private func takeEnsureQueue() -> String {
        lock.lock(); defer { lock.unlock() }
        ensureQueueCalls += 1
        return "queue-1"
    }

    func addItem(queueID: String, ratingKey: String) async throws -> String {
        takeAddItem(queueID: queueID, ratingKey: ratingKey)
    }

    private func takeAddItem(queueID: String, ratingKey: String) -> String {
        lock.lock(); defer { lock.unlock() }
        itemCounter += 1
        let id = "item-\(itemCounter)"
        addedItems.append((queueID, ratingKey))
        return id
    }

    func itemState(queueID: String, itemID: String) async throws -> CompatibleQueueItemState {
        try takeItemState(itemID: itemID)
    }

    private func takeItemState(itemID: String) throws -> CompatibleQueueItemState {
        lock.lock()
        itemStateCalls += 1
        if itemStateFailures.contains(itemID) {
            lock.unlock()
            throw QueueTestError.gone
        }
        if let sticky = stickyItemStates[itemID] {
            lock.unlock()
            return sticky
        }
        guard var script = itemStateScripts[itemID], !script.isEmpty else {
            lock.unlock()
            throw QueueTestError.gone
        }
        let state = script.removeFirst()
        itemStateScripts[itemID] = script
        lock.unlock()
        return state
    }

    func deleteItem(queueID: String, itemID: String) async throws {
        takeDelete(queueID: queueID, itemID: itemID)
    }

    private func takeDelete(queueID: String, itemID: String) {
        lock.lock(); deletedItems.append((queueID, itemID)); lock.unlock()
    }

    func restartItem(queueID: String, itemID: String) async throws {
        takeRestart(queueID: queueID, itemID: itemID)
    }

    private func takeRestart(queueID: String, itemID: String) {
        lock.lock(); restartedItems.append((queueID, itemID)); lock.unlock()
    }

    func mediaRequest(queueID: String, itemID: String) async throws -> CompatibleMediaRequest {
        takeMedia(itemID: itemID)
    }

    private func takeMedia(itemID: String) -> CompatibleMediaRequest {
        lock.lock()
        guard var script = mediaScripts[itemID], !script.isEmpty else {
            lock.unlock()
            return .backpressure(retryAfterSeconds: nil) // still transcoding
        }
        let outcome = script.removeFirst()
        mediaScripts[itemID] = script
        lock.unlock()
        return outcome
    }

    // MARK: - Inspection

    func ensureQueueCallCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return ensureQueueCalls
    }
    func addedRatingKeys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return addedItems.map(\.ratingKey)
    }
    func deletedItemIDs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return deletedItems.map(\.itemID)
    }
    func restartedItemIDs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return restartedItems.map(\.itemID)
    }
    func itemStateCallCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return itemStateCalls
    }
}

enum QueueTestError: Error { case gone }

/// Test clock. The engine's `sleep` is a no-op (the existing engine-test
/// idiom), so a scheduled re-pump fires immediately but the row's
/// `queuePollAfter` gate blocks it until the test advances the clock — each
/// `advanceAndPump` then drives exactly one poll cycle, deterministically.
final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1_000

    var current: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return time
    }
    func advance(_ seconds: TimeInterval) {
        lock.lock(); time += seconds; lock.unlock()
    }
}

// MARK: - Tests

/// Phase 6 Step 11: the Compatible-variant queue lifecycle against a scripted
/// queue client — full processing → ready → fetch path, 503 Retry-After,
/// terminal server statuses, gone-item re-add, pause/resume, cancel → DELETE,
/// retry → restart, queue-id persistence, and the DV Profile 5 block.
final class CompatibleQueueTests: XCTestCase {
    private let scope = DownloadScope(serverID: "server-1", userID: "user-1")
    private let rootURL = URL(fileURLWithPath: "/AmbercladTestRoot")
    private let testTotal: Int64 = 10_000

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DownloadsKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func data(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw DownloadError.storeFailure("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    private func movie() throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/item-interstellar.json"))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    /// Inline DV Profile 5 item (no fixture carries one): the video stream
    /// signals `DOVIProfile: 5`, which Plex cannot transcode.
    private func dvProfile5Item() throws -> PlexMetadata {
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"9001","type":"movie","title":"DV Five","Media":[{"container":"mkv","Stream":[{"streamType":1,"DOVIProfile":5,"DOVIRPUPresent":true}]}]}]}}"#
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    private func payload(_ count: Int, byte: UInt8) -> Data {
        Data(repeating: byte, count: count)
    }

    // MARK: - Engine construction

    private func makeEngine(store: any DownloadsStore,
                            transport: ScriptedDownloadTransport,
                            fs: FakeFileSystem,
                            clock: ClockBox) -> DownloadEngine {
        let root = rootURL
        let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource = { _ in
            // Compatible rows never hit the part resolver; fail loudly if one
            // ever does (the cycle must use the media request's URL instead).
            throw DownloadError.storeFailure("compatible row used the part resolver")
        }
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
        return DownloadEngine(store: store, transport: transport, fileSystem: fs,
                              rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                              now: { clock.current },
                              sleep: { _ in },
                              preferences: DownloadPreferences())
    }

    /// Advances the clock and pumps once — exactly one poll cycle for the
    /// due row (the gate blocks anything else).
    private func advanceAndPump(engine: DownloadEngine, clock: ClockBox, by seconds: TimeInterval) async {
        clock.advance(seconds)
        await engine.pump()
    }

    private func partURL(for record: DownloadRecord) -> URL {
        DownloadPaths.resolve(rootURL, relativePath: record.tempRelativePath!)
    }
    private func finalURL(for record: DownloadRecord) -> URL {
        DownloadPaths.resolve(rootURL, relativePath: record.relativePath!)
    }

    // MARK: - Async settling helpers

    private func waitForRecord(_ id: String, status: DownloadStatus,
                               store: any DownloadsStore) async -> DownloadRecord? {
        for _ in 0..<600 {
            if let record = try? await store.record(id: id, scope: scope), record.status == status {
                return record
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return try? await store.record(id: id, scope: scope)
    }

    private func readyMedia(url: URL) -> CompatibleMediaRequest {
        .ready(url: url, headers: ["X-Plex-Token-Probe": "header-only"], expectedSize: nil)
    }

    // MARK: - Full lifecycle

    func testCompatibleProcessingThenAvailableThenFetchCompletes() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        // Cycle 1: processing + backpressure (no hint → processing cadence).
        client.scriptItemStates("item-1", [
            CompatibleQueueItemState(itemID: "item-1", status: .processing, progress: 0.4),
            CompatibleQueueItemState(itemID: "item-1", status: .available, size: testTotal,
                                     container: "mp4"),
        ])
        client.scriptMedia("item-1", [.backpressure(retryAfterSeconds: nil),
                                      readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!)])
        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueueCompatible(item: movie())
        // Cycle 1 finished inline: the row waits on the processing cadence.
        let afterFirst = try? await store.record(id: record.id, scope: scope)
        XCTAssertEqual(afterFirst?.status, .queued)
        XCTAssertEqual(afterFirst?.queueStatus, "processing")
        XCTAssertEqual(afterFirst?.queuePollAfter, Int(clock.current + CompatibleQueuePolicy.pollIntervalProcessing))

        // Cycle 2: available + ready → the byte fetch runs.
        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed, "the compatible download should complete")

        // The row is compatible and never labelled original.
        XCTAssertEqual(completed?.variant, .compatible)
        XCTAssertEqual(completed?.profileLabel, "Compatible (transcoded)")
        XCTAssertNotEqual(completed?.profileLabel, "Original")
        // Queue coordinates persisted on the row.
        XCTAssertEqual(completed?.queueItemID, "item-1")
        XCTAssertEqual(completed?.queueStatus, "available")
        XCTAssertEqual(completed?.partSize, testTotal, "the transcode size becomes the expected total")
        XCTAssertEqual(completed?.container, "mp4", "the transcode output container replaces the source container")
        XCTAssertTrue(finalURL(for: try XCTUnwrap(completed)).path.hasSuffix(".mp4"),
                      "the final filename uses the transcode output container")
        // Integrity through the shared machinery.
        XCTAssertEqual(completed?.byteCount, testTotal)
        XCTAssertEqual(completed?.sha256, DownloadIntegrity.sha256Hex(of: body))
        XCTAssertEqual(completed?.availability, .ok)
        let finished = finalURL(for: try XCTUnwrap(completed))
        XCTAssertTrue(fs.exists(at: finished))
        XCTAssertEqual(fs.content(at: finished), body)
        XCTAssertFalse(fs.exists(at: partURL(for: try XCTUnwrap(completed))))
        // The queue was ensured exactly once and the item added once.
        XCTAssertEqual(client.ensureQueueCallCount(), 1)
        XCTAssertEqual(client.addedRatingKeys(), [try movie().ratingKey])
    }

    // MARK: - 503 Retry-After

    func testBackpressureHonorsRetryAfterHint() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))
        // First probe: 503 with a 30 s hint; the second reports ready.
        client.scriptMedia("item-1", [.backpressure(retryAfterSeconds: 30),
                                      readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!)])
        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueueCompatible(item: movie())
        // The 30 s hint gates the next poll — not the 5 s processing cadence.
        let afterFirst = try? await store.record(id: record.id, scope: scope)
        XCTAssertEqual(afterFirst?.queuePollAfter, Int(clock.current) + 30,
                       "the server's Retry-After hint must be honored")

        await advanceAndPump(engine: engine, clock: clock, by: 30)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertNil(completed?.failureKind, "backpressure is not a failure")
    }

    func testRetryAfterHintIsClamped() async throws {
        // A 10 000 s hint must not stall the row: the policy caps at 300 s.
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))
        client.scriptMedia("item-1", [.backpressure(retryAfterSeconds: 10_000)])

        let record = try await engine.enqueueCompatible(item: movie())
        let afterFirst = try? await store.record(id: record.id, scope: scope)
        XCTAssertEqual(afterFirst?.queuePollAfter, Int(clock.current) + Int(CompatibleQueuePolicy.maxRetryAfter))
        XCTAssertEqual(afterFirst?.status, .queued, "a long hint keeps the row queued, not failed")
    }

    // MARK: - Terminal queue statuses

    func testServerErrorFailsRowWithServerText() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.scriptItemStates("item-1", [
            CompatibleQueueItemState(itemID: "item-1", status: .error,
                                     errorText: "Transcode failed: codec not supported"),
        ])

        let record = try await engine.enqueueCompatible(item: movie())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertNotNil(failed)
        XCTAssertEqual(failed?.failureKind, .serverError)
        XCTAssertEqual(failed?.errorMessage, "Transcode failed: codec not supported",
                       "the server's error text surfaces to the user")
        XCTAssertEqual(failed?.serverErrorText, "Transcode failed: codec not supported")
        XCTAssertNil(failed?.nextAttemptAt, "queue failures are manual-retry only")
    }

    func testExpiredItemMapsToRestricted() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.scriptItemStates("item-1", [
            CompatibleQueueItemState(itemID: "item-1", status: .expired,
                                     errorText: "Queue item expired"),
        ])

        let record = try await engine.enqueueCompatible(item: movie())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertNotNil(failed)
        XCTAssertEqual(failed?.failureKind, .restricted)
        XCTAssertEqual(failed?.serverErrorText, "Queue item expired")
    }

    // MARK: - Gone item re-add

    func testGoneItemIsReAddedOnceAndRecovers() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        // The server drops the first item; the re-add yields item-2.
        client.failItemState("item-1")
        client.scriptItemStates("item-2", [
            CompatibleQueueItemState(itemID: "item-2", status: .available, size: testTotal),
        ])
        client.scriptMedia("item-2", [
            readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!),
        ])
        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueueCompatible(item: movie())
        // Cycle 1 finished inline: the item was re-added and tracked.
        XCTAssertEqual(client.addedRatingKeys().count, 2, "the item was added twice")
        let afterFirst = try? await store.record(id: record.id, scope: scope)
        XCTAssertEqual(afterFirst?.queueItemID, "item-2", "the row tracks the re-added item")
        XCTAssertEqual(afterFirst?.queueStatus, "waiting")

        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.minPollInterval)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed, "the re-added item should recover and complete")
    }

    // MARK: - Pause / resume

    func testPauseStopsPollingAndResumeCompletes() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))
        client.scriptMedia("item-1", [.backpressure(retryAfterSeconds: nil),
                                      .backpressure(retryAfterSeconds: nil),
                                      readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!)])
        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueueCompatible(item: movie())
        let associated = try? await store.record(id: record.id, scope: scope)
        XCTAssertNotNil(associated?.queueItemID, "the item was associated before the pause")

        try await engine.pause(id: record.id)
        let paused = await waitForRecord(record.id, status: .paused, store: store)
        XCTAssertNotNil(paused, "pause on a queued compatible row pauses it")
        // Polling stops: no further polls or re-adds after the pause settles.
        let pollsAtPause = client.itemStateCallCount()
        let addsAtPause = client.addedRatingKeys().count
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(client.itemStateCallCount(), pollsAtPause,
                       "a paused row must not keep polling the queue")
        XCTAssertEqual(client.addedRatingKeys().count, addsAtPause)
        let stillPaused = try? await store.record(id: record.id, scope: scope)
        XCTAssertEqual(stillPaused?.status, .paused)

        // Resume re-queues; the two remaining cycles finish the download.
        try await engine.resume(id: record.id)
        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed, "resume re-polls and the fetch completes")
    }

    // MARK: - Cancel → DELETE, retry → restart

    func testCancelDeletesTheQueueItem() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))

        let record = try await engine.enqueueCompatible(item: movie())
        let associated = try? await store.record(id: record.id, scope: scope)
        XCTAssertNotNil(associated?.queueItemID)

        try await engine.cancel(id: record.id)
        // The cancel awaited the DELETE inline — assert synchronously.
        XCTAssertEqual(client.deletedItemIDs(), ["item-1"],
                       "cancel must tell the server's queue to drop the item")
        let gone = try? await store.record(id: record.id, scope: scope)
        XCTAssertNil(gone, "cancel removes the row")
    }

    func testRetryRestartsTheQueueItemAndRecovers() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.scriptItemStates("item-1", [
            CompatibleQueueItemState(itemID: "item-1", status: .error,
                                     errorText: "Transcode failed"),
            CompatibleQueueItemState(itemID: "item-1", status: .available, size: testTotal),
        ])
        client.scriptMedia("item-1", [
            readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!),
        ])
        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueueCompatible(item: movie())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertNotNil(failed)

        // Retry restarts the item server-side, then the pump re-polls.
        try await engine.retry(id: record.id)
        XCTAssertEqual(client.restartedItemIDs(), ["item-1"],
                       "retry must ask the server to restart the item")
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed, "after the restart the item recovers and completes")
    }

    // MARK: - Queue-id persistence

    func testQueueIDIsPersistedPerScope() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))

        let record = try await engine.enqueueCompatible(item: movie())
        // Cycle 1 ran inline: the scope's queue id is persisted.
        let persisted = try? await store.queueState(scope: scope)
        XCTAssertEqual(persisted?.queueID, "queue-1")
        XCTAssertEqual(client.ensureQueueCallCount(), 1)
        let row = try? await store.record(id: record.id, scope: scope)
        XCTAssertNotNil(row)

        // Later cycles reuse the persisted id — ensureQueue stays at one call.
        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        XCTAssertEqual(client.ensureQueueCallCount(), 1)
    }

    // MARK: - DV Profile 5 block

    func testDolbyVisionProfile5IsBlockedBeforeAnyRequest() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        let dvItem = try dvProfile5Item()
        do {
            _ = try await engine.enqueueCompatible(item: dvItem)
            XCTFail("DV Profile 5 must be rejected before any queue request")
        } catch let error as DownloadError {
            guard case .queueFailure = error else {
                XCTFail("expected queueFailure, got \(error)")
                return
            }
        }
        XCTAssertEqual(client.ensureQueueCallCount(), 0, "no queue request may be issued")
        XCTAssertEqual(client.addedRatingKeys(), [], "no item may be added")
        // Nothing landed in the store either.
        let rows = try await store.records(scope: scope)
        XCTAssertEqual(rows.count, 0)
    }

    func testProfile8ItemIsNotBlocked() async throws {
        // Profile 8.1/8.4 transcoding is allowed; only Profile 5 is blocked.
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"9002","type":"movie","title":"DV Seven","Media":[{"container":"mkv","Stream":[{"streamType":1,"DOVIProfile":7}]}]}]}}"#
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8))
        let item = try XCTUnwrap(response.container.metadata?.first)
        XCTAssertFalse(CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(item))

        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))
        let record = try await engine.enqueueCompatible(item: item)
        let queued = try? await store.record(id: record.id, scope: scope)
        XCTAssertNotNil(queued, "a non-P5 DV item enqueues normally")
        XCTAssertEqual(queued?.variant, .compatible)
    }

    // MARK: - Remediation regressions

    func testPauseResumeDuringSuspendedQueueFailureStartsFreshCycle() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = GatedMediaQueueClient()
        client.base.stickyItemState("item-1",
                                    CompatibleQueueItemState(itemID: "item-1", status: .processing))
        client.base.scriptMedia("item-1", [.backpressure(retryAfterSeconds: nil)])
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        let item = try movie()
        let enqueueTask = Task { _ = try? await engine.enqueueCompatible(item: item) }
        var record: DownloadRecord?
        for _ in 0..<600 {
            let rows = (try? await store.records(scope: scope)) ?? []
            if let row = rows.first(where: { $0.ratingKey == item.ratingKey }) {
                record = row
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let queued = try XCTUnwrap(record)
        for _ in 0..<600 where client.mediaCallCount() < 1 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(client.mediaCallCount(), 1, "the first media request is suspended")

        // Pause and resume both land while the old queue call is suspended.
        // The resumed row must not inherit the old call's error.
        try await engine.pause(id: queued.id)
        try await engine.resume(id: queued.id)
        client.fail(TransferError.transport("stale queue failure"))
        _ = await enqueueTask.value

        // The superseded cycle releases its claim and re-pumps the resumed row;
        // the fresh cycle gets the scripted backpressure response.
        for _ in 0..<600 where client.mediaCallCount() < 2 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let after = try? await store.record(id: queued.id, scope: scope)
        XCTAssertGreaterThanOrEqual(client.mediaCallCount(), 2,
                                    "resume must not be left without a fresh queue cycle")
        XCTAssertEqual(after?.status, .queued)
        XCTAssertNil(after?.errorMessage, "the stale queue error must not fail the resumed row")
    }

    func testCompatible416TotalRejectsOversizedPartialWhenSizeUnknown() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let clock = ClockBox()
        let client = ScriptedQueueClient()
        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .processing))
        client.scriptMedia("item-1", [.backpressure(retryAfterSeconds: nil)])
        let engine = makeEngine(store: store, transport: transport, fs: fs, clock: clock)
        await engine.setCompatibleQueueClient(client)
        await engine.activate(scope: scope)

        let record = try await engine.enqueueCompatible(item: movie())
        let part = partURL(for: record)
        // The queue did not report a size. An oversized partial must not be
        // finalized merely because 416 says the requested offset is past end.
        try fs.append(data: payload(Int(testTotal) + 100, byte: 0x41), to: part)
        client.stickyItemState("item-1",
                               CompatibleQueueItemState(itemID: "item-1", status: .available))
        client.scriptMedia("item-1", [readyMedia(url: URL(string: "https://server.test/transcode/file.mkv")!)])
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 416,
                                                        unsatisfiedTotal: testTotal,
                                                        contentLength: 123), chunks: [])

        await advanceAndPump(engine: engine, clock: clock,
                             by: CompatibleQueuePolicy.pollIntervalProcessing)
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.failureKind, .sizeMismatch)
        XCTAssertEqual(failed?.partSize, testTotal,
                       "the 416 resource total must drive final size validation")
        XCTAssertFalse(fs.exists(at: finalURL(for: record)),
                       "an oversized partial must never become a final download")
        XCTAssertFalse(fs.exists(at: part), "the invalid partial is removed")
    }

    // MARK: - Pure policy

    func testPolicyStatusMapping() {
        XCTAssertEqual(CompatibleQueuePolicy.mapStatus(.available), .downloading)
        // `.done` is observed at queue level on PMS 1.43.6 and is a realistic
        // item success state — the server finished preparing the item, so the
        // byte fetch starts (same as `.available`).
        XCTAssertEqual(CompatibleQueuePolicy.mapStatus(.done), .downloading)
        XCTAssertEqual(CompatibleQueuePolicy.mapStatus(.error), .failed)
        XCTAssertEqual(CompatibleQueuePolicy.mapStatus(.expired), .failed)
        XCTAssertNil(CompatibleQueuePolicy.mapStatus(.deciding))
        XCTAssertNil(CompatibleQueuePolicy.mapStatus(.waiting))
        XCTAssertNil(CompatibleQueuePolicy.mapStatus(.processing))
        XCTAssertNil(CompatibleQueuePolicy.mapStatus(.unknown(raw: "weird")))
    }

    func testPolicyPollIntervals() {
        XCTAssertEqual(CompatibleQueuePolicy.pollInterval(for: .processing),
                       CompatibleQueuePolicy.pollIntervalProcessing)
        XCTAssertEqual(CompatibleQueuePolicy.pollInterval(for: .deciding),
                       CompatibleQueuePolicy.pollIntervalDefault)
        XCTAssertEqual(CompatibleQueuePolicy.pollInterval(for: .waiting),
                       CompatibleQueuePolicy.pollIntervalDefault)
        XCTAssertEqual(CompatibleQueuePolicy.pollInterval(for: .unknown(raw: "x")),
                       CompatibleQueuePolicy.pollIntervalDefault)
    }

    func testPolicyRetryAfterClamps() {
        XCTAssertEqual(CompatibleQueuePolicy.retryDelay(statusCode: 503, retryAfterSeconds: 30), 30)
        XCTAssertNil(CompatibleQueuePolicy.retryDelay(statusCode: 503, retryAfterSeconds: nil),
                       "no hint → the caller's cadence applies")
        XCTAssertEqual(CompatibleQueuePolicy.retryDelay(statusCode: 503, retryAfterSeconds: 0),
                       CompatibleQueuePolicy.minPollInterval, "never poll faster than the floor")
        XCTAssertEqual(CompatibleQueuePolicy.retryDelay(statusCode: 503, retryAfterSeconds: 10_000),
                       CompatibleQueuePolicy.maxRetryAfter, "a long hint must not stall the row")
        XCTAssertNil(CompatibleQueuePolicy.retryDelay(statusCode: 200, retryAfterSeconds: nil),
                       "only 503 is backpressure")
    }

    func testPolicyLabelsAndProgress() {
        XCTAssertEqual(CompatibleQueuePolicy.queueStatusLabel(.processing), "processing")
        XCTAssertEqual(CompatibleQueuePolicy.queueStatusLabel(.available), "available")
        XCTAssertEqual(CompatibleQueuePolicy.queueStatusLabel(.done), "done",
                       "the queue-level status observed on PMS 1.43.6")
        XCTAssertEqual(CompatibleQueuePolicy.queueStatusLabel(.unknown(raw: "custom")), "custom")
        XCTAssertEqual(CompatibleQueuePolicy.queueStatusLabel(.unknown(raw: "")), "unknown")
        XCTAssertNil(CompatibleQueuePolicy.clampedProgress(nil))
        XCTAssertEqual(CompatibleQueuePolicy.clampedProgress(1.5), 1)
        XCTAssertEqual(CompatibleQueuePolicy.clampedProgress(-0.2), 0)
        XCTAssertEqual(CompatibleQueuePolicy.clampedProgress(0.4), 0.4)
    }

    func testPolicyDolbyVisionPredicate() throws {
        XCTAssertTrue(CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(try dvProfile5Item()))
        XCTAssertFalse(CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(try movie()),
                       "the fixture movie carries no DV signal")
        let json = #"{"MediaContainer":{"Metadata":[{"ratingKey":"9003","type":"movie","title":"No Media"}]}}"#
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8))
        XCTAssertFalse(CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(
            try XCTUnwrap(response.container.metadata?.first)),
            "an item without media/streams is not blocked")
    }
}

/// A queue client whose media request can be held open while a test performs
/// pause/resume. All other operations delegate to the scripted client.
final class GatedMediaQueueClient: DownloadQueueClient, @unchecked Sendable {
    let base = ScriptedQueueClient()
    private let lock = NSLock()
    private var pendingGate: CheckedContinuation<Void, Never>?
    private var released = false
    private var failure: Error?
    private var mediaCalls = 0

    func ensureQueue() async throws -> String { try await base.ensureQueue() }
    func addItem(queueID: String, ratingKey: String) async throws -> String {
        try await base.addItem(queueID: queueID, ratingKey: ratingKey)
    }
    func itemState(queueID: String, itemID: String) async throws -> CompatibleQueueItemState {
        try await base.itemState(queueID: queueID, itemID: itemID)
    }
    func deleteItem(queueID: String, itemID: String) async throws {
        try await base.deleteItem(queueID: queueID, itemID: itemID)
    }
    func restartItem(queueID: String, itemID: String) async throws {
        try await base.restartItem(queueID: queueID, itemID: itemID)
    }

    func mediaRequest(queueID: String, itemID: String) async throws -> CompatibleMediaRequest {
        noteMediaCall()
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
                return
            }
            pendingGate = continuation
            lock.unlock()
        }
        if let error = consumeFailure() { throw error }
        return try await base.mediaRequest(queueID: queueID, itemID: itemID)
    }

    private func noteMediaCall() {
        lock.lock()
        mediaCalls += 1
        lock.unlock()
    }

    private func consumeFailure() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        let error = failure
        failure = nil
        return error
    }

    func fail(_ error: Error) {
        lock.lock()
        failure = error
        released = true
        let gate = pendingGate
        pendingGate = nil
        lock.unlock()
        gate?.resume()
    }

    func mediaCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return mediaCalls
    }
}
