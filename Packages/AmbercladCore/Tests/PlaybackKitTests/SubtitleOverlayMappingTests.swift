import XCTest
@testable import PlaybackKit

final class SubtitleOverlayMappingTests: XCTestCase {
    // MARK: - Placement

    func testPlacementMapsNumpadAlignmentToFractions() {
        let expected: [Int: (Double, Double)] = [
            1: (0, 1), 2: (0.5, 1), 3: (1, 1),
            4: (0, 0.5), 5: (0.5, 0.5), 6: (1, 0.5),
            7: (0, 0), 8: (0.5, 0), 9: (1, 0),
        ]
        for (alignment, fractions) in expected {
            let mapped = SubtitleCueMapping.placement(
                from: EngineSubtitlePlacement(alignment: alignment, position: nil)
            )
            XCTAssertEqual(mapped, SubtitlePlacement(horizontal: fractions.0, vertical: fractions.1),
                           "alignment \(alignment)")
        }
        XCTAssertNil(SubtitleCueMapping.placement(from: nil))
        XCTAssertNil(SubtitleCueMapping.placement(from: EngineSubtitlePlacement()))
        XCTAssertNil(SubtitleCueMapping.placement(from: EngineSubtitlePlacement(alignment: 0)))
        XCTAssertNil(SubtitleCueMapping.placement(from: EngineSubtitlePlacement(alignment: 10)))
    }

    func testPlacementPositionWinsPerAxisAndClamps() {
        let plain = EngineSubtitlePlacement(alignment: 8, position: CGPoint(x: 0.25, y: 0.75))
        XCTAssertEqual(SubtitleCueMapping.placement(from: plain),
                       SubtitlePlacement(horizontal: 0.25, vertical: 0.75))

        // Off-picture anchors clamp to the visible edge.
        let offLeft = EngineSubtitlePlacement(alignment: 5, position: CGPoint(x: -0.4, y: 1.8))
        XCTAssertEqual(SubtitleCueMapping.placement(from: offLeft),
                       SubtitlePlacement(horizontal: 0, vertical: 1))
        let offRight = EngineSubtitlePlacement(alignment: 5, position: CGPoint(x: 2, y: -3))
        XCTAssertEqual(SubtitleCueMapping.placement(from: offRight),
                       SubtitlePlacement(horizontal: 1, vertical: 0))

        // A non-finite position axis falls back to the alignment for that axis.
        let partial = EngineSubtitlePlacement(alignment: 3, position: CGPoint(x: .nan, y: 0.2))
        XCTAssertEqual(SubtitleCueMapping.placement(from: partial),
                       SubtitlePlacement(horizontal: 1, vertical: 0.2))

        // Non-finite position with no alignment yields no placement.
        let unusable = EngineSubtitlePlacement(position: CGPoint(x: CGFloat.infinity, y: .nan))
        XCTAssertNil(SubtitleCueMapping.placement(from: unusable))
    }

    // MARK: - Cue → line

    func testPlainTextCueIsFormattedAndKeepsPlacementAndForcedFlag() {
        let cue = EngineSubtitleCue(
            id: 7, startMs: 1000, endMs: 2000,
            text: "{\\an8}Hello\\N  {\\i1}world{\\i0}  ",
            placement: EngineSubtitlePlacement(alignment: 8, position: nil),
            isForced: true
        )
        let mapped = SubtitleCueMapping.overlayCue(from: cue)
        XCTAssertEqual(mapped.id, 7)
        XCTAssertEqual(mapped.startMs, 1000)
        XCTAssertEqual(mapped.endMs, 2000)
        XCTAssertEqual(mapped.line.text, "Hello\nworld")
        XCTAssertEqual(mapped.line.placement, SubtitlePlacement(horizontal: 0.5, vertical: 0))
        XCTAssertTrue(mapped.line.isForced)
        XCTAssertFalse(mapped.line.isBitmap)
        XCTAssertNil(mapped.line.richRuns)
    }

