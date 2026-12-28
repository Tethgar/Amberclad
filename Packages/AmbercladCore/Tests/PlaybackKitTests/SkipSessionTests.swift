import XCTest
@testable import PlaybackKit

final class SkipSessionTests: XCTestCase {
    private func marker(_ kind: PlaybackMarker.Kind, _ startMs: Int, _ endMs: Int,
                        id: Int = 9) -> PlaybackMarker {
        PlaybackMarker(id: id, kind: kind, startMs: startMs, endMs: endMs)
    }

    private func makeIntro(_ startMs: Int = 10_000, _ endMs: Int = 40_000) -> PlaybackMarker {
        marker(.intro, startMs, endMs)
    }

    private func makeCredits(_ startMs: Int = 1_700_000, _ endMs: Int = 1_790_000) -> PlaybackMarker {
        marker(.credits, startMs, endMs)
    }

    private func session(markers: [PlaybackMarker], positionMs: Int,
                         intro: SkipIntroPolicy = .ask,
                         credits: SkipCreditsPolicy = .ask,
                         canSkip: Bool = true,
                         hasNextEpisode: Bool = false,
                         durationMs: Int = 1_800_000,
                         bannerDuration: TimeInterval = SkipSession.defaultBannerDuration) -> SkipSession {
        SkipSession(markers: markers, durationMs: durationMs, positionMs: positionMs,
                    introPolicy: intro, creditsPolicy: credits, canSkip: canSkip,
                    hasNextEpisode: hasNextEpisode, bannerDuration: bannerDuration)
    }

    // MARK: - Pill decisions / manual skip

