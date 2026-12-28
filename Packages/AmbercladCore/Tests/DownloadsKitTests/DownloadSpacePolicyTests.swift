import XCTest
@testable import DownloadsKit

/// Phase 6 Step 2: disk-space admission arithmetic.
final class DownloadSpacePolicyTests: XCTestCase {
    func testMarginIsApplied() {
        let required = DownloadSpacePolicy.requiredBytes(remainingBytes: 1_000)
        XCTAssertEqual(required, 1_000 + DownloadSpacePolicy.marginBytes)
        XCTAssertEqual(DownloadSpacePolicy.marginBytes, 64 * 1_024 * 1_024)
    }

    func testSufficientAndInsufficient() {
        XCTAssertTrue(DownloadSpacePolicy.isSufficient(remainingBytes: 1_000,
                                                       availableBytes: 1_000 + DownloadSpacePolicy.marginBytes))
        XCTAssertFalse(DownloadSpacePolicy.isSufficient(remainingBytes: 1_000,
                                                        availableBytes: 1_000 + DownloadSpacePolicy.marginBytes - 1))
        // Exactly-at-the-line passes (>=).
        XCTAssertTrue(DownloadSpacePolicy.isSufficient(remainingBytes: 0,
                                                       availableBytes: DownloadSpacePolicy.marginBytes))
    }

    func testShortfallMath() {
        XCTAssertNil(DownloadSpacePolicy.shortfall(remainingBytes: 100,
                                                   availableBytes: 100 + DownloadSpacePolicy.marginBytes))
        let shortfall = DownloadSpacePolicy.shortfall(remainingBytes: 100,
                                                      availableBytes: 50)
        XCTAssertEqual(shortfall, 100 + DownloadSpacePolicy.marginBytes - 50)
    }

    func testZeroRemainingStillRequiresMargin() {
        // Even a "0 bytes left" record reserves the margin (defensive; the
        // engine never enqueues zero-byte payloads, but the check must not
        // pass with an empty disk).
        XCTAssertTrue(DownloadSpacePolicy.isSufficient(remainingBytes: 0,
                                                       availableBytes: DownloadSpacePolicy.marginBytes))
        XCTAssertFalse(DownloadSpacePolicy.isSufficient(remainingBytes: 0, availableBytes: 0))
    }
}
