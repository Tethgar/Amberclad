import XCTest
@testable import DownloadsKit

/// Phase 6 Step 2: preference defaults and bounds (PLAN §10: Compatible
/// stays off until the live probe pass captures fixtures).
final class DownloadPreferencesTests: XCTestCase {
    func testDefaults() {
        let prefs = DownloadPreferences()
        XCTAssertEqual(prefs.defaultVariant, .original)
        XCTAssertFalse(prefs.compatibleEnabled, "Compatible is default-off")
        XCTAssertTrue(prefs.autoResumeOnLaunch)
        XCTAssertEqual(prefs.maxConcurrent, 2)
    }

    func testConcurrentIsClampedTo1Through3() {
        XCTAssertEqual(DownloadPreferences(maxConcurrent: 0).maxConcurrent, 1)
        XCTAssertEqual(DownloadPreferences(maxConcurrent: -5).maxConcurrent, 1)
        XCTAssertEqual(DownloadPreferences(maxConcurrent: 2).maxConcurrent, 2)
        XCTAssertEqual(DownloadPreferences(maxConcurrent: 3).maxConcurrent, 3)
        XCTAssertEqual(DownloadPreferences(maxConcurrent: 9).maxConcurrent, 3)
        XCTAssertEqual(DownloadPreferences(maxConcurrent: 1_000).maxConcurrent, 3)
    }

    func testVariantSelection() {
        let compatible = DownloadPreferences(defaultVariant: .compatible, compatibleEnabled: true)
        XCTAssertEqual(compatible.defaultVariant, .compatible)
        XCTAssertTrue(compatible.compatibleEnabled)
        // The default variant never silently becomes compatible.
        XCTAssertEqual(DownloadPreferences(compatibleEnabled: true).defaultVariant, .original)
    }

    func testAutoResumeToggle() {
        XCTAssertFalse(DownloadPreferences(autoResumeOnLaunch: false).autoResumeOnLaunch)
    }

    func testRoundTripsThroughJSON() throws {
        let original = DownloadPreferences(defaultVariant: .compatible,
                                           compatibleEnabled: true,
                                           autoResumeOnLaunch: false,
                                           maxConcurrent: 3)
        let decoded = try JSONDecoder().decode(DownloadPreferences.self,
                                               from: try JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
    }
}
