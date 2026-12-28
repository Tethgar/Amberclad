import XCTest
import PlexKit
@testable import DownloadsKit

/// Phase 6 Step 2: the download models survive JSON round-trips with stable
/// wire values (the schema-v2 store maps these columns 1:1).
final class DownloadModelsCodableTests: XCTestCase {
    private let scope = DownloadScope(serverID: "server-1", userID: "123456787")

    private func item() throws -> PlexMetadata {
        // PlexMetadata's memberwise init is internal to PlexKit; tests build
        // items by decoding, exactly as the app does.
        try JSONDecoder().decode(PlexMetadata.self, from: Data(#"{"ratingKey":"1142","title":"The Crossing"}"#.utf8))
    }

    private func snapshot() throws -> DownloadSnapshot {
        DownloadSnapshot(item: try item(),
                         mediaIndex: 0, partIndex: 0,
                         partKey: "/library/parts/3491/file.mkv", size: 2_573_627,
                         profile: "Original", serverName: "Living Room",
                         policy: DownloadWatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3),
                         capturedAt: 1_798_160_000, serverID: "server-1")
    }

    private func record() throws -> DownloadRecord {
        DownloadRecord(id: "dl-1", scope: scope, ratingKey: "1142",
                       mediaType: "episode", title: "The Crossing",
                       seriesTitle: "Enterprise", episodeCode: "S1 · E1",
                       year: 2022, durationMS: 2_573_627,
                       variant: .original, partCount: 1,
                       partKey: "/library/parts/3491/file.mkv", partSize: 2_573_627,
                       container: "mkv", profileLabel: "Original",
                       relativePath: "Enterprise (2022) [1142] - Original.mkv",
                       tempRelativePath: "Amberclad/.partial/dl-1.part",
                       byteCount: 2_573_627, sha256: "abc123",
                       etag: "W/\"etag-1\"", lastModified: "Wed, 25 Nov 2026 00:00:00 GMT",
                       status: .completed, availability: .ok,
                       snapshot: try snapshot(),
                       createdAt: 1_798_150_000, startedAt: 1_798_150_010,
                       completedAt: 1_798_160_000, updatedAt: 1_798_160_000)
    }

    func testRecordRoundTripsThroughJSON() throws {
        let original = try record()
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DownloadRecord.self, from: data)
        XCTAssertEqual(decoded, original)
        // The snapshot survives with its item.
        XCTAssertEqual(decoded.snapshot.item.ratingKey, "1142")
        XCTAssertEqual(decoded.snapshot.watchPolicy.thresholdPercent, 95)
    }

    func testEnumWireValuesAreStable() throws {
        // The SQLite store and the UI persist these raw values; changing one
        // silently orphans existing rows.
        XCTAssertEqual(DownloadStatus.queued.rawValue, "queued")
        XCTAssertEqual(DownloadStatus.downloading.rawValue, "downloading")
        XCTAssertEqual(DownloadStatus.paused.rawValue, "paused")
        XCTAssertEqual(DownloadStatus.completed.rawValue, "completed")
        XCTAssertEqual(DownloadStatus.failed.rawValue, "failed")
        XCTAssertEqual(DownloadVariant.original.rawValue, "original")
        XCTAssertEqual(DownloadVariant.compatible.rawValue, "compatible")
        XCTAssertEqual(DownloadAvailability.unknown.rawValue, "unknown")
        XCTAssertEqual(DownloadAvailability.remoteRemoved.rawValue, "remoteRemoved")
        XCTAssertEqual(DownloadAvailability.sourceChanged.rawValue, "sourceChanged")
        XCTAssertEqual(DownloadFailureKind.diskFull.rawValue, "diskFull")
        XCTAssertEqual(DownloadFailureKind.permissionDenied.rawValue, "permissionDenied")
        XCTAssertEqual(DownloadFailureKind.sizeMismatch.rawValue, "sizeMismatch")
        XCTAssertEqual(DownloadRootKind.container.rawValue, "container")
        XCTAssertEqual(DownloadRootKind.custom.rawValue, "custom")
        // Decoding an unknown-but-legal value works; garbage does not decode.
        XCTAssertEqual(try JSONDecoder().decode(DownloadStatus.self, from: Data("\"paused\"".utf8)), .paused)
        XCTAssertThrowsError(try JSONDecoder().decode(DownloadStatus.self, from: Data("\"exploded\"".utf8)))
    }

    func testScopeAndQueueStateRoundTrip() throws {
        let state = DownloadQueueState(queueID: "queue-77", updatedAt: 1_798_160_000)
        let decoded = try JSONDecoder().decode(DownloadQueueState.self,
                                               from: try JSONEncoder().encode(state))
        XCTAssertEqual(decoded, state)
        let decodedScope = try JSONDecoder().decode(DownloadScope.self,
                                                    from: try JSONEncoder().encode(scope))
        XCTAssertEqual(decodedScope, scope)
        // DownloadWipeResult is a transient engine result, not a persisted
        // model — no Codable requirement.
        let wipe = DownloadWipeResult(scope: scope, rows: 3)
        XCTAssertEqual(wipe.rows, 3)
        XCTAssertEqual(wipe.scope, scope)
    }

    func testFailureKindClassificationAndMessages() {
        XCTAssertTrue(DownloadFailureKind.network.isTransient)
        XCTAssertTrue(DownloadFailureKind.serverError.isTransient)
        XCTAssertTrue(DownloadFailureKind.diskFull.isTransient)
        XCTAssertFalse(DownloadFailureKind.auth.isTransient)
        XCTAssertFalse(DownloadFailureKind.sizeMismatch.isTransient)
        XCTAssertFalse(DownloadFailureKind.remoteRemoved.isTransient)
        XCTAssertFalse(DownloadFailureKind.permissionDenied.isTransient)
        XCTAssertFalse(DownloadFailureKind.restricted.isTransient)
        // Messages are redacted and actionable; no URLs or tokens.
        for kind in [DownloadFailureKind.diskFull, .permissionDenied, .sizeMismatch, .auth,
                     .restricted, .remoteRemoved, .network, .serverError] {
            let message = kind.userMessage
            XCTAssertFalse(message.isEmpty)
            XCTAssertFalse(message.contains("http"))
            XCTAssertFalse(message.contains("token"))
        }
        XCTAssertEqual(DownloadVariant.compatible.label, "Compatible (transcoded)")
    }

    func testProgressFraction() {
        XCTAssertNil(DownloadProgress(receivedBytes: 500).fraction, "no total → no fraction")
        XCTAssertEqual(DownloadProgress(receivedBytes: 500, totalBytes: 1_000).fraction, 0.5)
        XCTAssertEqual(DownloadProgress(receivedBytes: 1_500, totalBytes: 1_000).fraction, 1.0,
                       "clamped at 1")
        XCTAssertNil(DownloadProgress(receivedBytes: 0, totalBytes: 0).fraction)
    }

    func testErrorDescriptionsAreRedacted() {
        let errors: [DownloadError] = [
            .insufficientSpace(required: 100, available: 50),
            .sizeMismatch(expected: 100, observed: 90),
            .itemNotFound(id: "dl-1"),
            .invalidTransition(status: .completed, attempted: "pause"),
            .storeFailure("database is locked"),
            .transferFailure("connection reset"),
            .queueFailure("queue is full"),
        ]
        for error in errors {
            let description = error.localizedDescription
            XCTAssertFalse(description.isEmpty)
            XCTAssertFalse(description.contains("http"))
            XCTAssertFalse(description.contains("token"))
        }
    }
}
