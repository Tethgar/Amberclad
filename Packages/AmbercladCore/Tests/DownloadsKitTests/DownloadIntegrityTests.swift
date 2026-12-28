import XCTest
import CryptoKit
@testable import DownloadsKit

/// Phase 6 Step 2: SHA-256 capture (known vectors, streaming == one-shot)
/// and file verification (size/hash/tamper/missing).
final class DownloadIntegrityTests: XCTestCase {
    private var tempDir: URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-integrity-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testKnownSHA256Vectors() {
        // NIST vectors.
        XCTAssertEqual(DownloadIntegrity.sha256Hex(of: Data()),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(DownloadIntegrity.sha256Hex(of: Data("abc".utf8)),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testStreamingHasherMatchesOneShot() {
        let payload = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 & 0xFF) })
        var hasher = DownloadIntegrity.Hasher()
        // Feed in awkward chunk sizes.
        var offset = 0
        while offset < payload.count {
            let end = min(offset + 7_777, payload.count)
            hasher.update(payload.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertEqual(hasher.finish(), DownloadIntegrity.sha256Hex(of: payload))
    }

    func testVerifyPassesForIntactFile() throws {
        let file = tempDir.appendingPathComponent("movie.mkv")
        let payload = Data(repeating: 0x41, count: 300_000)
        try payload.write(to: file)
        let result = DownloadIntegrity.verify(fileURL: file,
                                              expectedBytes: Int64(payload.count),
                                              expectedSHA256: DownloadIntegrity.sha256Hex(of: payload))
        XCTAssertTrue(result.fileExists)
        XCTAssertTrue(result.bytesMatch)
        XCTAssertTrue(result.hashMatch)
        XCTAssertFalse(result.hashComparisonSkipped)
        XCTAssertTrue(result.isVerified)
        XCTAssertEqual(result.actualBytes, 300_000)
    }

    func testVerifyDetectsTamper() throws {
        let file = tempDir.appendingPathComponent("movie.mkv")
        let payload = Data(repeating: 0x41, count: 1000)
        try payload.write(to: file)
        var tampered = payload
        tampered[0] = 0x42
        // Size matches, hash does not.
        let result = DownloadIntegrity.verify(fileURL: file,
                                              expectedBytes: Int64(payload.count),
                                              expectedSHA256: DownloadIntegrity.sha256Hex(of: tampered))
        XCTAssertFalse(result.hashMatch)
        XCTAssertFalse(result.isVerified)
        // And the intact file against a wrong expectation:
        let wrongSize = DownloadIntegrity.verify(fileURL: file, expectedBytes: 999, expectedSHA256: nil)
        XCTAssertFalse(wrongSize.bytesMatch)
        XCTAssertFalse(wrongSize.isVerified)
        XCTAssertTrue(wrongSize.hashComparisonSkipped)
    }

    func testVerifyMissingFile() {
        let missing = tempDir.appendingPathComponent("nope.mkv")
        let result = DownloadIntegrity.verify(fileURL: missing, expectedBytes: 10, expectedSHA256: "abc")
        XCTAssertFalse(result.fileExists)
        XCTAssertFalse(result.isVerified)
        XCTAssertNil(result.computedSHA256)
    }

    func testVerifyLargeFileStreams() throws {
        // 3 MiB: exercises the chunked read loop.
        let file = tempDir.appendingPathComponent("big.mkv")
        var payload = Data()
        var seed: UInt32 = 0x1234_5678
        while payload.count < 3 * 1_024 * 1_024 {
            // LCG-ish filler, deterministic.
            seed = seed &* 1_664_525 &+ 1_013_904_223
            payload.append(Data([UInt8(truncatingIfNeeded: seed >> 24), UInt8(truncatingIfNeeded: seed >> 16),
                                 UInt8(truncatingIfNeeded: seed >> 8), UInt8(truncatingIfNeeded: seed)]))
        }
        try payload.write(to: file)
        let result = DownloadIntegrity.verify(fileURL: file,
                                              expectedBytes: Int64(payload.count),
                                              expectedSHA256: DownloadIntegrity.sha256Hex(of: payload))
        XCTAssertTrue(result.isVerified)
        XCTAssertEqual(result.actualBytes, Int64(payload.count))
    }

    func testHashIsStableAcrossProcessFormatting() {
        // Digests are lowercase hex of fixed length.
        let digest = DownloadIntegrity.sha256Hex(of: Data("amberclad".utf8))
        XCTAssertEqual(digest.count, 64)
        XCTAssertEqual(digest, digest.lowercased())
        XCTAssertTrue(digest.allSatisfy { $0.isHexDigit })
    }
}
