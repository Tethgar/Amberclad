import XCTest
@testable import AmbercladStore
import DownloadsKit
import PlexKit

/// Phase 6 Step 4: the real `DownloadEngine` running on `SQLiteDownloadsStore`
/// across a close + reopen (crash/restart) boundary. This proves the download
/// row — including its immutable snapshot BLOB, resolved part key, size, and
/// response validators — survives a process restart, and that the engine picks
/// the transfer back up from the on-disk `.part` offset (PLAN §7 Step 4 / §8).
///
/// The file system is the real `DefaultDownloadFileSystem` over a temp
/// directory, so the `.part`/final files genuinely persist; the transport and
/// resolver are minimal inline doubles (the richer ones live in
/// DownloadsKitTests and are not visible from this target).
final class DownloadEngineSQLiteTests: XCTestCase {
    private let scope = DownloadScope(serverID: "server-1", userID: "user-1")
    /// The effective total every resolver reports; small so the test streams
    /// instantly regardless of the fixture's real multi-GB part size.
    private let testTotal: Int64 = 10_000

    // MARK: - Fixtures

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AmbercladStoreTests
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

    // MARK: - Temp workspace

    /// A temp directory holding the SQLite file and the download root; removed
    /// after the test.
    private func makeWorkspace() -> (dbPath: String, root: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-download-sqlite-tests-\(UUID().uuidString)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = directory.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return (directory.appendingPathComponent("amberclad.sqlite").path, root)
    }

    // MARK: - Engine construction (inline doubles)

    /// Builds an engine over `store` with a real file system, a scripted
    /// transport, and a resolver that reports `expectedSize`. Locals are
    /// captured so the `@Sendable` closures never capture `self`.
    private func makeEngine(store: any DownloadsStore,
                            transport: RecoveryTransport,
                            fileSystem: DefaultDownloadFileSystem,
                            root: URL,
                            now: @escaping @Sendable () -> TimeInterval = { 1_000 }) -> DownloadEngine {
        let partURL = URL(string: "https://server.test/parts/file.mkv")!
        let expected = testTotal
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
        let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource = { _ in
            ResolvedDownloadSource(url: partURL, headers: ["X-Plex-Token": "test-token"],
                                   expectedSize: expected, partKey: "resolved-part-key")
        }
        return DownloadEngine(store: store, transport: transport, fileSystem: fileSystem,
                              rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                              now: now, sleep: { _ in })
    }

    private func waitFor(_ condition: @escaping @Sendable () async -> Bool,
                         timeout: TimeInterval = 3.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await condition()
    }

    // MARK: - Resume from the on-disk offset after a restart

    func testDownloadResumesFromPartOffsetAfterCloseAndReopen() async throws {
        let (dbPath, root) = makeWorkspace()
        let fileSystem = DefaultDownloadFileSystem()
        // Local copy so the @Sendable waitFor closures never capture `self`.
        let activeScope = scope

        // --- First process: enqueue, transfer 4 KiB, hold in flight. ---
        let storeA = try SQLiteDownloadsStore(path: dbPath)
        let transportA = RecoveryTransport()
        let engineA = makeEngine(store: storeA, transport: transportA,
                                 fileSystem: fileSystem, root: root)
        await engineA.activate(scope: scope)

        let head = payload(4_000, byte: 0x41)
        await transportA.enqueue(facts: RangeResponseFacts(statusCode: 200,
                                                           contentLength: testTotal,
                                                           etag: "etag-1"),
                                 chunks: [head], hold: true)

        let record = try await engineA.enqueue(item: episode())
        let partURL = DownloadPaths.resolve(root, relativePath: record.tempRelativePath!)

        // Wait until the first 4 KiB landed and the response ETag was persisted
        // (the sink persists validators as soon as the head arrives).
        let landed = await waitFor({
            (fileSystem.size(at: partURL) ?? 0) == 4_000
        })
        XCTAssertTrue(landed, "the first 4 KiB should be on disk before the crash")
        let beforeCrash = try await storeA.record(id: record.id, scope: scope)
        XCTAssertEqual(beforeCrash?.status, .downloading)
        XCTAssertEqual(beforeCrash?.etag, "etag-1", "the response ETag is committed")
        XCTAssertEqual(beforeCrash?.partSize, testTotal, "the resolved size is committed")

        // Crash: the process dies mid-transfer. Close the store; the `.part`
        // and the `downloading` row survive on disk / in the database.
        await storeA.close()
        let closedA = await storeA.isClosed
        XCTAssertTrue(closedA)

        // --- Second process: reopen the same database and recover. ---
        let storeB = try SQLiteDownloadsStore(path: dbPath)
        let transportB = RecoveryTransport()
        // Queue the resume response BEFORE activating: activate pumps and
        // starts the transfer immediately, so the step must already be waiting.
        let tail = payload(6_000, byte: 0x42)
        await transportB.enqueue(facts: RangeResponseFacts(statusCode: 206,
                                                           contentRange: ContentRange(firstByte: 4_000,
                                                                                      lastByte: testTotal - 1,
                                                                                      total: testTotal)),
                                 chunks: [tail])
        let engineB = makeEngine(store: storeB, transport: transportB,
                                 fileSystem: fileSystem, root: root)
        await engineB.activate(scope: scope) // normalises + pumps

        // The row survived the reopen; recovery re-queues it from the .part
        // offset (the Range header below is the definitive proof of that).
        let recovered = try await storeB.record(id: record.id, scope: scope)
        XCTAssertNotNil(recovered, "the downloading row survives close + reopen")

        let completed = await waitFor({
            if let rec = try? await storeB.record(id: record.id, scope: activeScope) {
                return rec.status == .completed
            }
            return false
        })
        XCTAssertTrue(completed, "the recovered download should complete")

        // The resume request carries the on-disk offset + the persisted ETag.
        let requests = await transportB.requests()
        XCTAssertGreaterThanOrEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.headers["Range"], "bytes=4000-",
                       "recovery resumes from the .part length, not from zero")
        XCTAssertEqual(requests.first?.headers["If-Range"], "etag-1",
                       "the persisted ETag is advertised via If-Range")

