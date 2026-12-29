import Foundation
import XCTest
@testable import PlaybackKit

final class SkipPolicyTests: XCTestCase {
    private func marker(_ kind: PlaybackMarker.Kind, _ startMs: Int, _ endMs: Int,
                        id: Int = 9) -> PlaybackMarker {
        PlaybackMarker(id: id, kind: kind, startMs: startMs, endMs: endMs)
    }

    // MARK: - Intro / credits matrix

    func testIntroAskAndAutoMatrix() {
        let intro = marker(.intro, 10_000, 40_000)

        func decide(_ positionMs: Int, policy: SkipIntroPolicy,
                    markers: [PlaybackMarker] = [intro]) -> SkipDecision {
            SkipDecider(positionMs: positionMs, durationMs: 1_800_000, markers: markers,
                        introPolicy: policy, creditsPolicy: .off, canSkip: true).decide()
        }

        XCTAssertEqual(decide(9_999, policy: .ask), .none)
        XCTAssertEqual(decide(10_000, policy: .ask), .pill(intro, title: "Skip Intro"))
        XCTAssertEqual(decide(25_000, policy: .ask), .pill(intro, title: "Skip Intro"))
        XCTAssertEqual(decide(39_999, policy: .ask), .pill(intro, title: "Skip Intro"))
        XCTAssertEqual(decide(40_000, policy: .ask), .none)

        XCTAssertEqual(decide(25_000, policy: .off), .none)
        XCTAssertEqual(decide(10_000, policy: .auto), .autoSkip(intro, targetMs: 40_000))
        XCTAssertEqual(decide(25_000, policy: .auto), .autoSkip(intro, targetMs: 40_000))
        XCTAssertEqual(decide(40_000, policy: .auto), .none)
        XCTAssertEqual(decide(25_000, policy: .ask, markers: []), .none)
    }

    func testAutoSkipOncePerMarkerAndUndoDoesNotReloop() {
        let intro = marker(.intro, 10_000, 40_000)
        let key = SkipMarkerKey(intro)
        var decider = SkipDecider(positionMs: 12_000, durationMs: 1_800_000,
                                  markers: [intro], introPolicy: .auto, creditsPolicy: .off,
                                  canSkip: true)

        XCTAssertEqual(decider.availability, .available)
        XCTAssertEqual(decider.decide(), .autoSkip(intro, targetMs: 40_000))

        // Caller seeks to the target: outside the marker window, nothing.
        decider.positionMs = 40_000
        XCTAssertEqual(decider.decide(), .none)

        // Marker recorded as skipped: seeking back inside never auto-skips again.
        decider.alreadySkipped = [key]
        decider.positionMs = 12_000
        XCTAssertEqual(decider.decide(), .none)

        // Undo seeks back inside the marker while the key stays recorded: no loop.
        decider.positionMs = 15_000
        XCTAssertEqual(decider.decide(), .none)

        // Manual Ask is viewer-initiated and is not deduped by the auto record.
        decider.introPolicy = .ask
        XCTAssertEqual(decider.decide(), .pill(intro, title: "Skip Intro"))

        // A later intro marker has a distinct key and is still auto-skippable.
        let laterIntro = marker(.intro, 100_000, 130_000)
        XCTAssertNotEqual(SkipMarkerKey(laterIntro), key)
        decider.introPolicy = .auto
        decider.alreadySkipped = [key]
        decider.positionMs = 110_000
        decider.markers = [intro, laterIntro]
        XCTAssertEqual(decider.decide(), .autoSkip(laterIntro, targetMs: 130_000))
    }

    func testAutoSkipTargetClampsToDurationAndDegenerateMarkers() {
        let intro = marker(.intro, 10_000, 40_000)

        let shorterThanMarker = SkipDecider(
            positionMs: 12_000, durationMs: 30_000, markers: [intro],
            introPolicy: .auto, creditsPolicy: .off, canSkip: true
        )
        XCTAssertEqual(shorterThanMarker.decide(), .autoSkip(intro, targetMs: 30_000))

        let unknownDuration = SkipDecider(
            positionMs: 12_000, durationMs: 0, markers: [intro],
            introPolicy: .auto, creditsPolicy: .off, canSkip: true
        )
        XCTAssertEqual(unknownDuration.decide(), .autoSkip(intro, targetMs: 40_000))

        // A zero-length marker has no forward skip target, so auto yields nothing.
        let degenerate = marker(.intro, 20_000, 20_000)
        let degenerateAuto = SkipDecider(
            positionMs: 20_000, durationMs: 100_000, markers: [degenerate],
            introPolicy: .auto, creditsPolicy: .off, canSkip: true
        )
        XCTAssertEqual(degenerateAuto.activeMarker, degenerate)
        XCTAssertEqual(degenerateAuto.decide(), .none)
    }

