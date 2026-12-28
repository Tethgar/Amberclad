import XCTest
import SQLite3
import PlexKit
import DownloadsKit
@testable import AmbercladStore

/// Phase 6 Step 3: `SQLiteDownloadsStore` against schema v2 — CRUD, scope
/// isolation, the unique (item, version, part, variant) constraint, section
/// queries, queue state, single-scope wipe, cross-scope id-collision safety,
/// and token-free database bytes (a token-shaped sentinel is run through the
/// shared PlexKit redactor before persisting).
final class DownloadStoreTests: XCTestCase {
    // A stable per-test temporary directory. XCTest creates one instance of
    // this class per test method, so the cache is fresh for every test;
    // caching (rather than recomputing on each access) keeps every access
    // inside one test pointed at the same directory.
    private var cachedTempDir: URL?

    private func tempDirectory() -> URL {
        if let cached = cachedTempDir { return cached }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-download-store-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        cachedTempDir = url
        return url
    }

    private func makeStore() throws -> SQLiteDownloadsStore {
        try SQLiteDownloadsStore(path: tempDirectory().appendingPathComponent("amberclad.sqlite").path)
    }

    private let scopeA = DownloadScope(serverID: "server-1", userID: "123456787")
    private let scopeB = DownloadScope(serverID: "server-2", userID: "123456787")