        let final = try await storeB.record(id: record.id, scope: scope)
        XCTAssertEqual(final?.status, .completed)
        XCTAssertEqual(final?.byteCount, testTotal)
        XCTAssertNotNil(final?.sha256)
        let finalURL = DownloadPaths.resolve(root, relativePath: final!.relativePath!)
        XCTAssertEqual(fileSystem.size(at: finalURL), testTotal,
                       "the resumed file is head + tail, atomically renamed")
        XCTAssertFalse(fileSystem.exists(at: partURL), "the .part is gone after the rename")
        await storeB.close()
    }

    // MARK: - Completed row survives a restart

    func testCompletedDownloadRowSurvivesCloseAndReopen() async throws {
        let (dbPath, root) = makeWorkspace()
        let fileSystem = DefaultDownloadFileSystem()
        // Local copy so the @Sendable waitFor closures never capture `self`.
        let activeScope = scope

        let storeA = try SQLiteDownloadsStore(path: dbPath)
        let transportA = RecoveryTransport()
        let engineA = makeEngine(store: storeA, transport: transportA,
                                 fileSystem: fileSystem, root: root)
        await engineA.activate(scope: scope)

        let body = payload(Int(testTotal), byte: 0x41)
        await transportA.enqueue(facts: RangeResponseFacts(statusCode: 200,
                                                           contentLength: testTotal),
                                 chunks: [body])
        let record = try await engineA.enqueue(item: episode())

        let done = await waitFor({
            if let rec = try? await storeA.record(id: record.id, scope: activeScope) {
                return rec.status == .completed
            }
            return false
        })
        XCTAssertTrue(done, "the download should complete on the first process")
        await storeA.close()

        // Reopen: the completed row (with snapshot BLOB + hash) is intact and
        // the on-demand verification passes against the real file.
        let storeB = try SQLiteDownloadsStore(path: dbPath)
        let transportB = RecoveryTransport()
        let engineB = makeEngine(store: storeB, transport: transportB,
                                 fileSystem: fileSystem, root: root)
        await engineB.activate(scope: scope)

        let reopened = try await storeB.record(id: record.id, scope: scope)
        XCTAssertNotNil(reopened)
        XCTAssertEqual(reopened?.status, .completed)
        XCTAssertEqual(reopened?.byteCount, testTotal)
        XCTAssertEqual(reopened?.sha256, DownloadIntegrity.sha256Hex(of: body))
        XCTAssertEqual(reopened?.snapshot.resolvedPartKey, record.snapshot.resolvedPartKey,
                       "the immutable snapshot round-trips through the BLOB column")

        let verification = try await engineB.verify(id: record.id)
        XCTAssertTrue(verification.fileExists)
        XCTAssertTrue(verification.bytesMatch)
        XCTAssertTrue(verification.hashMatch)
        await storeB.close()
    }
}

/// Minimal scripted `DownloadTransferring` double for the SQLite recovery test.
/// Each `run` consumes the next queued step and replays it into the sink. An
/// `actor` so the async test method can `await` its queue/inspection methods.
actor RecoveryTransport: DownloadTransferring {
    struct Step {
        var facts: RangeResponseFacts
        var chunks: [Data]
        var hold: Bool
    }

    private var queue: [Step] = []
    private var recorded: [DownloadHTTPRequest] = []

    func enqueue(facts: RangeResponseFacts, chunks: [Data], hold: Bool = false) {
        queue.append(Step(facts: facts, chunks: chunks, hold: hold))
    }

    func requests() -> [DownloadHTTPRequest] { recorded }

    func run(_ request: DownloadHTTPRequest, sink: any DownloadSink) async throws {
        recorded.append(request)
        guard !queue.isEmpty else {
            throw TransferError.invalidResponse("no scripted step is queued")
        }
        let step = queue.removeFirst()
        let directive = try await sink.didReceiveResponse(facts: step.facts)
        switch directive {
        case .abort:
            return // the sink already recorded the outcome
        case .append, .restart:
            for chunk in step.chunks {
                try Task.checkCancellation()
                try await sink.didReceiveData(chunk)
            }
            if step.hold {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
            try await sink.didComplete()
        }
    }
}