    func testCreditsAskAskAndNextAndOff() {
        let credits = marker(.credits, 1_700_000, 1_790_000)

        func decide(_ policy: SkipCreditsPolicy, hasNext: Bool,
                    positionMs: Int = 1_720_000) -> SkipDecision {
            SkipDecider(positionMs: positionMs, durationMs: 1_800_000, markers: [credits],
                        introPolicy: .ask, creditsPolicy: policy, canSkip: true,
                        hasNextEpisode: hasNext).decide()
        }

        XCTAssertEqual(decide(.off, hasNext: true), .none)
        XCTAssertEqual(decide(.off, hasNext: false), .none)
        XCTAssertEqual(decide(.ask, hasNext: false), .pill(credits, title: "Skip Credits"))
        XCTAssertEqual(decide(.ask, hasNext: true), .pill(credits, title: "Skip Credits"))
        XCTAssertEqual(decide(.askAndNext, hasNext: true), .nextEpisodePill)
        XCTAssertEqual(decide(.askAndNext, hasNext: false), .pill(credits, title: "Skip Credits"))

        // Outside the credits window neither policy offers anything.
        XCTAssertEqual(decide(.askAndNext, hasNext: true, positionMs: 1_699_000), .none)
        XCTAssertEqual(decide(.askAndNext, hasNext: true, positionMs: 1_790_000), .none)
        XCTAssertEqual(decide(.ask, hasNext: true, positionMs: 1_800_000), .none)
    }

    func testOtherMarkersIgnoredAndActiveMarkerMirrorsPlaybackMarkers() {
        let recap = marker(.other("Recap"), 0, 5_000)
        let recapDecider = SkipDecider(
            positionMs: 1_000, durationMs: 1_000_000, markers: [recap],
            introPolicy: .auto, creditsPolicy: .askAndNext, canSkip: true, hasNextEpisode: true
        )
        XCTAssertEqual(recapDecider.decide(), .none)
        // A list containing only .other markers has nothing actionable → noMarkers.
        XCTAssertEqual(recapDecider.availability, .noMarkers)

        let intro = marker(.intro, 10_000, 20_000)
        let credits = marker(.credits, 15_000, 30_000)
        let markers = [intro, credits]
        for position in [9_999, 10_000, 14_999, 15_000, 19_999, 20_000, 30_000] {
            let decider = SkipDecider(positionMs: position, durationMs: 1_000_000,
                                      markers: markers, introPolicy: .ask, creditsPolicy: .ask,
                                      canSkip: true)
            XCTAssertEqual(decider.activeMarker,
                           PlaybackMarkers.activeMarker(atMs: position, in: markers),
                           "position \(position)")
        }

        let overlappingIntro = SkipDecider(positionMs: 12_000, markers: markers,
                                           introPolicy: .ask, creditsPolicy: .ask, canSkip: true)
        XCTAssertEqual(overlappingIntro.decide(), .pill(intro, title: "Skip Intro"))
        // Overlapping window: the earliest-sorted active marker wins, exactly
        // like `PlaybackMarkers.activeMarker(atMs:in:)`.
        let overlapping = SkipDecider(positionMs: 16_000, markers: markers,
                                      introPolicy: .ask, creditsPolicy: .ask, canSkip: true)
        XCTAssertEqual(overlapping.decide(), .pill(intro, title: "Skip Intro"))
        let creditsOnly = SkipDecider(positionMs: 25_000, markers: markers,
                                      introPolicy: .ask, creditsPolicy: .ask, canSkip: true)
        XCTAssertEqual(creditsOnly.activeMarker, credits)
        XCTAssertEqual(creditsOnly.decide(), .pill(credits, title: "Skip Credits"))

        // Empty marker list is silent and reported as noMarkers.
        let empty = SkipDecider(positionMs: 12_000)
        XCTAssertEqual(empty.availability, .noMarkers)
        XCTAssertEqual(empty.decide(), .none)
    }