    func testRichTextCueKeepsFormattedRunsAndFlags() {
        let cue = EngineSubtitleCue(
            id: 8, startMs: 0, endMs: 500,
            text: "Hello world",
            richRuns: [
                SubtitleRichRun(text: "{\\i1}Hello ", isItalic: true),
                SubtitleRichRun(text: "world", isBold: true),
            ],
            placement: nil,
            isForced: false
        )
        let line = SubtitleCueMapping.line(from: cue)
        XCTAssertFalse(line.isBitmap)
        XCTAssertNil(line.placement)
        XCTAssertEqual(line.text, "Hello world")
        XCTAssertEqual(line.richRuns, [
            SubtitleRichRun(text: "Hello ", isItalic: true),
            SubtitleRichRun(text: "world", isBold: true),
        ])
    }

    func testEmptyRichRunsDegradeToEmptyPlainLine() {
        let cue = EngineSubtitleCue(id: 9, startMs: 0, endMs: 100,
                                    text: "", richRuns: [SubtitleRichRun(text: "{\\an8}  ")], isForced: false)
        let line = SubtitleCueMapping.line(from: cue)
        XCTAssertEqual(line.text, "")
        XCTAssertNil(line.richRuns)
    }

    func testBitmapCueIsFlaggedAndForcedComesFromCueOrImage() {
        let image = EngineSubtitleImage(
            cgImage: Self.onePixelImage(),
            position: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
            canvasSize: .zero,
            isForced: true
        )
        let cue = EngineSubtitleCue(
            id: 10, startMs: 3000, endMs: 4000,
            text: nil, image: image,
            placement: EngineSubtitlePlacement(alignment: 2, position: nil),
            isForced: false
        )
        let line = SubtitleCueMapping.line(from: cue)
        XCTAssertTrue(line.isBitmap)
        XCTAssertTrue(line.isForced)
        XCTAssertEqual(line.text, "")
        XCTAssertNil(line.richRuns)
        XCTAssertEqual(line.placement, SubtitlePlacement(horizontal: 0.5, vertical: 1))

        let cueForced = EngineSubtitleCue(
            id: 11, startMs: 0, endMs: 100, image: EngineSubtitleImage(
                cgImage: Self.onePixelImage(), position: .zero
            ), isForced: true
        )
        XCTAssertTrue(SubtitleCueMapping.line(from: cueForced).isForced)
    }

