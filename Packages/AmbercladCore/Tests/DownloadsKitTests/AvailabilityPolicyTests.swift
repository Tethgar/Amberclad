import XCTest
import PlexKit
@testable import DownloadsKit

/// Phase 6 Step 9: availability reconciliation. The pure `mapEntitlementOutcome`
/// decides what a reconnect's full-item sweep means for a completed download;
/// `updateAvailability` applies the decision. Reconciliation only annotates —
/// it never deletes a row or a file (deletion is always an explicit user
/// action). These tests pin both halves of that contract.
final class AvailabilityPolicyTests: XCTestCase {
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

    private func episode() throws -> PlexMetadata {
        let url = repoRoot.appendingPathComponent("docs/phase-0/fixtures/episode-crossing.json")
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: try Data(contentsOf: url))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    // MARK: - Pure mapping (the sweep's decision table)

    func test404MapsToRemoteRemoved() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 404, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .remoteRemoved)
    }

    func test403And401MapToRestricted() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 403, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .restricted)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 401, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .restricted)
    }

    func testEtagChangeMapsToSourceChanged() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 100, etagChanged: true),
                       .sourceChanged, "a changed validator means the source bytes changed")
    }

    func testSizeChangeMapsToSourceChanged() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 200, etagChanged: false),
                       .sourceChanged)
    }

    func testMatchedSuccessMapsToOK() {
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: 100, etagChanged: false),
                       .ok)
    }

    func testUnknownSizesAreOKNotChanged() {
        // A size we never captured (or the server did not report) is not
        // evidence of a change — absence never downgrades availability.
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .ok)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 200, expectedSize: 100,
                                                            observedSize: nil, etagChanged: false),
                       .ok)
    }

    func testOtherStatusesMapToUnknown() {
        // Anything else (5xx, 429, a non-HTTP result) leaves availability alone.
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 500, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .unknown)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 429, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .unknown)
        XCTAssertEqual(DownloadEngine.mapEntitlementOutcome(statusCode: 0, expectedSize: nil,
                                                            observedSize: nil, etagChanged: false),
                       .unknown)
    }

    // MARK: - Application annotates; it never deletes

    func testUpdateAvailabilityAnnotatesRecordAndKeepsFile() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        // Inline engine construction (mirrors DownloadEngineTests.makeEngine).
        let root = rootURL
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
        let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource = { req in
            stub.resolve(req)
        }
        let engine = DownloadEngine(store: store, transport: transport, fileSystem: fs,
                                    rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                                    now: { 1_000 }, sleep: { _ in })
        await engine.activate(scope: scope)

        let body = Data(repeating: 0x41, count: Int(testTotal))
        transport.enqueueStep(facts: RangeResponseFacts(statusCode: 200, contentLength: testTotal),
                              chunks: [body])
        let record = try await engine.enqueue(item: try episode())

        // Settle deterministically until the download completes.
        var completed: DownloadRecord?
        for _ in 0..<600 {
            if let r = try? await store.record(id: record.id, scope: scope), r.status == .completed {
                completed = r
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let finished = try XCTUnwrap(completed, "the download should complete")
        let finalPath = DownloadPaths.resolve(rootURL, relativePath: finished.relativePath!)
        XCTAssertTrue(fs.exists(at: finalPath), "the completed file exists before reconciliation")

        // A 404-style outcome annotates the row and leaves the file in place.
        try await engine.updateAvailability(id: record.id, availability: .remoteRemoved)
        let after = try await store.record(id: record.id, scope: scope)
        XCTAssertNotNil(after, "reconciliation never deletes the row")
        XCTAssertEqual(after?.availability, .remoteRemoved)
        XCTAssertFalse(after!.isPlayable, "a remote-removed download is no longer playable offline")
        XCTAssertTrue(fs.exists(at: finalPath), "reconciliation never deletes the file")

        // A later successful sweep restores availability without touching bytes.
        try await engine.updateAvailability(id: record.id, availability: .ok)
        let restored = try await store.record(id: record.id, scope: scope)
        XCTAssertEqual(restored?.availability, .ok)
        XCTAssertTrue(restored!.isPlayable)
        XCTAssertEqual(restored?.byteCount, testTotal, "the validated bytes are untouched")
        XCTAssertTrue(fs.exists(at: finalPath))
    }

    func testUpdateAvailabilityMissingRecordThrowsItemNotFound() async throws {
        let store = InMemoryDownloadsStore()
        let fs = FakeFileSystem()
        let transport = ScriptedDownloadTransport()
        let stub = ResolveStub(url: URL(string: "https://server.test/parts/file.mkv")!,
                               expectedSize: testTotal)
        let root = rootURL
        let artwork: @Sendable (DownloadArtworkRequest) async -> ArtworkBytes? = { _ in nil }
        let rootProvider: @Sendable (DownloadRootKind) -> URL? = { _ in root }
        let resolve: @Sendable (DownloadResolveRequest) async throws -> ResolvedDownloadSource = { req in
            stub.resolve(req)
        }
        let engine = DownloadEngine(store: store, transport: transport, fileSystem: fs,
                                    rootProvider: rootProvider, resolve: resolve, artwork: artwork,
                                    now: { 1_000 }, sleep: { _ in })
        await engine.activate(scope: scope)
        do {
            try await engine.updateAvailability(id: "no-such-id", availability: .ok)
            XCTFail("expected itemNotFound for an unknown id")
        } catch let error as DownloadError {
            guard case .itemNotFound = error else {
                return XCTFail("expected itemNotFound, got \(error)")
            }
        }
    }
}