    func testCanSkipDefaultsClosedAndAvailabilityRequiresActionableMarkers() {
        let intro = marker(.intro, 10_000, 40_000)
        let credits = marker(.credits, 1_700_000, 1_790_000)
        let recap = marker(.other("Recap"), 0, 5_000)

        // An unset capability must never offer skips.
        XCTAssertFalse(SkipDecider(positionMs: 20_000).canSkip)
        let unset = SkipDecider(positionMs: 20_000, durationMs: 1_800_000, markers: [intro],
                                introPolicy: .auto, creditsPolicy: .askAndNext, hasNextEpisode: true)
        XCTAssertFalse(unset.canSkip)
        XCTAssertEqual(unset.availability, .passRequired)
        XCTAssertEqual(unset.decide(), .none)
        var unsetAsk = unset
        unsetAsk.introPolicy = .ask
        XCTAssertEqual(unsetAsk.decide(), .none)

        // Credits-only markers are actionable: they report passRequired when closed.
        let creditsClosed = SkipDecider(positionMs: 1_720_000, durationMs: 1_800_000,
                                        markers: [credits], introPolicy: .ask,
                                        creditsPolicy: .askAndNext, hasNextEpisode: true)
        XCTAssertEqual(creditsClosed.availability, .passRequired)
        XCTAssertEqual(creditsClosed.decide(), .none)

        // Only .other markers → noMarkers regardless of capability.
        let otherClosed = SkipDecider(positionMs: 1_000, markers: [recap], introPolicy: .ask,
                                      creditsPolicy: .ask)
        let otherOpen = SkipDecider(positionMs: 1_000, markers: [recap], introPolicy: .ask,
                                    creditsPolicy: .ask, canSkip: true)
        XCTAssertEqual(otherClosed.availability, .noMarkers)
        XCTAssertEqual(otherOpen.availability, .noMarkers)
        // Mixing an actionable marker in flips availability to passRequired/available.
        let mixedOpen = SkipDecider(positionMs: 20_000, markers: [recap, intro],
                                    introPolicy: .ask, creditsPolicy: .ask, canSkip: true)
        XCTAssertEqual(mixedOpen.availability, .available)
        let mixedClosed = SkipDecider(positionMs: 20_000, markers: [recap, intro],
                                      introPolicy: .ask, creditsPolicy: .ask)
        XCTAssertEqual(mixedClosed.availability, .passRequired)
    }

    func testPassGateSuppressesSkipDecisions() {
        let intro = marker(.intro, 10_000, 40_000)
        let credits = marker(.credits, 1_700_000, 1_790_000)
        let gated = SkipDecider(
            positionMs: 20_000, durationMs: 1_800_000, markers: [intro, credits],
            introPolicy: .auto, creditsPolicy: .askAndNext, canSkip: false, hasNextEpisode: true
        )
        XCTAssertEqual(gated.availability, .passRequired)
        XCTAssertEqual(gated.decide(), .none)

        // Ask policies also stay silent while skipping is gated (no dead buttons).
        var askGated = gated
        askGated.positionMs = 1_720_000
        askGated.introPolicy = .ask
        askGated.creditsPolicy = .ask
        XCTAssertEqual(askGated.decide(), .none)

        // Capability known true: decisions resume.
        var allowed = gated
        allowed.canSkip = true
        XCTAssertEqual(allowed.availability, .available)
        XCTAssertEqual(allowed.decide(), .autoSkip(intro, targetMs: 40_000))
        allowed.positionMs = 1_720_000
        XCTAssertEqual(allowed.decide(), .nextEpisodePill)

        // Markers exist, playhead outside every window: available but no decision.
        allowed.positionMs = 500
        XCTAssertEqual(allowed.availability, .available)
        XCTAssertEqual(allowed.decide(), .none)
    }

    // MARK: - PlayerPreferences

