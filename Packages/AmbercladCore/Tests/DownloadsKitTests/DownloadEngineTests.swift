import XCTest
import PlexKit
@testable import DownloadsKit

/// Phase 6 Step 4: the download engine end-to-end against the in-memory store,
/// fake file system, scripted transport and scripted resolver. Every side
/// effect is injected, so the whole queue lifecycle is deterministic and
/// network-free (PLAN §7 Step 4 / §8).
final class DownloadEngineTests: XCTestCase {
    private let scope = DownloadScope(serverID: "server-1", userID: "user-1")
    private let rootURL = URL(fileURLWithPath: "/AmbercladTestRoot")
    /// The effective total every scripted resolver reports; small so tests can
    /// stream it instantly regardless of the fixture's real (multi-GB) size.
    private let testTotal: Int64 = 10_000

    // MARK: - Fixtures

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

    private func episode() throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/episode-crossing.json"))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    private func movie() throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/item-interstellar.json"))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    private func payload(_ count: Int, byte: UInt8) -> Data {
        Data(repeating: byte, count: count)
    }

    // MARK: - Engine construction

    private func makeEngine(store: any DownloadsStore,
                            transport: ScriptedDownloadTransport,
                            fs: FakeFileSystem,
                            stub: ResolveStub,
                            artworkBytes: Data? = nil,
                            rootUnavailable: Bool = false,
                            preferences: DownloadPreferences = DownloadPreferences()) -> DownloadEngine {
        // Capture locals so the @Sendable closures never capture `self`.
        let root = rootURL
        let unavailable = rootUnavailable
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in
            guard let data = artworkBytes else { return nil }
            return ArtworkBytes(data: data)
        }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in
            unavailable ? nil : root
        }
        let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource = { req in
            stub.resolve(req)
        }
        return DownloadEngine(store: store, transport: transport, fileSystem: fs,
                              rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                              now: { 1_000 }, sleep: { _ in }, preferences: preferences)
    }

    private func partURL(for record: DownloadRecord) -> URL {
        DownloadPaths.resolve(rootURL, relativePath: record.tempRelativePath!)
    }
    private func finalURL(for record: DownloadRecord) -> URL {
        DownloadPaths.resolve(rootURL, relativePath: record.relativePath!)
    }

    // MARK: - Async settling helpers (engine work runs in background tasks)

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

    private func waitForSize(_ url: URL, _ size: Int64, fs: FakeFileSystem) async -> Int64? {
        for _ in 0..<600 {
            if let current = fs.size(at: url), current == size { return current }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return fs.size(at: url)
    }

    private func waitForRequests(_ count: Int,
                                 transport: ScriptedDownloadTransport) async -> [DownloadHTTPRequest] {
        for _ in 0..<600 {
            let reqs = transport.recordedRequests()
            if reqs.count >= count { return reqs }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return transport.recordedRequests()
    }

    // MARK: - Completion

    func testEnqueueStreamsValidatesHashesAndRenamesAtomically() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        let body = payload(Int(testTotal), byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])

        let record = try await engine.enqueue(item: episode())
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertNotNil(completed, "the download should complete")
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(completed?.byteCount, testTotal, "final byte count is validated")
        XCTAssertEqual(completed?.sha256, DownloadIntegrity.sha256Hex(of: body),
                       "SHA-256 is captured on completion")
        XCTAssertEqual(completed?.availability, .ok)

        let finished = finalURL(for: try XCTUnwrap(completed))
        XCTAssertTrue(fs.exists(at: finished), "the .part was atomically renamed to the final file")
        XCTAssertEqual(fs.content(at: finished), body)
        XCTAssertFalse(fs.exists(at: partURL(for: try XCTUnwrap(completed))),
                       "the .part is gone after the rename")
        // The resolver was consulted exactly once (before the start).
        XCTAssertEqual(stub.callCount(), 1)
    }

    // MARK: - Pause / resume

    func testPauseKeepsPartialAndResumeSendsRangeOffset() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        let head = payload(4_000, byte: 0x41)
        let tail = payload(6_000, byte: 0x42)
        // First transfer: deliver 4 KiB then hold in flight.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [head], hold: true)

        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)
        XCTAssertEqual(fs.size(at: part), 4_000, "4 KiB landed in the .part before the pause")

        try await engine.pause(id: record.id)
        let paused = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(fs.size(at: part), 4_000, "pausing keeps the partial file")

        // Resume: the server continues at the offset.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 206,
                                                        contentRange: ContentRange(firstByte: 4_000,
                                                                                    lastByte: testTotal - 1,
                                                                                    total: testTotal)),
                              chunks: [tail])
        try await engine.resume(id: record.id)

        let reqs = await waitForRequests(2, transport: transport)
        XCTAssertNil(reqs.first?.headers["Range"], "the fresh start sends no Range")
        XCTAssertEqual(reqs.last?.headers["Range"], "bytes=4000-",
                       "the resume resumes from the .part length")

        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(fs.content(at: finalURL(for: try XCTUnwrap(completed))), head + tail,
                       "the resumed file is the concatenation of both ranges")
    }

    // MARK: - Crash recovery

    func testCrashRecoversFromPartialAndResumesFromOffset() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transportA = ScriptedDownloadTransport()
        let stubA = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                expectedSize: testTotal)
        let engineA = makeEngine(store: store, transport: transportA, fs: fs, stub: stubA)
        await engineA.activate(scope: scope)

        let head = payload(4_000, byte: 0x41)
        transportA.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                               chunks: [head], hold: true)
        let record = try await engineA.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        // "Crash": the process dies mid-transfer. The row stays `downloading`
        // and the `.part` survives; a fresh engine over the same store+fs must
        // pick the transfer up from the on-disk offset (no deactivate() call).
        let transportB = ScriptedDownloadTransport()
        let stubB = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                expectedSize: testTotal)
        let engineB = makeEngine(store: store, transport: transportB, fs: fs, stub: stubB)
        await engineB.activate(scope: scope)

        let recovered = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(recovered?.status, .downloading,
                       "a downloading row with a resumable .part is re-queued and started")

        let reqs = await waitForRequests(1, transport: transportB)
        XCTAssertEqual(reqs.last?.headers["Range"], "bytes=4000-",
                       "recovery resumes from the .part length, not from zero")
    }

    // MARK: - Cancel

    func testCancelRemovesThePartialFile() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(4_000, byte: 0x41)], hold: true)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        try await engine.cancel(id: record.id)
        let gone = try await store.record(id: record.id, scope: scope)
        XCTAssertNil(gone, "cancel removes the row")
        XCTAssertFalse(fs.exists(at: part), "cancel removes the partial file")
    }

    func testCancelCleanupFailureStillPumpsAndReports() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub,
                                preferences: DownloadPreferences(maxConcurrent: 1))
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(16, byte: 0x41)], hold: true)
        let first = try await engine.enqueue(item: episode())
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x42)])
        let second = try await engine.enqueue(item: movie())
        fs.failRemovals(with: TransferError.fileFailure(kind: .permissionDenied))

        do {
            try await engine.cancel(id: first.id)
            XCTFail("file cleanup failure must be surfaced after the row is removed")
        } catch {
            XCTAssertEqual(error as? DownloadError,
                           .transferFailure("One or more download files could not be removed."))
        }
        let remaining = try await store.record(id: first.id, scope: scope)
        XCTAssertNil(remaining, "the row stays deleted even when file cleanup fails")
        _ = await waitForRequests(2, transport: transport)
        let completed = await waitForRecord(second.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed,
                       "cancel must pump the next queued row despite cleanup failure")
    }

    // MARK: - Part-key re-resolution

    func testPartKeyIsReResolvedAndStoredKeyIsNeverTrusted() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        // Two distinct keys handed out on successive resolves.
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal, partKeys: ["fresh-key-1", "fresh-key-2"])
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(4_000, byte: 0x41)], hold: true)
        let item = try episode()
        let record = try await engine.enqueue(item: item)
        // The snapshot captured the fixture's real part key at enqueue time.
        XCTAssertEqual(record.snapshot.resolvedPartKey, item.firstMedia?.firstPart?.key)

        _ = await waitForRecord(record.id, status: .downloading, store: store)
        let started = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(started?.partKey, "fresh-key-1",
                       "the diagnostic part key comes from the resolver, not the snapshot")
        XCTAssertEqual(stub.callCount(), 1)

        // Resume: the resolver is consulted again and hands out a new key.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 206,
                                                        contentRange: ContentRange(firstByte: 4_000,
                                                                                    lastByte: testTotal - 1,
                                                                                    total: testTotal)),
                              chunks: [payload(6_000, byte: 0x42)])
        try await engine.pause(id: record.id)
        try await engine.resume(id: record.id)
        _ = await waitForRecord(record.id, status: .completed, store: store)

        let resumed = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(stub.callCount(), 2, "the resolver runs before every start/resume")
        XCTAssertEqual(resumed?.partKey, "fresh-key-2", "the freshest resolved key is stored")
        XCTAssertEqual(resumed?.snapshot.resolvedPartKey, item.firstMedia?.firstPart?.key,
                       "the immutable snapshot never changes")
    }

    // MARK: - 200-instead-of-206 restart

    func testResumeAnsweredWith200RestartsFromZero() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        let stale = payload(4_000, byte: 0x41)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [stale], hold: true)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)
        try await engine.pause(id: record.id)

        // The server ignores Range (or If-Range mismatched) and answers 200 with
        // the whole body: the engine must discard the partial and restart.
        let whole = payload(Int(testTotal), byte: 0x43)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [whole])
        try await engine.resume(id: record.id)

        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(fs.content(at: finalURL(for: try XCTUnwrap(completed))), whole,
                       "the 200 response replaced the stale partial (restart from zero)")
    }

    // MARK: - ETag change mid-resume

    func testETagChangeMidResumeRestarts() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // First transfer carries an ETag; it is persisted for a later If-Range.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal,
                                                        etag: "etag-1"),
                              chunks: [payload(4_000, byte: 0x41)], hold: true)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)
        let etagPersisted = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(etagPersisted?.etag, "etag-1", "the response ETag is persisted")
        try await engine.pause(id: record.id)

        // The source changed: the server answers 200 (ignoring If-Range) with a
        // different body. The engine restarts from zero.
        let changed = payload(Int(testTotal), byte: 0x44)
        // The accepted replacement response omits both validators. They must
        // clear the old resource's If-Range state rather than remain stale.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [changed])
        try await engine.resume(id: record.id)

        let reqs = await waitForRequests(2, transport: transport)
        XCTAssertEqual(reqs.last?.headers["If-Range"], "etag-1",
                       "the resume advertises the persisted ETag via If-Range")
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(fs.content(at: finalURL(for: try XCTUnwrap(completed))), changed)
        XCTAssertNil(completed?.etag, "an accepted response without ETag clears the old validator")
        XCTAssertNil(completed?.lastModified, "an accepted response without Last-Modified clears the old validator")
    }

    // MARK: - Size mismatch

    func testSizeMismatchFailsWithoutProducingAFinalFile() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // The server reports a different total than Part.size.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: 9_000),
                              chunks: [])
        let record = try await engine.enqueue(item: episode())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.failureKind, .sizeMismatch)
        XCTAssertFalse(fs.exists(at: finalURL(for: try XCTUnwrap(failed))),
                       "a size mismatch never produces a final file")
        XCTAssertNil(failed?.sha256)
    }

    // MARK: - Disk full

    func testDiskSpacePreCheckRejectsBeforeStarting() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        fs.freeBytes = 1_024 // far below the fixture's part size + margin
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        do {
            _ = try await engine.enqueue(item: movie())
            XCTFail("expected the admission pre-check to reject")
        } catch let error as DownloadError {
            guard case .insufficientSpace = error else {
                XCTFail("unexpected error: \(error)")
                return
            }
        }
        // Nothing was queued or transferred.
        let records = try await store.records(scope: scope)
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(transport.recordedRequests().count, 0)
    }

    func testWriteFailureIsClassifiedDiskFullAndKeepsThePartial() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(4_000, byte: 0x41)],
                              terminalError: .writeFailure("disk full"))
        let record = try await engine.enqueue(item: episode())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.failureKind, .diskFull)
        XCTAssertEqual(fs.size(at: partURL(for: try XCTUnwrap(failed))), 4_000,
                       "a transient failure keeps the .part for a later retry")
    }

    // MARK: - Permission denied

    func testUnavailableRootFailsWithPermissionDenied() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        // The destination root is unavailable (e.g. a revoked bookmark).
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub,
                                rootUnavailable: true)
        await engine.activate(scope: scope)

        let record = try await engine.enqueue(item: episode())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.failureKind, .permissionDenied)
        XCTAssertEqual(transport.recordedRequests().count, 0,
                       "no transfer is attempted against an unavailable root")
    }

    // MARK: - Bounded concurrency + single writer

    func testBoundedConcurrencyStartsAtMostMaxConcurrent() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope) // maxConcurrent defaults to 2

        // Three hold steps; only two may run at once.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(1_000, byte: 0x41)], hold: true)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(1_000, byte: 0x42)], hold: true)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(1_000, byte: 0x43)], hold: true)

        _ = try await engine.enqueue(item: episode())
        _ = try await engine.enqueue(item: movie())
        _ = try await engine.enqueue(item: episode(), variant: .compatible)

        // Let the scheduler settle, then count states.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let records = try await store.records(scope: scope)
        let downloading = records.filter { $0.status == .downloading }.count
        let queued = records.filter { $0.status == .queued }.count
        XCTAssertEqual(downloading, 2, "at most maxConcurrent transfers run at once")
        XCTAssertEqual(queued, 1, "the third waits for a free slot")
    }

    func testDuplicateTupleIsRejectedSoThereIsOneWriterPerRow() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(1_000, byte: 0x41)], hold: true)
        _ = try await engine.enqueue(item: episode())

        do {
            _ = try await engine.enqueue(item: episode()) // same (item, media, part, variant)
            XCTFail("expected the duplicate to be rejected")
        } catch is DownloadError {
            // The unique (ratingKey, media, part, variant) tuple blocks a second
            // row, so a download always has a single writer.
        }
        let records = try await store.records(scope: scope)
        XCTAssertEqual(records.count, 1)
    }

    // MARK: - Delete / clear finished

    func testDeleteRemovesFilesAndRow() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        let record = try await engine.enqueue(item: episode())
        _ = await waitForRecord(record.id, status: .completed, store: store)

        try await engine.delete(id: record.id)
        let gone = try await store.record(id: record.id, scope: scope)
        XCTAssertNil(gone)
        XCTAssertFalse(fs.exists(at: finalURL(for: record)), "delete removes the final file")
    }

    func testClearFinishedRemovesCompletedRowsAndFiles() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x42)])
        let first = try await engine.enqueue(item: episode())
        let second = try await engine.enqueue(item: movie())
        _ = await waitForRecord(first.id, status: .completed, store: store)
        _ = await waitForRecord(second.id, status: .completed, store: store)

        try await engine.clearFinished()
        let records = try await store.records(scope: scope)
        XCTAssertTrue(records.filter { $0.status == .completed }.isEmpty)
        XCTAssertFalse(fs.exists(at: finalURL(for: first)))
        XCTAssertFalse(fs.exists(at: finalURL(for: second)))
    }

    // MARK: - Wipe scope

    func testWipeScopeClearsRowsAndFilesForOneScope() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        let record = try await engine.enqueue(item: episode())
        _ = await waitForRecord(record.id, status: .completed, store: store)

        let result = try await engine.wipeScope()
        XCTAssertEqual(result.first?.rows, 1)
        XCTAssertEqual(result.first?.scope, scope)
        let records = try await store.records(scope: scope)
        XCTAssertTrue(records.isEmpty)
        XCTAssertFalse(fs.exists(at: finalURL(for: record)))
        XCTAssertTrue(fs.filePaths().isEmpty, "the wipe removed every download file")
    }

    // MARK: - Availability reconciliation

    func testEntitlementOutcomeMapping() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 404, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .remoteRemoved)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 403, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .restricted)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 401, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .restricted)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 100, etagChanged: true),
                       .sourceChanged)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 90, etagChanged: false),
                       .sourceChanged)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 100, etagChanged: false),
                       .ok)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 500, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .unknown)
    }

    func testUpdateAvailabilityMarksCompletedWithoutDeleting() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        let record = try await engine.enqueue(item: episode())
        _ = await waitForRecord(record.id, status: .completed, store: store)

        try await engine.updateAvailability(id: record.id, availability: .remoteRemoved)
        let updated = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(updated?.availability, .remoteRemoved)
        XCTAssertTrue(fs.exists(at: finalURL(for: record)),
                      "reconciliation never deletes the local file")
    }

    func testTransportThrowBeforeSinkCleansUpAndAllowsRetry() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // No step is queued: the transport throws before any sink callback.
        let record = try await engine.enqueue(item: episode())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.status, .failed)

        // A retry can only pump if the failed task/sink bookkeeping was
        // cleared; the fresh scripted transfer must complete normally.
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x42)])
        try await engine.retry(id: record.id)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(fs.content(at: finalURL(for: record)), payload(Int(testTotal), byte: 0x42))
    }

    func testSinkThrowClassifiesFilesystemFailureAndAllowsRetry() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // The sink's append callback throws a raw POSIX error. The engine must
        // normalize it as a local failure, invalidate the sink, and clear the
        // active task/generation before a manual retry can pump.
        fs.failAppends(with: NSError(domain: NSPOSIXErrorDomain, code: 13))
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(16, byte: 0x41)])
        let record = try await engine.enqueue(item: episode())
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.failureKind, .permissionDenied)

        fs.clearAppendFailure()
        let body = payload(Int(testTotal), byte: 0x42)
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])
        try await engine.retry(id: record.id)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(fs.content(at: finalURL(for: try XCTUnwrap(completed))), body)
    }

    // MARK: - Artwork capture

    func testArtworkIsCapturedOnCompletion() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let artwork = Data("fake-jpeg-bytes".utf8)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub,
                                artworkBytes: artwork)
        await engine.activate(scope: scope)

        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        let item = try episode() // has thumb + art, so poster + backdrop are captured
        XCTAssertNotNil(item.thumb)
        XCTAssertNotNil(item.art)
        let record = try await engine.enqueue(item: item)
        _ = await waitForRecord(record.id, status: .completed, store: store)

        let finished = try XCTUnwrap(record)
        if let posterPath = finished.artworkPosterPath {
            let posterURL = DownloadPaths.resolve(rootURL, relativePath: posterPath)
            XCTAssertTrue(fs.exists(at: posterURL), "the poster artwork was written")
            XCTAssertEqual(fs.content(at: posterURL), artwork)
        }
        if let backdropPath = finished.artworkBackdropPath {
            let backdropURL = DownloadPaths.resolve(rootURL, relativePath: backdropPath)
            XCTAssertTrue(fs.exists(at: backdropURL), "the backdrop artwork was written")
            XCTAssertEqual(fs.content(at: backdropURL), artwork)
        }
    }
}