    func testManualSkipRecordsMarkerArmsBannerAndHonorsAskDecision() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000)
        XCTAssertEqual(s.decision, .pill(intro, title: "Skip Intro"))
        XCTAssertEqual(s.availability, .available)

        XCTAssertEqual(s.manualSkipTarget(at: 100), 40_000)
        XCTAssertTrue(s.skippedKeys.contains(SkipMarkerKey(intro)))
        XCTAssertEqual(s.banner?.title, "Skipped intro")
        XCTAssertEqual(s.banner?.previousMs, 12_000)
        XCTAssertEqual(s.banner?.expiresAt, 106)
        XCTAssertEqual(s.banner?.marker, intro)

        // Ask policy keeps offering the pill (manual skip is viewer-initiated).
        XCTAssertEqual(s.decision, .pill(intro, title: "Skip Intro"))
    }

    func testManualSkipReturnsNilOutsideMarkerAndForOffPolicy() {
        let intro = makeIntro()
        var outside = session(markers: [intro], positionMs: 9_999)
        XCTAssertNil(outside.manualSkipTarget(at: 0))
        XCTAssertNil(outside.banner)
        XCTAssertTrue(outside.skippedKeys.isEmpty)

        var off = session(markers: [intro], positionMs: 12_000, intro: .off)
        XCTAssertEqual(off.decision, .none)
        XCTAssertNil(off.manualSkipTarget(at: 0))
        XCTAssertTrue(off.skippedKeys.isEmpty)
        XCTAssertNil(off.banner)
    }

    func testCreditsAskAndNextShowsNextEpisodePillButShiftSStillSkipsMarker() {
        let credits = makeCredits()
        var next = session(markers: [credits], positionMs: 1_720_000,
                           credits: .askAndNext, hasNextEpisode: true)
        XCTAssertEqual(next.decision, .nextEpisodePill)

        // Shift+S / explicit skip still seeks past the credits marker and
        // arms the credits undo banner.
        XCTAssertEqual(next.manualSkipTarget(at: 50), 1_790_000)
        XCTAssertEqual(next.banner?.title, "Skipped credits")
        XCTAssertEqual(next.banner?.previousMs, 1_720_000)

        // Without a resolved next episode the pill falls back to Skip Credits.
        var noNext = session(markers: [credits], positionMs: 1_720_000,
                             credits: .askAndNext, hasNextEpisode: false)
        XCTAssertEqual(noNext.decision, .pill(credits, title: "Skip Credits"))

        // Ask (not askAndNext) never shows Next Episode.
        let ask = session(markers: [credits], positionMs: 1_720_000,
                          credits: .ask, hasNextEpisode: true)
        XCTAssertEqual(ask.decision, .pill(credits, title: "Skip Credits"))

        // Credits off: no pill and no manual skip.
        var off = session(markers: [credits], positionMs: 1_720_000,
                          credits: .off, hasNextEpisode: true)
        XCTAssertEqual(off.decision, .none)
        XCTAssertNil(off.manualSkipTarget(at: 0))
        XCTAssertNil(off.banner)
    }

    // MARK: - Auto skip: once per marker, no loop

    func testAutoSkipOncePerMarkerAndNoLoopAfterUndo() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000, intro: .auto)
        XCTAssertEqual(s.decision, .autoSkip(intro, targetMs: 40_000))

        XCTAssertEqual(s.autoSkipTarget(at: 10), 40_000)
        XCTAssertEqual(s.banner?.title, "Skipped intro")
        XCTAssertEqual(s.banner?.previousMs, 12_000)
        XCTAssertEqual(s.skippedKeys, [SkipMarkerKey(intro)])

        // The seek lands past the marker: nothing.
        s.positionMs = 40_000
        XCTAssertEqual(s.decision, .none)
        XCTAssertNil(s.autoSkipTarget(at: 10.2))

        // Even if the playhead is somehow still inside the marker (clamped
        // target, repeated tick before the seek lands, undo), the recorded
        // key suppresses the auto decision: never a loop.
        s.positionMs = 12_000
        XCTAssertEqual(s.decision, .none)
        XCTAssertNil(s.autoSkipTarget(at: 10.4))
        s.positionMs = 15_000
        XCTAssertEqual(s.decision, .none)
        XCTAssertNil(s.autoSkipTarget(at: 10.6))

        // Undo returns the prior playhead once and keeps the marker skipped.
        XCTAssertEqual(s.undo(at: 11), 12_000)
        XCTAssertNil(s.banner)
        XCTAssertNil(s.undo(at: 11.2))
        s.positionMs = 12_000
        XCTAssertEqual(s.decision, .none)
        XCTAssertNil(s.autoSkipTarget(at: 12))

        // A later marker has its own key and still auto-skips.
        let laterIntro = makeIntro(100_000, 130_000)
        s.markers = [intro, laterIntro]
        s.positionMs = 110_000
        XCTAssertEqual(s.decision, .autoSkip(laterIntro, targetMs: 130_000))
        XCTAssertEqual(s.autoSkipTarget(at: 20), 130_000)
        XCTAssertEqual(s.banner?.marker, laterIntro)
    }

    func testAutoSkipSuppressedWhilePassGatedOrPausedByCaller() {
        let intro = makeIntro()
        // Pass capability unconfirmed: decision is none, nothing auto-skips.
        var gated = session(markers: [intro], positionMs: 12_000, intro: .auto, canSkip: false)
        XCTAssertEqual(gated.availability, .passRequired)
        XCTAssertEqual(gated.decision, .none)
        XCTAssertNil(gated.autoSkipTarget(at: 0))
        XCTAssertNil(gated.banner)

        // No actionable markers: silent.
        let recap = marker(.other("Recap"), 0, 5_000)
        let otherOnly = session(markers: [recap], positionMs: 1_000, intro: .auto, canSkip: true)
        XCTAssertEqual(otherOnly.availability, .noMarkers)
        XCTAssertEqual(otherOnly.decision, .none)
        var noMarkers = session(markers: [], positionMs: 1_000, intro: .auto)
        XCTAssertEqual(noMarkers.availability, .noMarkers)
        XCTAssertNil(noMarkers.autoSkipTarget(at: 0))
        noMarkers.markers = [recap]
        XCTAssertEqual(noMarkers.availability, .noMarkers)
    }

    func testAutoSkipTargetClampsToDurationAndDegenerateMarkerDoesNotSkip() {
        let intro = makeIntro()
        var short = session(markers: [intro], positionMs: 12_000, intro: .auto, durationMs: 30_000)
        XCTAssertEqual(short.decision, .autoSkip(intro, targetMs: 30_000))
        XCTAssertEqual(short.autoSkipTarget(at: 0), 30_000)

        var unknownDuration = session(markers: [intro], positionMs: 12_000, intro: .auto, durationMs: 0)
        XCTAssertEqual(unknownDuration.autoSkipTarget(at: 0), 40_000)

        var degenerate = session(markers: [makeIntro(20_000, 20_000)], positionMs: 20_000, intro: .auto)
        XCTAssertEqual(degenerate.activeMarker, makeIntro(20_000, 20_000))
        XCTAssertEqual(degenerate.decision, .none)
        XCTAssertNil(degenerate.autoSkipTarget(at: 0))
        XCTAssertNil(degenerate.manualSkipTarget(at: 0))
        XCTAssertNil(degenerate.banner)
    }

    // MARK: - Undo banner lifecycle

    func testBannerExpiryDismissAndUndoWindow() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000, intro: .auto, bannerDuration: 4)
        XCTAssertEqual(s.autoSkipTarget(at: 50), 40_000)
        XCTAssertEqual(s.banner?.expiresAt, 54)

        XCTAssertFalse(s.expireBanner(at: 53.9))
        XCTAssertNotNil(s.banner)
        XCTAssertTrue(s.expireBanner(at: 54))
        XCTAssertNil(s.banner)
        // Undo after expiry has nothing to restore.
        XCTAssertNil(s.undo(at: 55))

        // Explicit dismiss (dismiss timer fired) clears immediately.
        var dismissed = session(markers: [intro], positionMs: 12_000, intro: .ask)
        XCTAssertNotNil(dismissed.manualSkipTarget(at: 0))
        dismissed.positionMs = 40_000
        XCTAssertTrue(dismissed.dismissBanner())
        XCTAssertFalse(dismissed.dismissBanner())
        XCTAssertNil(dismissed.undo(at: 1))

        // Undo clears the banner and cannot be pressed twice.
        var undone = session(markers: [intro], positionMs: 12_000, intro: .ask)
        _ = undone.manualSkipTarget(at: 0)
        XCTAssertEqual(undone.undo(at: 1), 12_000)
        XCTAssertNil(undone.banner)
        XCTAssertNil(undone.undo(at: 1.5))
    }

    func testBannerShownAtMostOncePerMarkerAcrossUndoSkippingAgain() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000)
        XCTAssertEqual(s.manualSkipTarget(at: 10), 40_000)
        XCTAssertEqual(s.banner?.previousMs, 12_000)
        XCTAssertEqual(s.bannerShownKeys, [SkipMarkerKey(intro)])

        // Undo clears the banner but not the once-per-marker record.
        XCTAssertEqual(s.undo(at: 11), 12_000)
        s.positionMs = 12_000

        // Skipping the same marker again seeks, but never re-arms the banner.
        XCTAssertEqual(s.manualSkipTarget(at: 20), 40_000)
        XCTAssertNil(s.banner)
        XCTAssertEqual(s.bannerShownKeys, [SkipMarkerKey(intro)])

        // A different marker gets its own banner.
        let credits = makeCredits()
        s.markers = [intro, credits]
        s.positionMs = 1_720_000
        XCTAssertEqual(s.manualSkipTarget(at: 30), 1_790_000)
        XCTAssertEqual(s.banner?.title, "Skipped credits")
        XCTAssertEqual(s.banner?.previousMs, 1_720_000)
        XCTAssertEqual(s.bannerShownKeys, [SkipMarkerKey(intro), SkipMarkerKey(credits)])
    }

    func testBannerOncePerMarkerForAutoThenManualSkip() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000, intro: .auto)
        XCTAssertEqual(s.autoSkipTarget(at: 5), 40_000)
        XCTAssertNotNil(s.banner)
        XCTAssertEqual(s.undo(at: 6), 12_000)

        // Policy switched to Ask, seek back inside, explicit skip again: the
        // banner was already shown for this marker, so it stays hidden.
        s.introPolicy = .ask
        s.positionMs = 12_000
        XCTAssertEqual(s.manualSkipTarget(at: 7), 40_000)
        XCTAssertNil(s.banner)
    }

    // MARK: - Policy switches live

    func testPolicySwitchChangesDecisionImmediately() {
        let intro = makeIntro()
        var s = session(markers: [intro], positionMs: 12_000, intro: .off)
        XCTAssertEqual(s.decision, .none)
        s.introPolicy = .ask
        XCTAssertEqual(s.decision, .pill(intro, title: "Skip Intro"))
        s.introPolicy = .auto
        XCTAssertEqual(s.decision, .autoSkip(intro, targetMs: 40_000))
        s.canSkip = false
        XCTAssertEqual(s.decision, .none)
        s.canSkip = true
        XCTAssertEqual(s.decision, .autoSkip(intro, targetMs: 40_000))

        // nextEpisode availability can arrive asynchronously.
        let credits = makeCredits()
        var late = session(markers: [credits], positionMs: 1_720_000,
                           credits: .askAndNext, hasNextEpisode: false)
        XCTAssertEqual(late.decision, .pill(credits, title: "Skip Credits"))
        late.hasNextEpisode = true
        XCTAssertEqual(late.decision, .nextEpisodePill)
    }

    // MARK: - Pill presentation

    func testSkipPillPresentationMapping() {
        let intro = makeIntro()
        XCTAssertNil(SkipPillPresentation.model(for: .none))
        XCTAssertNil(SkipPillPresentation.model(for: .autoSkip(intro, targetMs: 40_000)))
        XCTAssertEqual(SkipPillPresentation.model(for: .pill(intro, title: "Skip Intro")),
                       SkipPillModel(title: "Skip Intro", action: .skip))
        XCTAssertEqual(SkipPillPresentation.model(for: .pill(makeCredits(), title: "Skip Credits")),
                       SkipPillModel(title: "Skip Credits", action: .skip))
        XCTAssertEqual(SkipPillPresentation.model(for: .nextEpisodePill),
                       SkipPillModel(title: "Next Episode", action: .nextEpisode))
    }

    func testLogLabels() {
        let intro = makeIntro()
        XCTAssertEqual(PlaybackMarker.Kind.intro.logName, "intro")
        XCTAssertEqual(PlaybackMarker.Kind.credits.logName, "credits")
        XCTAssertEqual(PlaybackMarker.Kind.other("Recap").logName, "other:Recap")
        XCTAssertEqual(SkipAvailability.available.logLabel, "available")
        XCTAssertEqual(SkipAvailability.noMarkers.logLabel, "noMarkers")
        XCTAssertEqual(SkipAvailability.passRequired.logLabel, "passRequired")
        XCTAssertEqual(SkipDecision.none.logLabel, "none")
        XCTAssertEqual(SkipDecision.pill(intro, title: "Skip Intro").logLabel,
                       "pill intro \"Skip Intro\"")
        XCTAssertEqual(SkipDecision.autoSkip(intro, targetMs: 40_000).logLabel,
                       "auto intro target=40000ms")
        XCTAssertEqual(SkipDecision.nextEpisodePill.logLabel, "nextEpisode")
    }

    // MARK: - Overlay visibility

    func testSkipOverlayVisibility() {
        XCTAssertTrue(SkipOverlayVisibility.shows(phase: .inline, pipActive: false, hasCard: false))
        XCTAssertTrue(SkipOverlayVisibility.shows(phase: .fullscreen, pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .inline, pipActive: true, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .inline, pipActive: false, hasCard: true))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .hidden, pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .mini, pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .closing, pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .awaitingAnchor(.inline), pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .tracking(.minimize, .pull), pipActive: false, hasCard: false))
        XCTAssertFalse(SkipOverlayVisibility.shows(phase: .settling(.restore, committed: true), pipActive: false, hasCard: false))
    }

    // MARK: - Throttle gate

    func testEvaluationGateThrottlesInsideWindowAndEvaluatesAtBoundaries() {
        let intro = makeIntro()
        var gate = SkipEvaluationGate(intervalMs: 200)

        // First evaluation always runs.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 5_000, markers: [intro]))
        gate.record(atMs: 5_000, markers: [intro])
        // Same position again: no.
        XCTAssertFalse(gate.shouldEvaluate(atMs: 5_000, markers: [intro]))
        // Steady outside a marker: throttled to 200 ms of media time.
        XCTAssertFalse(gate.shouldEvaluate(atMs: 5_100, markers: [intro]))
        XCTAssertTrue(gate.shouldEvaluate(atMs: 5_200, markers: [intro]))
        gate.record(atMs: 5_200, markers: [intro])

        // Entering the marker evaluates immediately even inside the interval.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 10_000, markers: [intro]))
        gate.record(atMs: 10_000, markers: [intro])
        // Inside the window: throttled.
        XCTAssertFalse(gate.shouldEvaluate(atMs: 10_100, markers: [intro]))
        XCTAssertTrue(gate.shouldEvaluate(atMs: 10_200, markers: [intro]))
        gate.record(atMs: 10_200, markers: [intro])
        XCTAssertFalse(gate.shouldEvaluate(atMs: 10_300, markers: [intro]))

        // Leaving the marker evaluates immediately.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 40_000, markers: [intro]))
        gate.record(atMs: 40_000, markers: [intro])
        XCTAssertFalse(gate.shouldEvaluate(atMs: 40_050, markers: [intro]))

        // Backward seek to a new window boundary: immediate.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 12_000, markers: [intro]))

        // Reset clears the throttle.
        gate.reset()
        XCTAssertTrue(gate.shouldEvaluate(atMs: 40_020, markers: [intro]))
    }

    func testEvaluationGateHandlesMarkerListChangesAndZeroInterval() {
        let intro = makeIntro()
        let credits = makeCredits()
        var gate = SkipEvaluationGate(intervalMs: 200)
        gate.record(atMs: 12_000, markers: [intro])
        // Marker list replaced (new item/policy change): active marker differs.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 12_050, markers: [credits]))
        // Empty marker list: active nil != last marker → evaluate once.
        XCTAssertTrue(gate.shouldEvaluate(atMs: 12_050, markers: []))
        gate.record(atMs: 12_050, markers: [])
        XCTAssertFalse(gate.shouldEvaluate(atMs: 12_060, markers: []))

        // intervalMs == 0 disables throttling: any new position evaluates.
        var zero = SkipEvaluationGate(intervalMs: 0)
        zero.record(atMs: 1_000, markers: [])
        XCTAssertTrue(zero.shouldEvaluate(atMs: 1_001, markers: []))
        zero.record(atMs: 1_001, markers: [])
        XCTAssertFalse(zero.shouldEvaluate(atMs: 1_001, markers: []))
        XCTAssertTrue(zero.shouldEvaluate(atMs: 1_002, markers: []))
    }
}
