import XCTest
import PlexKit
@testable import DownloadsKit

/// Phase 6 fix round (verifier Major): the engine and `PartTransferSink` must
/// be hardened so a transport that ignores task cancellation cannot corrupt a
/// paused / cancelled / deleted / wiped row or finalize a stale generation.
///
/// Each test drives a `NonCancellableDownloadTransport` — which keeps
/// delivering body chunks after the engine cancels its task — through the real
/// `DownloadEngine`, the real actor-backed sink and the fake file system, then
/// asserts the engine's *own* guards (sink invalidation + transfer generations)
/// hold. No real networking; the clock and sleeper are injected so every step
/// is deterministic.
final class DownloadCancellationTests: XCTestCase {
    private let scope = DownloadScope(serverID: "server-1", userID: "user-1")
    private let rootURL = URL(fileURLWithPath: "/AmbercladTestRoot")
    /// The effective total every scripted resolver reports; small so tests can
    /// stream it instantly regardless of the fixture's real (multi-GB) size.
    private let testTotal: Int64 = 10_000

    // MARK: - Fixtures (mirror `DownloadEngineTests`)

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

    private func payload(_ count: Int, byte: UInt8) -> Data {
        Data(repeating: byte, count: count)
    }

    // MARK: - Engine construction (accepts any transport, unlike the scripted
    // engine builder in `DownloadEngineTests`)

