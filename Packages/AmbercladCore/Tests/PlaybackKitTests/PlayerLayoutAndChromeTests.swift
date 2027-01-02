import CoreGraphics
import XCTest
@testable import PlaybackKit
@testable import PlexKit

final class PlayerLayoutAndChromeTests: XCTestCase {
    private let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // Q13: the player page layout breakpoint tests (PlayerPageLayout) were
    // removed with the model; Q14: theater chrome hit-testing became
    // full-screen chrome hit-testing. Chrome visibility, Esc cascade,
    // full-screen chrome hit-testing and version listing/switch tests remain below.

    // MARK: - Chrome visibility rule

    func testChromeStaysVisibleWhenPlaybackNotActive() {
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: false, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: false, isIdle: true, autoHideDelay: 3.0
        ))
    }

    func testChromeHidesOnlyWhenActiveIdleAndNothingHoldsIt() {
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: false, isIdle: false, autoHideDelay: 3.0
        ))
        XCTAssertFalse(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: false, isIdle: true, autoHideDelay: 3.0
        ))
    }

    func testMenuScrubPopoverHoldChromeAwakeWhileIdle() {
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: true, isScrubbing: false,
            isPopoverOpen: false, isIdle: true, autoHideDelay: 3.0
        ))
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: true,
            isPopoverOpen: false, isIdle: true, autoHideDelay: 3.0
        ))
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: true, isIdle: true, autoHideDelay: 3.0
        ))
    }

    func testZeroDelayDisablesAutoHide() {
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: false, isIdle: true, autoHideDelay: 0
        ))
        XCTAssertTrue(PlayerChromeVisibilityPolicy.shouldShowChrome(
            playbackActive: true, isMenuOpen: false, isScrubbing: false,
            isPopoverOpen: false, isIdle: true, autoHideDelay: -1
        ))
    }

    // MARK: - Cursor visibility

    func testCursorHidesOnlyWithHiddenChromeOverActiveVideo() {
        XCTAssertTrue(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .inline
        ))
        XCTAssertTrue(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .fullscreen
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: true, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .inline
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: false,
            isPlayerOnTop: true, phase: .inline
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: false, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .inline
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: false, phase: .inline
        ))
    }

    func testCursorStaysVisibleOutsideSteadyPlayerPhases() {
        let phases: [PlayerPresentationPhase] = [
            .hidden, .mini, .tracking(.minimize, .programmatic),
            .settling(.fullscreen, committed: true), .awaitingAnchor(.inline), .closing
        ]
        for phase in phases {
            XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
                playbackActive: true, chromeVisible: false, pointerOverVideo: true,
                isPlayerOnTop: true, phase: phase
            ), "cursor must remain visible in phase \(phase)")
        }
    }

    func testCursorStaysVisibleForPiPAndSeeking() {
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .inline, isPiPActive: true
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.shouldHideCursor(
            playbackActive: true, chromeVisible: false, pointerOverVideo: true,
            isPlayerOnTop: true, phase: .fullscreen, isSeeking: true
        ))
    }

    func testLiveVideoPointerExcludesTopRevealBand() {
        let video = CGRect(x: 0, y: 0, width: 1000, height: 500)
        let reveal = CGRect(x: 0, y: 458, width: 1000, height: 42)
        XCTAssertFalse(PlayerCursorVisibilityPolicy.isPointerOverLiveVideo(
            pointer: CGPoint(x: 100, y: 480), videoRect: video, topRevealRect: reveal
        ))
        XCTAssertTrue(PlayerCursorVisibilityPolicy.isPointerOverLiveVideo(
            pointer: CGPoint(x: 100, y: 400), videoRect: video, topRevealRect: reveal
        ))
        XCTAssertFalse(PlayerCursorVisibilityPolicy.isPointerOverLiveVideo(
            pointer: CGPoint(x: 100, y: 600), videoRect: video, topRevealRect: reveal
        ))
    }

    // MARK: - Esc cascade

    func testEscapeCascade() {
        XCTAssertEqual(PlayerEscapeCascade.action(for: .fullscreen), .exitStageFullscreen)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .inline), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .mini), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .hidden), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .closing), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .awaitingAnchor(.inline)), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .awaitingAnchor(.fullscreen)), .existing)
        XCTAssertEqual(PlayerEscapeCascade.action(for: .settling(.fullscreen, committed: true)), .existing)
    }

    // MARK: - Full-screen chrome hit-testing follows the opacity curve

    func testFullscreenChromeHitFlagFollowsFullscreenOpacity() {
        let inline = PlayerStageGeometry.inlineRect(
            fitting: CGRect(x: 220, y: 120, width: 1000, height: 600), in: stage
        )
        var model = PlayerPresentationModel(stage: stage)
        model.handle(.beginMorph(.restore, .navigation), now: 0)
        model.handle(.anchorMeasured(inline), now: 0.01)
        let steadyInline = model.output()
        XCTAssertFalse(steadyInline.hitTesting.isFullscreenChromeHittable)
        XCTAssertTrue(steadyInline.hitTesting.isInlineChromeHittable)

        var output = model.handle(.beginMorph(.fullscreen, .fullscreen), now: 0.02)
        XCTAssertEqual(output.phase, .settling(.fullscreen, committed: true))
        XCTAssertFalse(output.hitTesting.isFullscreenChromeHittable)
        var sawHittable = false
        var sawNotHittable = false
        for _ in 0..<240 {
            guard case .settling(.fullscreen, true) = output.phase else { break }
            XCTAssertEqual(output.hitTesting.isFullscreenChromeHittable,
                           output.chromeOpacities.fullscreen > 0.01)
            XCTAssertEqual(output.hitTesting.isFullscreenBackdropHittable,
                           output.backdropOpacity > 0.01)
            if output.hitTesting.isFullscreenChromeHittable { sawHittable = true }
            else { sawNotHittable = true }
            output = model.advance(by: 1.0 / 60)
        }
        XCTAssertTrue(sawHittable, "fullscreen chrome should become hittable during the fade-in")
        XCTAssertTrue(sawNotHittable, "faded-out fullscreen chrome must not be hittable")
        let steadyFullscreen = model.output()
        XCTAssertEqual(steadyFullscreen.phase, .fullscreen)
        XCTAssertTrue(steadyFullscreen.hitTesting.isFullscreenChromeHittable)
        XCTAssertFalse(steadyFullscreen.hitTesting.isInlineChromeHittable)
    }

    // MARK: - Version listing

    private let multiVersionJSON = """
    {"MediaContainer":{"Metadata":[{"ratingKey":"9001","type":"movie","title":"Multi Version","duration":6000000,
    "Media":[
      {"id":1,"container":"mkv","videoCodec":"hevc","videoResolution":"4k","videoBitDepth":10,"bitrate":52000000,
       "audioCodec":"eac3","audioChannels":6,
       "Part":[
         {"id":11,"key":"/library/parts/11/file.mkv","container":"mkv","size":100,
          "Stream":[{"streamType":1,"codec":"hevc","width":3840,"height":2160,"DOVIPresent":true,"DOVIProfile":8,"DOVIBLCompatID":1}]},
         {"id":12,"key":"/library/parts/12/file.mkv","container":"mkv","size":100,
          "Stream":[{"streamType":1,"codec":"hevc","width":3840,"height":2160,"DOVIPresent":true,"DOVIProfile":8,"DOVIBLCompatID":1}]}
       ]},
      {"id":2,"container":"mp4","videoCodec":"h264","videoResolution":"1080","bitrate":8000000,
       "audioCodec":"aac","audioChannels":2,
       "Part":[{"id":21,"key":"/library/parts/21/file.mp4","container":"mp4","size":50,
         "Stream":[{"streamType":1,"codec":"h264","width":1920,"height":1080,"colorTrc":"bt709"}]}]}
    ]}]}}
    """

    private func multiVersionItem() throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: Data(multiVersionJSON.utf8))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    func testVersionOptionsEnumerateMediaAndPartsWithHonestLabels() throws {
        let item = try multiVersionItem()
        let options = PlaybackVersionListing.options(item: item, currentMediaIndex: 0,
                                                     currentPartIndex: 0)
        XCTAssertEqual(options.count, 3)
        XCTAssertEqual(options[0].mediaIndex, 0)
        XCTAssertEqual(options[0].partIndex, 0)
        XCTAssertEqual(options[0].title,
                       "4K · HEVC · Dolby Vision Profile 8.1 · MKV · 52.0 Mbps · Part 1")
        XCTAssertTrue(options[0].isDolbyVision)
        XCTAssertTrue(options[0].isCurrent)

        XCTAssertEqual(options[1].mediaIndex, 0)
        XCTAssertEqual(options[1].partIndex, 1)
        XCTAssertTrue(options[1].title.hasSuffix("Part 2"))
        XCTAssertTrue(options[1].isDolbyVision)
        XCTAssertFalse(options[1].isCurrent)

        XCTAssertEqual(options[2].mediaIndex, 1)
        XCTAssertEqual(options[2].partIndex, 0)
        XCTAssertEqual(options[2].title, "1080p · H264 · SDR · MP4 · 8.0 Mbps")
        XCTAssertFalse(options[2].isDolbyVision)
        XCTAssertFalse(options[2].isCurrent)
    }

    func testVersionOptionsFlagCurrentSelection() throws {
        let item = try multiVersionItem()
        let options = PlaybackVersionListing.options(item: item, currentMediaIndex: 1,
                                                     currentPartIndex: 0)
        XCTAssertEqual(options.filter(\.isCurrent).map(\.id), ["1-0"])
    }

    func testVersionSwitchLaunchPreservesPlayhead() throws {
        let item = try multiVersionItem()
        let launch = try XCTUnwrap(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 1, partIndex: 0,
            playheadSeconds: 138.348
        ))
        XCTAssertEqual(launch.ratingKey, "9001")
        XCTAssertEqual(launch.mediaIndex, 1)
        XCTAssertEqual(launch.partIndex, 0)
        XCTAssertFalse(launch.startFromBeginning)
        XCTAssertEqual(launch.startAtMs, 138_348)

        let secondPart = try XCTUnwrap(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 0, partIndex: 1,
            playheadSeconds: 42
        ))
        XCTAssertEqual(secondPart.mediaIndex, 0)
        XCTAssertEqual(secondPart.partIndex, 1)
        XCTAssertEqual(secondPart.startAtMs, 42_000)

        XCTAssertNil(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 5, partIndex: 0,
            playheadSeconds: 10
        ))
        XCTAssertNil(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 1, partIndex: 3,
            playheadSeconds: 10
        ))

        let clamped = try XCTUnwrap(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 1, partIndex: 0,
            playheadSeconds: -5
        ))
        XCTAssertEqual(clamped.startAtMs, 0)
        let nonFinite = try XCTUnwrap(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 1, partIndex: 0,
            playheadSeconds: .nan
        ))
        XCTAssertEqual(nonFinite.startAtMs, 0)
    }
}
