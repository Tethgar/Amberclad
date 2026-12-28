import XCTest
import PlexKit
@testable import DownloadsKit

/// Phase 6 Step 2: the snapshot captures everything offline playback needs
/// from a live item (PLAN §4.2) and survives the JSON BLOB round-trip.
final class DownloadSnapshotTests: XCTestCase {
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
            throw PlexAPIError.decoding("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    private func episode() throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/episode-crossing.json"))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    func testSnapshotDerivesEverythingFromItem() throws {
        let item = try episode()
        let snapshot = DownloadSnapshot(item: item, mediaIndex: 0, partIndex: 0,
                                        profile: "Original", serverName: "Living Room",
                                        policy: DownloadWatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3),
                                        capturedAt: 1_798_160_000, serverID: "server-1")

        // Streams/markers/chapters come from the item; the part coordinates
        // resolve tolerantly.
        XCTAssertEqual(snapshot.streams.count, try XCTUnwrap(item.firstMedia?.firstPart?.streams?.count))
        XCTAssertEqual(snapshot.markers.count, 2)
        XCTAssertEqual(snapshot.chapters.count, 7)
        XCTAssertEqual(snapshot.container, "mkv")
        XCTAssertEqual(snapshot.partCount, 1)
        XCTAssertEqual(snapshot.resolvedPartKey, item.firstMedia?.firstPart?.key)
        XCTAssertEqual(snapshot.partSize, item.firstMedia?.firstPart?.size)
        // Artwork keys ride from thumb/art; section falls back to the item.
        XCTAssertEqual(snapshot.posterKey, item.thumb)
        XCTAssertEqual(snapshot.backdropKey, item.art)
        XCTAssertEqual(snapshot.librarySectionID, item.librarySectionID)
        XCTAssertEqual(snapshot.serverID, "server-1")
        XCTAssertEqual(snapshot.serverName, "Living Room")
        XCTAssertEqual(snapshot.watchPolicy.thresholdPercent, 95)
        XCTAssertEqual(snapshot.watchPolicy.playedAtBehaviour, 3)
        XCTAssertEqual(snapshot.downloadedAt, 1_798_160_000)
        // The item itself is carried whole (title, summary, parent keys, …).
        XCTAssertEqual(snapshot.item, item)
    }

    func testExplicitPartKeyAndSizeWinOverItem() throws {
        let item = try episode()
        let snapshot = DownloadSnapshot(item: item, partKey: "/library/parts/999/refreshed/file.mkv",
                                        size: 3_000_000, profile: "Compatible (transcoded)",
                                        capturedAt: 42, serverID: "s")
        XCTAssertEqual(snapshot.resolvedPartKey, "/library/parts/999/refreshed/file.mkv")
        XCTAssertEqual(snapshot.partSize, 3_000_000)
        XCTAssertEqual(snapshot.profileLabel, "Compatible (transcoded)")
    }

    func testOutOfRangeIndicesFallBackTolerantly() throws {
        let item = try episode()
        let snapshot = DownloadSnapshot(item: item, mediaIndex: 5, partIndex: 9)
        XCTAssertNotNil(snapshot.container, "falls back to the first media/part")
        XCTAssertEqual(snapshot.partCount, max(1, item.firstMedia?.parts?.count ?? 1))
    }

    func testSnapshotRoundTripsThroughJSON() throws {
        let item = try episode()
        let original = DownloadSnapshot(item: item, mediaIndex: 0, partIndex: 0,
                                        profile: "Original", serverName: "Living Room",
                                        policy: DownloadWatchPolicy(thresholdPercent: 90, playedAtBehaviour: 3),
                                        capturedAt: 1_798_160_000, serverID: "server-1",
                                        posterRelativePath: "Amberclad/artwork/dl-1-poster.jpg",
                                        backdropRelativePath: "Amberclad/artwork/dl-1-backdrop.jpg")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DownloadSnapshot.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.item, item, "the whole item survives the BLOB round-trip")
        XCTAssertEqual(decoded.markers.count, 2)
        XCTAssertEqual(decoded.chapters.count, 7)
        XCTAssertNotNil(decoded.posterRelativePath)
    }

    func testMovieSnapshotCarriesVersionParts() throws {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/item-interstellar.json"))
        let movie = try XCTUnwrap(response.container.metadata?.first)
        let snapshot = DownloadSnapshot(item: movie, profile: "Original", capturedAt: 7, serverID: "s")
        XCTAssertNotNil(snapshot.resolvedPartKey)
        XCTAssertNotNil(snapshot.partSize)
        XCTAssertEqual(snapshot.partCount, max(1, movie.firstMedia?.parts?.count ?? 1))
        XCTAssertTrue(snapshot.streams.contains { $0.streamType == 2 }, "audio streams are captured")
    }
}