    private func item(ratingKey: String) throws -> PlexMetadata {
        try JSONDecoder().decode(PlexMetadata.self, from:
            Data(#"{"ratingKey":"\#(ratingKey)","title":"Test Item","librarySectionID":1}"#.utf8))
    }

    private func record(id: String, scope: DownloadScope, ratingKey: String,
                        partIndex: Int = 0, mediaIndex: Int = 0,
                        variant: DownloadVariant = .original,
                        sectionID: Int? = 1, updatedAt: Int = 100) throws -> DownloadRecord {
        DownloadRecord(id: id, scope: scope, ratingKey: ratingKey,
                           mediaType: "movie",
                           librarySectionID: sectionID,
                           title: "Test Item",
                           variant: variant, mediaIndex: mediaIndex, partIndex: partIndex,
                           partCount: 1, partKey: "/library/parts/\(ratingKey)/file.mkv",
                           partSize: 2_048, container: "mkv", profileLabel: "Original",
                           relativePath: "Test Item [\(ratingKey)] - Original.mkv",
                           tempRelativePath: "Amberclad/.partial/\(id).part",
                           status: .queued,
                           snapshot: DownloadSnapshot(item: try item(ratingKey: ratingKey),
                                                      profile: "Original", capturedAt: updatedAt,
                                                      serverID: scope.serverID),
                           createdAt: 50, updatedAt: updatedAt)
    }

    // MARK: - CRUD

    func testUpsertAndReadBack() async throws {
        let store = try makeStore()
        let record = try self.record(id: "dl-1", scope: scopeA, ratingKey: "1823")
        try await store.upsert(record)

        let fetched = try await store.record(id: "dl-1", scope: scopeA)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched, record, "the full row survives the round-trip")
        XCTAssertEqual(fetched?.snapshot.item.librarySectionID, 1)
        XCTAssertEqual(fetched?.partSize, 2_048)

        // Update in place (same id): status/paths/times change.
        var updated = record
        updated.status = .completed
        updated.byteCount = 2_048
        updated.sha256 = "deadbeef"
        updated.completedAt = 200
        updated.updatedAt = 200
        try await store.upsert(updated)
        let refetched = try await store.record(id: "dl-1", scope: scopeA)
        XCTAssertEqual(refetched?.status, .completed)
        XCTAssertEqual(refetched?.byteCount, 2_048)
        XCTAssertEqual(refetched?.sha256, "deadbeef")
        XCTAssertEqual(refetched?.completedAt, 200)
        // The snapshot stays the immutable enqueue capture.
        XCTAssertEqual(refetched?.snapshot.item, record.snapshot.item)
        await store.close()
    }

    func testRecordsOrderingAndFilters() async throws {
        let store = try makeStore()
        // Three records for one item (two parts + a compatible variant) plus
        // one in another section, with distinct updatedAt values.
        try await store.upsert(try record(id: "a", scope: scopeA, ratingKey: "1142", partIndex: 0, updatedAt: 100))
        try await store.upsert(try record(id: "b", scope: scopeA, ratingKey: "1142", partIndex: 1, updatedAt: 150))
        try await store.upsert(try record(id: "c", scope: scopeA, ratingKey: "1142", variant: .compatible, updatedAt: 120))
        try await store.upsert(try record(id: "d", scope: scopeA, ratingKey: "20082", sectionID: 2, updatedAt: 110))

        let all = try await store.records(scope: scopeA)
        XCTAssertEqual(all.map(\.id), ["b", "c", "d", "a"], "ordered updated_at DESC")

        let oneItem = try await store.records(scope: scopeA, ratingKey: "1142")
        XCTAssertEqual(Set(oneItem.map(\.id)), ["a", "b", "c"])

        let section1 = try await store.records(scope: scopeA, sectionID: 1)
        XCTAssertEqual(Set(section1.map(\.id)), ["a", "b", "c"])
        let section2 = try await store.records(scope: scopeA, sectionID: 2)
        XCTAssertEqual(section2.map(\.id), ["d"])
        let emptySection = try await store.records(scope: scopeA, sectionID: 99)
        XCTAssertTrue(emptySection.isEmpty)
        await store.close()
    }

    func testDelete() async throws {
        let store = try makeStore()
        // Two distinct parts of the same item (distinct unique tuples).
        try await store.upsert(try record(id: "dl-1", scope: scopeA, ratingKey: "1823", partIndex: 0))
        try await store.upsert(try record(id: "dl-2", scope: scopeA, ratingKey: "1823", partIndex: 1))
        try await store.delete(id: "dl-1", scope: scopeA)
        let remaining = try await store.records(scope: scopeA)
        XCTAssertEqual(remaining.map(\.id), ["dl-2"])
        // Deleting a missing id is a no-op, not an error.
        try await store.delete(id: "nope", scope: scopeA)
        let gone = try await store.record(id: "dl-1", scope: scopeA)
        XCTAssertNil(gone)
        await store.close()
    }

    // MARK: - Scope isolation

    func testScopesAreIsolated() async throws {
        let store = try makeStore()
        // `id` is a global primary key (download ids are UUIDs in practice),
        // so each scope gets its own id; the SAME item still downloads
        // independently per scope, which is what isolation means here.
        try await store.upsert(try record(id: "id-a", scope: scopeA, ratingKey: "1823"))
        try await store.upsert(try record(id: "id-b", scope: scopeB, ratingKey: "1823"))

        let a = try await store.records(scope: scopeA)
        let b = try await store.records(scope: scopeB)
        XCTAssertEqual(a.count, 1)
        XCTAssertEqual(b.count, 1)
        let fromA = try await store.record(id: "id-a", scope: scopeA)
        let fromB = try await store.record(id: "id-b", scope: scopeB)
        XCTAssertEqual(fromA?.scope, scopeA)
        XCTAssertEqual(fromB?.scope, scopeB)
        // A delete scoped to A leaves B's row alone.
        try await store.delete(id: "id-a", scope: scopeA)
        let goneFromA = try await store.record(id: "id-a", scope: scopeA)
        XCTAssertNil(goneFromA)
        let stillInB = try await store.records(scope: scopeB)
        XCTAssertEqual(stillInB.count, 1)
        await store.close()
    }

    // MARK: - Unique constraint

    func testUniqueItemVersionPartVariant() async throws {
        let store = try makeStore()
        // Same (rating_key, media_index, part_index, variant) under a
        // different id violates idx_downloads_unique.
        try await store.upsert(try record(id: "dl-1", scope: scopeA, ratingKey: "1142"))
        do {
            try await store.upsert(try record(id: "dl-2", scope: scopeA, ratingKey: "1142"))
            XCTFail("expected a constraint error for the duplicate tuple")
        } catch let error as StoreError {
            guard case StoreError.sqlite = error else {
                XCTFail("expected a constraint error, got \(error)")
                await store.close()
                return
            }
        }
        // The original row is untouched by the failed write.
        let afterConflict = try await store.records(scope: scopeA)
        XCTAssertEqual(afterConflict.count, 1)
        // A different part index, variant, or media version is a distinct row.
        try await store.upsert(try record(id: "dl-3", scope: scopeA, ratingKey: "1142", partIndex: 1))
        try await store.upsert(try record(id: "dl-4", scope: scopeA, ratingKey: "1142", variant: .compatible))
        try await store.upsert(try record(id: "dl-5", scope: scopeA, ratingKey: "1142", mediaIndex: 1))
        let distinct = try await store.records(scope: scopeA)
        XCTAssertEqual(distinct.count, 4,
                       "dl-1 plus the three distinct part/variant/version rows; dl-2 was rejected")
        // The same tuple in another scope is fine.
        try await store.upsert(try record(id: "dl-6", scope: scopeB, ratingKey: "1142"))
        let inB = try await store.records(scope: scopeB)
        XCTAssertEqual(inB.count, 1)
        await store.close()
    }

    // MARK: - Queue state

    func testQueueStatePerScope() async throws {
        let store = try makeStore()
        let initial = try await store.queueState(scope: scopeA)
        XCTAssertNil(initial)
        try await store.setQueueState(DownloadQueueState(queueID: "queue-1", updatedAt: 100), scope: scopeA)
        let first = try await store.queueState(scope: scopeA)
        XCTAssertEqual(first?.queueID, "queue-1")
        // Updating replaces.
        try await store.setQueueState(DownloadQueueState(queueID: "queue-2", updatedAt: 200), scope: scopeA)
        let updatedState = try await store.queueState(scope: scopeA)
        XCTAssertEqual(updatedState?.queueID, "queue-2")
        XCTAssertEqual(updatedState?.updatedAt, 200)
        // Other scopes are unaffected.
        let otherScope = try await store.queueState(scope: scopeB)
        XCTAssertNil(otherScope)
        // Clearing removes; clearing again is a no-op.
        try await store.setQueueState(nil, scope: scopeA)
        let cleared = try await store.queueState(scope: scopeA)
        XCTAssertNil(cleared)
        try await store.setQueueState(nil, scope: scopeA)
        let stillCleared = try await store.queueState(scope: scopeA)
        XCTAssertNil(stillCleared)
        await store.close()
    }

    // MARK: - Wipe

    func testWipeOnlyOneScope() async throws {
        let store = try makeStore()
        try await store.upsert(try record(id: "a1", scope: scopeA, ratingKey: "1142"))
        try await store.upsert(try record(id: "a2", scope: scopeA, ratingKey: "1823"))
        try await store.upsert(try record(id: "b1", scope: scopeB, ratingKey: "1142"))
        try await store.setQueueState(DownloadQueueState(queueID: "q", updatedAt: 1), scope: scopeA)
        try await store.setQueueState(DownloadQueueState(queueID: "q", updatedAt: 1), scope: scopeB)

        let result = try await store.wipeScope(scopeA)
        XCTAssertEqual(result.scope, scopeA)
        XCTAssertEqual(result.rows, 2)
        // The wiped scope's queue state is gone too (recreated on next enqueue).
        let wipedQueue = try await store.queueState(scope: scopeA)
        XCTAssertNil(wipedQueue)
        // The other scope is untouched, rows and queue state alike.
        let remainingB = try await store.records(scope: scopeB)
        XCTAssertEqual(remainingB.count, 1)
        let queueB = try await store.queueState(scope: scopeB)
        XCTAssertEqual(queueB?.queueID, "q")
        // Wiping an empty scope reports zero.
        let again = try await store.wipeScope(scopeA)
        XCTAssertEqual(again.rows, 0)
        await store.close()
    }

    // MARK: - Cross-scope id collision

    /// Phase 6 fix round (verifier Minor 2): a same-`id` row in another scope
    /// must not be moved or overwritten by an upsert. `id` is a global primary
    /// key, so the `ON CONFLICT(id)` update is guarded on `server_id`/`user_uuid`;
    /// a cross-scope collision is a no-op that leaves the other scope's row intact.
    func testCrossScopeIdCollisionCannotMoveOrOverwrite() async throws {
        let store = try makeStore()
        // Scope A owns id "dl-shared" (ratingKey 1823).
        try await store.upsert(try self.record(id: "dl-shared", scope: scopeA, ratingKey: "1823", updatedAt: 100))

        // Scope B attempts to upsert a DIFFERENT record under the SAME id.
        try await store.upsert(try self.record(id: "dl-shared", scope: scopeB, ratingKey: "9999", updatedAt: 200))

        // Scope A's row is untouched: still A's scope and rating key.
        let a = try await store.record(id: "dl-shared", scope: scopeA)
        XCTAssertEqual(a?.scope, scopeA)
        XCTAssertEqual(a?.ratingKey, "1823", "scope A's row was not moved or overwritten")

        // Scope B did not steal the row (the guarded update was a no-op).
        let b = try await store.record(id: "dl-shared", scope: scopeB)
        XCTAssertNil(b, "a cross-scope id collision must not create or move a row into scope B")

        // Scope A is still updatable in its own scope.
        var updatedA = try XCTUnwrap(a)
        updatedA.status = .completed
        updatedA.updatedAt = 300
        try await store.upsert(updatedA)
        let refetched = try await store.record(id: "dl-shared", scope: scopeA)
        XCTAssertEqual(refetched?.status, .completed)
        await store.close()
    }

    // MARK: - Token-free bytes

    /// Phase 6 fix round (verifier Minor 1) — made real: a token-shaped
    /// sentinel (the shape a leaky transport would embed) is run through the
    /// shared `PlexRedactor`, the redacted result is persisted into a fully
    /// populated row, and the database bytes stay sentinel-free while the
    /// redacted message round-trips faithfully.
    func testDatabaseBytesContainNoTokenSentinel() async throws {
        let tokenSentinel = "TOKEN-SENTINEL-9f3c2a7e-NEVER-PERSIST"
        // The shape a leaky transport would embed: a bearer token in a query.
        let leakyMessage = "GET /library/metadata/1823 failed: X-Plex-Token=\(tokenSentinel)"
        // Run it through the real redaction primitive before persisting.
        let redacted = PlexRedactor.redact(leakyMessage)
        XCTAssertFalse(redacted.contains(tokenSentinel),
                       "the redactor must strip a token-shaped sentinel")
        let store = try makeStore()
        var populated = try self.record(id: "dl-1", scope: scopeA, ratingKey: "1823")
        populated.errorMessage = redacted
        populated.etag = "W/\"stable\""
        populated.sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        populated.status = .failed
        populated.failureKind = .restricted
        try await store.upsert(populated)
        await store.close()

        let sentinelData = Data(tokenSentinel.utf8)
        let databasePath = tempDirectory().appendingPathComponent("amberclad.sqlite").path
        var scanned = 0
        for candidate in [databasePath, databasePath + "-wal", databasePath + "-shm"] {
            guard FileManager.default.fileExists(atPath: candidate) else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: candidate))
            scanned += 1
            XCTAssertNil(bytes.range(of: sentinelData),
                         "token sentinel found in \(URL(fileURLWithPath: candidate).lastPathComponent)")
        }
        XCTAssertGreaterThanOrEqual(scanned, 1, "at least the database file itself was scanned")
        // The redacted message itself round-trips (the store is faithful).
        let reopened = try makeStore()
        let fetched = try await reopened.record(id: "dl-1", scope: scopeA)
        XCTAssertEqual(fetched?.errorMessage, redacted)
        XCTAssertEqual(fetched?.failureKind, .restricted)
        await reopened.close()
    }

    // MARK: - Closed store

    func testClosedStoreSurfacesMisuse() async throws {
        let store = try makeStore()
        await store.close()
        do {
            _ = try await store.records(scope: scopeA)
            XCTFail("expected a misuse error from the closed store")
        } catch let error as StoreError {
            guard case StoreError.sqlite(let code, _) = error else {
                XCTFail("expected misuse, got \(error)")
                return
            }
            XCTAssertEqual(code, SQLITE_MISUSE)
        }
    }
}