    func testOverlayCuesMapInInputOrder() {
        let cues = [
            EngineSubtitleCue(id: 3, startMs: 100, endMs: 200, text: "c"),
            EngineSubtitleCue(id: 1, startMs: 0, endMs: 150, text: "a"),
            EngineSubtitleCue(id: 2, startMs: 50, endMs: 60, text: "b"),
        ]
        let mapped = SubtitleCueMapping.overlayCues(from: cues)
        XCTAssertEqual(mapped.map(\.id), [3, 1, 2])
        XCTAssertEqual(mapped.map(\.line.text), ["c", "a", "b"])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 120, in: mapped).map(\.id), [3, 1])
    }

    // MARK: - Rich-run formatting

    func testFormatRunsPreservesStylesAndWhitespaceAcrossRuns() {
        let runs = [
            SubtitleRichRun(text: "{\\i1}Hello ", isItalic: true),
            SubtitleRichRun(text: "world", isBold: true),
            SubtitleRichRun(text: "\\Nagain "),
            SubtitleRichRun(text: "{\\b1}bold{\\b0}", isItalic: true),
        ]
        let formatted = SubtitleTextFormatter.formatRuns(runs)
        XCTAssertEqual(formatted.map(\.text).joined(), "Hello world\nagain bold")
        XCTAssertEqual(formatted, [
            SubtitleRichRun(text: "Hello ", isItalic: true),
            SubtitleRichRun(text: "world\n", isBold: true),
            SubtitleRichRun(text: "again "),
            SubtitleRichRun(text: "bold", isItalic: true),
        ])
    }

    func testFormatRunsMergesSameStyleAndDropsEmptyLines() {
        let runs = [
            SubtitleRichRun(text: "  ", isBold: true),
            SubtitleRichRun(text: "A  ", isBold: true),
            SubtitleRichRun(text: "B", isBold: true),
            SubtitleRichRun(text: "\\N\\N \\n "),
            SubtitleRichRun(text: "C", isItalic: true),
        ]
        let formatted = SubtitleTextFormatter.formatRuns(runs)
        XCTAssertEqual(formatted, [
            SubtitleRichRun(text: "A B\n", isBold: true),
            SubtitleRichRun(text: "C", isItalic: true),
        ])
        XCTAssertEqual(SubtitleTextFormatter.formatRuns([]), [])
        XCTAssertEqual(SubtitleTextFormatter.formatRuns([SubtitleRichRun(text: "{\\an8}\\N ")]), [])
    }

    func testFormatRunsMatchesFlattenForSimpleRuns() {
        let cases: [[SubtitleRichRun]] = [
            [SubtitleRichRun(text: "Plain text")],
            [SubtitleRichRun(text: "{\\i1}One"), SubtitleRichRun(text: " two{\\i0}\\Nthree", isBold: true)],
            [SubtitleRichRun(text: "  spaced   out  ", isItalic: true)],
        ]
        for runs in cases {
            XCTAssertEqual(
                SubtitleTextFormatter.formatRuns(runs).map(\.text).joined(),
                SubtitleTextFormatter.flatten(runs)
            )
        }
    }

    // MARK: - Clock

    func testClockFloorsSecondsToMilliseconds() {
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: 0), 0)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: -3), 0)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: .nan), 0)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: .infinity), 0)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: 1.2349), 1234)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: 2.9999), 2999)
        XCTAssertEqual(SubtitleOverlayClock.timeMs(forSeconds: 3.0), 3000)
    }

    // MARK: - Visibility

    func testOverlayHidesOnMiniHiddenClosingAndAwaitingAnchor() {
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(phase: .hidden, pipActive: false))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(phase: .mini, pipActive: false))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(phase: .closing, pipActive: false))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .awaitingAnchor(.inline), pipActive: false))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .awaitingAnchor(.fullscreen), pipActive: false))
    }

    func testOverlayShowsInlineFullscreenAndTheirMorphFlights() {
        XCTAssertTrue(SubtitleOverlayVisibility.showsOverlay(phase: .inline, pipActive: false))
        XCTAssertTrue(SubtitleOverlayVisibility.showsOverlay(phase: .fullscreen, pipActive: false))
        XCTAssertTrue(SubtitleOverlayVisibility.showsOverlay(
            phase: .tracking(.restore, .miniScroll), pipActive: false))
        XCTAssertTrue(SubtitleOverlayVisibility.showsOverlay(
            phase: .settling(.fullscreen, committed: true), pipActive: false))
        XCTAssertTrue(SubtitleOverlayVisibility.showsOverlay(
            phase: .tracking(.minimize, .navigation), pipActive: false))
    }

    func testOverlayHidesForPiPNativeTrackAndBurnIn() {
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .inline, pipActive: true))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .fullscreen, pipActive: true))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .inline, pipActive: false, nativeTrackActive: true))
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .inline, pipActive: false, burnInActive: true))
        // Native/burn-in gates do not un-hide mini.
        XCTAssertFalse(SubtitleOverlayVisibility.showsOverlay(
            phase: .mini, pipActive: false, nativeTrackActive: true))
    }

    // MARK: - Helpers

    private static func onePixelImage() -> CGImage {
        let width = 1
        let height = 1
        var pixel: UInt8 = 0xFF
        let context = CGContext(
            data: &pixel, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        return context.makeImage()!
    }
}
