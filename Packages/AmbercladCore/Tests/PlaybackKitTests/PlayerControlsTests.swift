import Foundation
import XCTest
@testable import PlaybackKit

/// Gap increment track Step 1 (user-approved 2026-12-30): Up Next autoplay
/// preference, preferred subtitle language, persisted volume, and the pure
/// playback-rate option model behind the chrome speed menu.
final class PlayerControlsTests: XCTestCase {

    // MARK: - PlayerPreferences new fields

    func testNewPreferenceDefaults() {
        let prefs = PlayerPreferences()
        XCTAssertTrue(prefs.upNextAutoplayEnabled)
        XCTAssertEqual(prefs.volume, 1.0)
        XCTAssertNil(prefs.preferredSubtitleLanguage)
    }

    func testDecodeAbsentPayloadYieldsDefaults() {
        let prefs = PlayerPreferences.decode(from: Data())
        XCTAssertEqual(prefs, .defaults)
    }

    func testTolerantDecodeFallsBackPerField() {
        // Wrong types for every new field; an intact old field still applies.
        let json = #"{"upNextAutoplayEnabled": "yes", "preferredSubtitleLanguage": 42, "volume": "loud", "subtitleScale": 1.4}"#
        let prefs = PlayerPreferences.decode(from: json.data(using: .utf8)!)
        XCTAssertTrue(prefs.upNextAutoplayEnabled)
        XCTAssertNil(prefs.preferredSubtitleLanguage)
        XCTAssertEqual(prefs.volume, 1.0)
        XCTAssertEqual(prefs.subtitleScale, 1.4)
    }

    func testLanguageNormalization() {
        let prefs = PlayerPreferences.decode(
            from: #"{"preferredSubtitleLanguage": "  EN "}"#.data(using: .utf8)!)
        XCTAssertEqual(prefs.preferredSubtitleLanguage, "en")
        let blank = PlayerPreferences.decode(
            from: #"{"preferredSubtitleLanguage": "   "}"#.data(using: .utf8)!)
        XCTAssertNil(blank.preferredSubtitleLanguage)
    }

    func testVolumeClamps() {
        let high = PlayerPreferences.decode(from: #"{"volume": 5}"#.data(using: .utf8)!)
        XCTAssertEqual(high.volume, 1.0)
        let low = PlayerPreferences.decode(from: #"{"volume": -2}"#.data(using: .utf8)!)
        XCTAssertEqual(low.volume, 0.0)
        // 1e999 decodes as +infinity: not finite → default.
        let infinite = PlayerPreferences.decode(from: #"{"volume": 1e999}"#.data(using: .utf8)!)
        XCTAssertEqual(infinite.volume, 1.0)
    }

    func testRoundTrip() throws {
        var prefs = PlayerPreferences.defaults
        prefs.upNextAutoplayEnabled = false
        prefs.preferredSubtitleLanguage = "fr"
        prefs.volume = 0.35
        let data = try JSONEncoder().encode(prefs)
        XCTAssertEqual(PlayerPreferences.decode(from: data), prefs)
    }

    // MARK: - PlaybackRates

    func testSupportedSizingAndFloor() {
        XCTAssertEqual(PlaybackRates.supported(maxRate: 2.0), PlaybackRates.standard)
        XCTAssertEqual(PlaybackRates.supported(maxRate: 3.0), PlaybackRates.standard)
        XCTAssertEqual(PlaybackRates.supported(maxRate: 1.0), [0.25, 0.5, 0.75, 1.0])
        // A degenerate cap never yields an empty menu.
        XCTAssertEqual(PlaybackRates.supported(maxRate: 0.1), [PlaybackRates.normal])
    }

    func testClamp() {
        XCTAssertEqual(PlaybackRates.clamp(3.0, maxRate: 2.0), 2.0)
        XCTAssertEqual(PlaybackRates.clamp(0.1, maxRate: 2.0), 0.25)
        XCTAssertEqual(PlaybackRates.clamp(1.5, maxRate: 2.0), 1.5)
        XCTAssertEqual(PlaybackRates.clamp(5.0, maxRate: 3.0), 3.0)
    }

    func testLabels() {
        XCTAssertEqual(PlaybackRates.label(1.0), "Normal")
        XCTAssertEqual(PlaybackRates.label(0.25), "0.25×")
        XCTAssertEqual(PlaybackRates.label(0.5), "0.5×")
        XCTAssertEqual(PlaybackRates.label(1.5), "1.5×")
        XCTAssertEqual(PlaybackRates.label(2.0), "2×")
    }
}
