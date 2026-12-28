import XCTest
@testable import PlaybackKit

/// Pure subtitle listing tests: label honesty ("Engine native" iff the
/// backend renders the track itself) and the C-key / menu cycle order.
final class SubtitleTrackListingTests: XCTestCase {
    func testModeLabelIsEngineNativeOnlyWhenBackendRendersTrack() {
        XCTAssertEqual(SubtitleTrackPresentation.modeLabel(isNativelyRendered: true), "Engine native")
        XCTAssertEqual(SubtitleTrackPresentation.modeLabel(isNativelyRendered: false), "Overlay")

        let native = EngineSubtitleTrack(id: 1, name: "English", codec: "webvtt", language: "eng",
                                         isNativelyRenderedSubtitle: true)
        let overlay = EngineSubtitleTrack(id: 2, name: "English", codec: "subrip", language: "eng",
                                          isNativelyRenderedSubtitle: false)
        let nativeLabel = SubtitleTrackPresentation.label(for: native)
        XCTAssertEqual(nativeLabel.modeLabel, "Engine native")
        XCTAssertTrue(nativeLabel.isNativelyRendered)
        XCTAssertTrue(nativeLabel.title.hasSuffix(" · Engine native"))
        let overlayLabel = SubtitleTrackPresentation.label(for: overlay)
        XCTAssertEqual(overlayLabel.modeLabel, "Overlay")
        XCTAssertFalse(overlayLabel.isNativelyRendered)
        XCTAssertTrue(overlayLabel.title.hasSuffix(" · Overlay"))
    }

    func testLabelListsLanguageCodecFlagsAndMode() {
        let track = EngineSubtitleTrack(
            id: 4, name: "SDH", codec: "subrip", language: "jpn",
            isForced: true, isHearingImpaired: true, isCommentary: true, isExternal: true,
            isNativelyRenderedSubtitle: false
        )
        let label = SubtitleTrackPresentation.label(for: track)
        XCTAssertEqual(label.title, "Japanese · subrip · Forced · SDH · Commentary · External · Overlay")
        XCTAssertEqual(label.modeLabel, "Overlay")
        XCTAssertFalse(label.isNativelyRendered)

        // Flags are only named when actually set.
        let plain = EngineSubtitleTrack(id: 6, name: "English", codec: "ass", language: "eng")
        XCTAssertEqual(SubtitleTrackPresentation.label(for: plain).title, "English · ass · Overlay")
    }

    func testLabelFallsBackToNameThenTrackID() {
        // No language code: the track name is used (trimmed).
        let named = EngineSubtitleTrack(id: 5, name: "  Signs  ", codec: "hdmv_pgs_subtitle",
                                        language: nil, isNativelyRenderedSubtitle: true)
        XCTAssertEqual(SubtitleTrackPresentation.label(for: named).title,
                       "Signs · hdmv_pgs_subtitle · Engine native")

        // Nothing but the id: "Track <id>" precedes the mode.
        let bare = EngineSubtitleTrack(id: 7, name: " ", codec: "", language: nil)
        XCTAssertEqual(SubtitleTrackPresentation.label(for: bare).title, "Track 7 · Overlay")

        // Unknown ISO code falls back to the upper-cased code, never invented language names.
        let unknown = EngineSubtitleTrack(id: 8, name: "ignored", codec: "ass", language: "qaa")
        XCTAssertEqual(SubtitleTrackPresentation.label(for: unknown).title, "QAA · ass · Overlay")
    }