    private func makeEngine(store: any DownloadsStore,
                            transport: any DownloadTransferring,
                            fs: FakeFileSystem,
                            stub: ResolveStub,
                            preferences: DownloadPreferences = DownloadPreferences()) -> DownloadEngine {
        // Capture locals so the @Sendable closures never capture `self`.
        let root = rootURL
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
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

    /// Waits until the transport has finished at least `count` runs.
    private func waitForRuns(_ count: Int,
                             transport: NonCancellableDownloadTransport) async {
        for _ in 0..<600 {
            if transport.completedRuns() >= count { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// A short, deterministic settle for engine bookkeeping that runs after a
    /// transport returns (the outcome handlers are a few actor hops).
    private func settle() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    // MARK: - (a) A non-cancellable transport cannot grow the `.part` after pause

    func testNonCancellableTransportCannotGrowPartAfterPause() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // gen1: 4 KiB then hold (cancellation-proof) + a bounded spam phase.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 20_000)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)
        XCTAssertEqual(fs.size(at: part), 4_000, "4 KiB landed in the .part before the pause")

        // Pause: the engine invalidates gen1's sink and cancels its task — but
        // the transport keeps running (it ignores cancellation).
        try await engine.pause(id: record.id)
        let sizeAtPause = fs.size(at: part)

        // Release the spam: gen1 keeps delivering into an invalidated sink,
        // which refuses every append.
        transport.releaseSpam()
        await waitForRuns(1, transport: transport)
        await settle()

        let paused = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(paused?.status, .paused)
        XCTAssertEqual(fs.size(at: part), sizeAtPause,
                       "a non-cancellable transport cannot grow the .part after pause")
    }

    // MARK: - (b) A non-cancellable transport cannot resurrect a removed `.part`

    func testNonCancellableTransportCannotResurrectPartAfterCancel() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 20_000)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        // Cancel removes the `.part` and invalidates the sink (and deletes the
        // row). The transport keeps running but cannot resurrect the file.
        try await engine.cancel(id: record.id)
        XCTAssertNil(fs.size(at: part), "cancel removed the .part")

        transport.releaseSpam()
        await waitForRuns(1, transport: transport)
        await settle()

        let gone = try await store.record(id: record.id, scope: scope)
        XCTAssertNil(gone, "cancel deleted the row")
        XCTAssertNil(fs.size(at: part),
                     "a non-cancellable transport cannot resurrect the .part after cancel")
        // `delete` and `wipeScope` take the same invalidate-then-remove-files
        // path, so the refusal is identical; cancel is the representative case.
    }

    // MARK: - (c) A stale generation cannot append or finalize after a resume

    func testStaleTransferCannotCorruptAfterResume() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // gen1: 4 KiB then hold (cancellation-proof) + spam.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 20_000)
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        // Pause: gen1 is invalidated + cancelled but keeps running.
        try await engine.pause(id: record.id)

        // gen2 (resume): the server continues at 4 KiB; this transfer completes.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 206,
                                                       contentRange: ContentRange(firstByte: 4_000,
                                                                                   lastByte: testTotal - 1,
                                                                                   total: testTotal)),
                             chunks: [payload(6_000, byte: 0x42)],
                             holdAfterChunks: false, spamChunks: 0)
        try await engine.resume(id: record.id)

        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed)
        let final = finalURL(for: try XCTUnwrap(completed))
        XCTAssertEqual(fs.content(at: final), payload(4_000, byte: 0x41) + payload(6_000, byte: 0x42),
                       "the resumed file is head+tail, untouched by the stale writer")

        // Now release gen1's stale spam: it runs after gen2 finalized. Its sink
        // is invalidated (no append) and its outcome carries a stale generation
        // (no finalize, no bookkeeping clobber).
        transport.releaseSpam()
        await waitForRuns(2, transport: transport)
        await settle()

        XCTAssertEqual(fs.content(at: final)?.count, Int(testTotal),
                       "the stale generation appended nothing after completion")
        XCTAssertNil(fs.size(at: part), "the stale generation did not resurrect the .part")
        let after = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(after?.status, .completed)
        XCTAssertNil(after?.errorMessage)
        XCTAssertNil(after?.failureKind)
    }

    // MARK: - (d) A cancelled transport outcome is not recorded as a failure

    func testCancelledTransportOutcomeIsNotRecordedAsFailure() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // gen1: 4 KiB then hold; when released it surfaces
        // `TransferError.cancelled` (the transport observed the engine's
        // cancellation) instead of completing. The row is still `.downloading`
        // (no user action yet), so a mis-classified `.cancelled` would reach
        // `applyFailure` and be persisted as a `.network` failure — which is
        // exactly the regression this test pins down.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 0,
                             terminal: .throw(.cancelled))
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        transport.releaseSpam() // gen1 throws TransferError.cancelled
        await waitForRuns(1, transport: transport)
        await settle()

        let after = try await store.record(id: record.id, scope: scope)
        XCTAssertNotEqual(after?.status, .failed,
                          "a cancelled outcome is never recorded as a failure")
        XCTAssertNil(after?.errorMessage,
                     "a cancelled transport outcome is not recorded as a .network failure")
        XCTAssertNil(after?.failureKind)
    }

    // MARK: - (e) A pause landing during the resolve await is not overwritten
    // (polish round, verifier Finding 3): `startRecord` re-checks the row after
    // the resolve await, so a `.queued → paused` that lands while the engine is
    // suspended in `resolve` is never clobbered back to `.downloading` with a
    // transfer that has no sink to invalidate.

    func testPauseDuringResolveIsNotOverwritten() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        // The transfer must never start, so no run is queued; if the engine
        // wrongly starts one, `ScriptedDownloadTransport` records the request
        // (and throws "no step queued"), which the assertions below catch.
        let transport = ScriptedDownloadTransport()
        let resolver = GatedResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                        expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs,
                                resolve: { req in try await resolver.resolve(req) })
        await engine.activate(scope: scope)

        let item = try episode()
        // `enqueue` awaits pump → startRecord → resolve, and the resolver
        // suspends on its gate, so `enqueue` does not return until the test
        // releases it. Run it in the background so the test can pause *while
        // the engine is suspended inside the resolve await*.
        let enqueueTask = Task<Void, Never> {
            _ = try? await engine.enqueue(item: item)
        }

        // Wait for the row to exist and the engine to be inside the resolve await.
        let record = await waitForRow(ratingKey: item.ratingKey, store: store)
        XCTAssertNotNil(record, "the row is enqueued before the transfer starts")
        await waitForResolveCalls(1, resolver: resolver)

        // Pause while the engine is suspended in resolve (.queued → .paused is legal).
        try await engine.pause(id: try XCTUnwrap(record).id)

        // Release the resolver. The engine re-checks the row after the await and
        // must NOT overwrite the pause with a `.downloading` upsert + transfer.
        resolver.release()
        _ = await enqueueTask.value // startRecord aborted; enqueue has returned

        let after = try await store.record(id: record!.id, scope: scope)
        XCTAssertEqual(after?.status, .paused,
                       "a pause during the resolve await is not overwritten back to downloading")
        XCTAssertNil(fs.size(at: partURL(for: try XCTUnwrap(record))),
                     "no transfer started — no .part was created")
        XCTAssertTrue(transport.recordedRequests().isEmpty,
                      "the engine never issued a transfer request")
        XCTAssertEqual(resolver.callCount(), 1, "resolve ran exactly once (no second start)")
    }

    // MARK: - (f) A stale generation's setup failure cannot clobber a resumed
    // transfer (polish round, verifier Finding 2): pause advances the row's
    // generation, so gen1's late (stale) outcome is rejected even when the row
    // is `.downloading` again because a newer generation (gen2) is live.

    func testStaleSetupFailureCannotClobberResumedTransfer() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // gen1: 4 KiB then hold (cancellation-proof); when released it *throws*
        // a non-cancellation HTTP failure — the setup-failure path, which
        // bypasses the sink. This thrown error is the stale outcome that lands
        // late, after the generation has already advanced.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 0,
                             terminal: .throw(.http(status: 500, snippet: "STALE-GEN1")))
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        // Pause: gen1's sink is invalidated and its task cancelled — but the
        // transport ignores cancellation and keeps running to its (held) throw.
        // The generation advances here, so gen1's outcome will be stale.
        try await engine.pause(id: record.id)

        // gen2 (resume): continues at 4 KiB and completes cleanly. Its chunks +
        // spam are sized so the final `.part` is exactly `testTotal`
        // (4000 + 48 + 93·64 = 10000), so gen2 finalises without a size
        // mismatch. The spam paces gen2 long enough that gen1's late throw
        // lands while gen2 is still the live `.downloading` transfer.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 206,
                                                       contentRange: ContentRange(firstByte: 4_000,
                                                                                   lastByte: testTotal - 1,
                                                                                   total: testTotal)),
                             chunks: [payload(48, byte: 0x42)],
                             holdAfterChunks: false, spamChunks: 93,
                             terminal: .complete)
        try await engine.resume(id: record.id)

        // Release gen1's hold: it throws its stale .http(500) while gen2 is live.
        transport.releaseSpam()
        await waitForRuns(1, transport: transport)
        await settle()

        // gen1's stale setup failure must not fail the live (gen2) row.
        let afterGen1 = try await store.record(id: record.id, scope: scope)
        XCTAssertNotEqual(afterGen1?.status, .failed,
                          "a stale generation's setup failure must not fail the live row")
        XCTAssertNotEqual(afterGen1?.errorMessage, "STALE-GEN1",
                          "the stale generation's error message is never recorded")

        // The live (current) generation runs to completion on its own.
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed,
                       "the live transfer completes cleanly once the stale writer is ignored")
        XCTAssertNil(completed?.errorMessage)
    }

    // MARK: - (g) Generation numbers are never reused after a prune
    // (polish round 2, verifier Minor): generation numbers come from the
    // engine-level monotonic `nextGeneration` counter, never from dict
    // values. A pruned entry (a transient failure's generation-matched
    // handler clears the map) used to restart numbering at 1 — reusing a
    // number an older in-flight, non-cancellable transfer still carries,
    // which let that stale outcome MATCH the new transfer's generation and
    // act on the live row. With the counter, "stale is always stale" holds
    // unconditionally.

    func testGenerationNumbersAreNeverReusedAfterPrune() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = NonCancellableDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs, stub: stub)
        await engine.activate(scope: scope)

        // T2: the first transfer. It holds after 4 KiB — ignoring the engine's
        // cancellation — so its late `.throw` lands only when the test
        // releases it, by which point the row has been pruned and renumbered.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                             chunks: [payload(4_000, byte: 0x41)],
                             holdAfterChunks: true, spamChunks: 0,
                             terminal: .throw(.http(status: 500, snippet: "STALE-T2")))
        let record = try await engine.enqueue(item: episode())
        let part = partURL(for: record)
        _ = await waitForSize(part, 4_000, fs: fs)

        // Pause: T2's sink is invalidated and its task cancelled (ignored —
        // the transfer keeps holding). The row is `.paused`.
        try await engine.pause(id: record.id)

        // T5: resumes, then fails transiently. Its generation-matched failure
        // handler PRUNES the row's generation entry — numbering would restart,
        // and the retry below must not hand T2's old number back out. (The
        // fixed test clock never reaches the backoff epoch, so the retry is
        // driven by an explicit `retry` — the same pump → startRecord →
        // beginTransfer path a backoff pump takes.)
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 206,
                                                       contentRange: ContentRange(firstByte: 4_000,
                                                                                   lastByte: testTotal - 1,
                                                                                   total: testTotal)),
                             chunks: [],
                             holdAfterChunks: false, spamChunks: 0,
                             terminal: .throw(.transport("T5 blip")))
        try await engine.resume(id: record.id)
        let failed = await waitForRecord(record.id, status: .failed, store: store)
        XCTAssertEqual(failed?.status, .failed, "T5's transient failure is recorded")

        // T2′: the retry. Pre-fix this renumbering reuses T2's stale
        // generation number (map nil → 1 → 2), so T2's late outcome would
        // MATCH the live transfer, clear its bookkeeping, and clobber the
        // row. Post-fix the monotonic counter issues a fresh number T2 can
        // never carry. T2′ completes cleanly either way — the difference is
        // whether T2's late throw lands on it.
        transport.enqueueRun(facts: RangeResponseFacts(statusCode: 206,
                                                       contentRange: ContentRange(firstByte: 4_000,
                                                                                   lastByte: testTotal - 1,
                                                                                   total: testTotal)),
                             chunks: [payload(48, byte: 0x42)],
                             holdAfterChunks: false, spamChunks: 93,
                             terminal: .complete)
        try await engine.retry(id: record.id)

        // Release T2's hold: its late gen-T2 `.throw` lands while T2′ is live.
        transport.releaseSpam()
        await waitForRuns(2, transport: transport) // T5's run + the released T2 run
        await settle()

        // Pre-fix: T2's outcome matches T2′'s reused generation → clears
        // T2′'s bookkeeping and clobbers the live row to `.failed`
        // "STALE-T2" (a nil-verdict late outcome would instead leave the row
        // stuck `.downloading` — same root cause: number reuse). Post-fix:
        // unconditionally stale → rejected at the gate, no clobber.
        let afterRelease = try await store.record(id: record.id, scope: scope)
        XCTAssertNotEqual(afterRelease?.status, .failed,
                          "a late outcome carrying a pruned-then-reused generation number cannot fail the live row")
        XCTAssertNotEqual(afterRelease?.errorMessage, "STALE-T2",
                          "a stale generation's error message is never recorded after a prune + renumber")

        // Post-fix: T2′ runs to completion on its own — no stuck state.
        // (Pre-fix the row is stuck `.failed` — T2′'s own outcome is then
        // rejected against the pruned map — so this poll times out.)
        let completed = await waitForRecord(record.id, status: .completed, store: store)
        XCTAssertEqual(completed?.status, .completed,
                       "the retried transfer completes cleanly once the stale writer is ignored")
        XCTAssertNil(completed?.errorMessage)
    }

    func testResolveFailureAfterPauseDoesNotOverwritePause() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let resolver = GatedResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                        expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs,
                                resolve: { req in try await resolver.resolve(req) })
        await engine.activate(scope: scope)
        let item = try episode()
        let enqueueTask = Task<Void, Never> { _ = try? await engine.enqueue(item: item) }
        let record = await waitForRow(ratingKey: item.ratingKey, store: store)
        await waitForResolveCalls(1, resolver: resolver)
        try await engine.pause(id: try XCTUnwrap(record).id)
        resolver.fail(TransferError.transport("resolver failed after pause"))
        _ = await enqueueTask.value

        let after = try await store.record(id: record!.id, scope: scope)
        XCTAssertEqual(after?.status, .paused)
        XCTAssertTrue(transport.recordedRequests().isEmpty)
    }

    func testResolveFailureAfterCancelDoesNotResurrectRow() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let resolver = GatedResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                        expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs,
                                resolve: { req in try await resolver.resolve(req) })
        await engine.activate(scope: scope)
        let item = try episode()
        let enqueueTask = Task<Void, Never> { _ = try? await engine.enqueue(item: item) }
        let record = await waitForRow(ratingKey: item.ratingKey, store: store)
        await waitForResolveCalls(1, resolver: resolver)
        try await engine.cancel(id: try XCTUnwrap(record).id)
        resolver.fail(TransferError.transport("resolver failed after cancel"))
        _ = await enqueueTask.value

        let after = try await store.record(id: record!.id, scope: scope)
        XCTAssertNil(after)
        XCTAssertTrue(transport.recordedRequests().isEmpty)
    }

    func testSecondPumpCannotStartDuplicateResolveOrTransfer() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [payload(Int(testTotal), byte: 0x41)])
        let resolver = GatedResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                                        expectedSize: testTotal)
        let engine = makeEngine(store: store, transport: transport, fs: fs,
                                resolve: { req in try await resolver.resolve(req) })
        await engine.activate(scope: scope)
        let item = try episode()
        let enqueueTask = Task<Void, Never> { _ = try? await engine.enqueue(item: item) }
        _ = await waitForRow(ratingKey: item.ratingKey, store: store)
        await waitForResolveCalls(1, resolver: resolver)

        await engine.pump()
        XCTAssertEqual(resolver.callCount(), 1, "the in-flight start claim blocks a second resolve")
        resolver.release()
        _ = await enqueueTask.value
        XCTAssertEqual(transport.recordedRequests().count, 1,
                       "only one original transfer is registered")
    }

    // MARK: - Resolve-gated harness (Finding 3)

    /// Polls until the scope holds a row for `ratingKey` (the backgrounded
    /// `enqueue` upserts the row before it blocks in `resolve`).
    private func waitForRow(ratingKey: String, store: any DownloadsStore) async -> DownloadRecord? {
        for _ in 0..<600 {
            let records = (try? await store.records(scope: scope)) ?? []
            if let row = records.first(where: { $0.ratingKey == ratingKey }) { return row }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }

    /// Waits until the resolver has been entered at least `count` times.
    private func waitForResolveCalls(_ count: Int, resolver: GatedResolveStub) async {
        for _ in 0..<600 {
            if resolver.callCount() >= count { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Engine builder that injects a custom (suspending) resolver, unlike the
    /// `ResolveStub`-based builder above whose resolve returns synchronously.
    private func makeEngine(store: any DownloadsStore,
                            transport: any DownloadTransferring,
                            fs: FakeFileSystem,
                            resolve: @Sendable @escaping (DownloadResolveRequest) async throws -> ResolvedDownloadSource,
                            preferences: DownloadPreferences = DownloadPreferences()) -> DownloadEngine {
        let root = rootURL
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
        return DownloadEngine(store: store, transport: transport, fileSystem: fs,
                              rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                              now: { 1_000 }, sleep: { _ in }, preferences: preferences)
    }
}

/// A resolver double that suspends each call until released, so a test can
/// pause/cancel the row *while the engine is inside the `startRecord` resolve
/// await* (the re-check window). Mirrors `ResolveStub`'s surface (URL + expected
/// size + call count) but adds the suspension the re-check test needs. Lock-based;
/// a single pending gate matches the engine's one-transfer-per-row invariant, and
/// the `released` re-check under the lock closes the release-before-suspend race.
final class GatedResolveStub: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingGate: CheckedContinuation<Void, Never>?
    private var released = false
    private var failure: Error?
    private var calls = 0
    private let url: URL
    private let expectedSize: Int64?

    init(url: URL, expectedSize: Int64?) {
        self.url = url
        self.expectedSize = expectedSize
    }

    func resolve(_ request: DownloadResolveRequest) async throws -> ResolvedDownloadSource {
        noteCall() // lock work stays in a synchronous method (NSLock is
                   // unavailable-from-async; mirrors the other doubles)
        // Suspend until released — a pause lands while we are in here.
        await withCheckedContinuation { cont in
            lock.lock()
            if released {
                lock.unlock()
                cont.resume() // release beat us to the gate
                return
            }
            pendingGate = cont
            lock.unlock()
        }
        if let failure { throw failure }
        return ResolvedDownloadSource(url: url, headers: [:], expectedSize: expectedSize,
                                      partKey: "resolved-part-key")
    }

    private func noteCall() {
        lock.lock()
        calls += 1
        lock.unlock()
    }

    /// Opens the gate, resuming a resolve suspended in `resolve`. Idempotent, and
    /// safe to call before the resolve reaches the gate (it then does not suspend).
    func release() {
        lock.lock()
        released = true
        let gate = pendingGate
        pendingGate = nil
        lock.unlock()
        gate?.resume()
    }

    /// Opens the gate and makes the resolver throw after suspension.
    func fail(_ error: Error) {
        lock.lock()
        failure = error
        released = true
        let gate = pendingGate
        pendingGate = nil
        lock.unlock()
        gate?.resume()
    }

    func callCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}