    func testPlayerPreferencesDefaultsAndRoundTrip() throws {
        let defaults = PlayerPreferences.defaults
        XCTAssertEqual(defaults.skipIntro, .ask)
        XCTAssertEqual(defaults.skipCredits, .ask)
        XCTAssertEqual(defaults.subtitleScale, 1.0)
        XCTAssertEqual(defaults.subtitleBackground, 0.6)
        XCTAssertEqual(defaults.autoHideChromeDelay, 3.0)
        XCTAssertFalse(defaults.dynamicTheaterEnabled, "Dynamic Theater is opt-in and off by default")
        XCTAssertTrue(defaults.aspectRatioLockEnabled, "Aspect lock defaults on for Dynamic Theater")
        XCTAssertEqual(PlayerPreferences(), defaults)

        let custom = PlayerPreferences(
            skipIntro: .auto, skipCredits: .askAndNext, subtitleScale: 1.4,
            subtitleBackground: 0.85, autoHideChromeDelay: 5,
            dynamicTheaterEnabled: true, aspectRatioLockEnabled: false
        )
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(PlayerPreferences.self, from: data)
        XCTAssertEqual(decoded, custom)
        XCTAssertEqual(PlayerPreferences.decode(from: data), custom)
    }

    func testPlayerPreferencesTolerantDecode() {
        // Missing fields keep their defaults.
        let partial = Data(#"{"subtitleScale": 1.25, "skipIntro": "auto"}"#.utf8)
        let decoded = PlayerPreferences.decode(from: partial)
        XCTAssertEqual(decoded.subtitleScale, 1.25)
        XCTAssertEqual(decoded.skipIntro, .auto)
        XCTAssertEqual(decoded.skipCredits, .ask)
        XCTAssertEqual(decoded.subtitleBackground, 0.6)
        XCTAssertEqual(decoded.autoHideChromeDelay, 3.0)
        XCTAssertFalse(decoded.dynamicTheaterEnabled)
        XCTAssertTrue(decoded.aspectRatioLockEnabled)

        // Q13: legacy persisted JSON carrying the removed theater dimming
        // keys still decodes (unknown keys ignored).
        let legacy = Data(#"{"subtitleScale": 1.5, "theaterDimmingEnabled": true, "theaterDimmingStrength": 0.3}"#.utf8)
        let fromLegacy = PlayerPreferences.decode(from: legacy)
        XCTAssertEqual(fromLegacy.subtitleScale, 1.5)
        XCTAssertEqual(fromLegacy.skipIntro, .ask)
        XCTAssertEqual(fromLegacy.autoHideChromeDelay, 3.0)

        // Wrong-typed, null, and unknown-enum fields fall back individually.
        let corrupt = Data("""
        {"skipIntro": "always", "skipCredits": 7, "subtitleScale": "huge",
         "subtitleBackground": null, "autoHideChromeDelay": true,
         "theaterDimmingEnabled": "yes", "theaterDimmingStrength": [1],
         "dynamicTheaterEnabled": 1, "aspectRatioLockEnabled": "yes"}
        """.utf8)
        XCTAssertEqual(PlayerPreferences.decode(from: corrupt), .defaults)

        // Out-of-range numbers clamp to safe bounds instead of breaking layout.
        let extreme = Data("""
        {"subtitleScale": 99, "subtitleBackground": -3, "autoHideChromeDelay": 500,
         "dynamicTheaterEnabled": true}
        """.utf8)
        let clamped = PlayerPreferences.decode(from: extreme)
        XCTAssertEqual(clamped.subtitleScale, 2.5)
        XCTAssertEqual(clamped.subtitleBackground, 0)
        XCTAssertEqual(clamped.autoHideChromeDelay, 60)
        XCTAssertTrue(clamped.dynamicTheaterEnabled)
        XCTAssertEqual(clamped.skipIntro, .ask)

        let tiny = PlayerPreferences.decode(from: Data(#"{"subtitleScale": 0.01}"#.utf8))
        XCTAssertEqual(tiny.subtitleScale, 0.5)

        // Non-finite values passed directly fall back to defaults.
        let nonFinite = PlayerPreferences(subtitleScale: .nan, autoHideChromeDelay: .infinity)
        XCTAssertEqual(nonFinite.subtitleScale, 1.0)
        XCTAssertEqual(nonFinite.autoHideChromeDelay, 3.0)

        // Not JSON at all: full defaults.
        XCTAssertEqual(PlayerPreferences.decode(from: Data("not json".utf8)), .defaults)
        XCTAssertEqual(PlayerPreferences.decode(from: Data()), .defaults)
        XCTAssertEqual(PlayerPreferences.decode(from: Data("[]".utf8)), .defaults)
    }
}