    func testCycleOrderIsOffThenEachTrackThenOff() {
        let ids = [11, 22, 33]
        XCTAssertEqual(SubtitleTrackPresentation.nextSelection(trackIDs: ids, selectedTrackID: nil), 11)
        XCTAssertEqual(SubtitleTrackPresentation.nextSelection(trackIDs: ids, selectedTrackID: 11), 22)
        XCTAssertEqual(SubtitleTrackPresentation.nextSelection(trackIDs: ids, selectedTrackID: 22), 33)
        XCTAssertNil(SubtitleTrackPresentation.nextSelection(trackIDs: ids, selectedTrackID: 33))

        // Unknown/stale selection behaves like off.
        XCTAssertEqual(SubtitleTrackPresentation.nextSelection(trackIDs: ids, selectedTrackID: 99), 11)

        // Single track: off -> track -> off.
        XCTAssertEqual(SubtitleTrackPresentation.nextSelection(trackIDs: [5], selectedTrackID: nil), 5)
        XCTAssertNil(SubtitleTrackPresentation.nextSelection(trackIDs: [5], selectedTrackID: 5))

        // Empty listing: always off.
        XCTAssertNil(SubtitleTrackPresentation.nextSelection(trackIDs: [], selectedTrackID: nil))
        XCTAssertNil(SubtitleTrackPresentation.nextSelection(trackIDs: [], selectedTrackID: 5))
    }

    func testBurnInModeLabelRequiresExplicitSignal() {
        XCTAssertEqual(SubtitleDeliveryMode.engineNative.label, "Engine native")
        XCTAssertEqual(SubtitleDeliveryMode.overlay.label, "Overlay")
        XCTAssertEqual(SubtitleDeliveryMode.burnIn.label, "Burn-in")
        XCTAssertEqual(SubtitleTrackPresentation.burnInModeLabel, "Burn-in")

        XCTAssertEqual(SubtitleTrackPresentation.deliveryMode(isNativelyRendered: false), .overlay)
        XCTAssertEqual(SubtitleTrackPresentation.deliveryMode(isNativelyRendered: true), .engineNative)
        XCTAssertEqual(SubtitleTrackPresentation.deliveryMode(isNativelyRendered: false, isBurnedIn: true),
                       .burnIn)
        // Burn-in wins over native/cue flags: burned pixels are not a selectable rendition.
        XCTAssertEqual(SubtitleTrackPresentation.deliveryMode(isNativelyRendered: true, isBurnedIn: true),
                       .burnIn)
        XCTAssertEqual(SubtitleTrackPresentation.modeLabel(isNativelyRendered: false, isBurnedIn: true),
                       "Burn-in")

        let track = EngineSubtitleTrack(id: 3, name: "English", codec: "hdmv_pgs_subtitle",
                                        language: "eng", isNativelyRenderedSubtitle: false)
        let burned = SubtitleTrackPresentation.label(for: track, isBurnedIn: true)
        XCTAssertEqual(burned.title, "English · hdmv_pgs_subtitle · Burn-in")
        XCTAssertEqual(burned.modeLabel, "Burn-in")
        // Default (no burn-in signal) stays honest: overlay, never burn-in on a guess.
        XCTAssertEqual(SubtitleTrackPresentation.label(for: track).title,
                       "English · hdmv_pgs_subtitle · Overlay")
    }

    func testAudioCycleWrapsWithNoOffState() {
        let ids = [1, 2, 3]
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: ids, selectedTrackID: nil), 1)
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: ids, selectedTrackID: 1), 2)
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: ids, selectedTrackID: 2), 3)
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: ids, selectedTrackID: 3), 1)
        // Unknown/stale selection starts at the first track, never nil.
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: ids, selectedTrackID: 99), 1)
        XCTAssertEqual(TrackSelectionCycle.nextWrappingSelection(trackIDs: [7], selectedTrackID: 7), 7)
        XCTAssertNil(TrackSelectionCycle.nextWrappingSelection(trackIDs: [], selectedTrackID: nil))
        XCTAssertNil(TrackSelectionCycle.nextWrappingSelection(trackIDs: [], selectedTrackID: 1))
        // Subtitle cycle remains the off-bounded variant.
        XCTAssertEqual(TrackSelectionCycle.nextSelection(trackIDs: ids, selectedTrackID: nil), 1)
        XCTAssertNil(TrackSelectionCycle.nextSelection(trackIDs: ids, selectedTrackID: 3))
    }
}
