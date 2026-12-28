import XCTest
@testable import PlaybackKit

final class SubtitleOverlayTests: XCTestCase {
    private func cue(_ id: Int, _ startMs: Int, _ endMs: Int, text: String = "line") -> SubtitleCue {
        SubtitleCue(id: id, startMs: startMs, endMs: endMs, line: SubtitleLine(text: text))
    }

    // MARK: - Selection

    func testActiveCuesUseHalfOpenWindows() {
        let cues = [
            cue(1, 1000, 3000, text: "one"),
            cue(3, 5000, 6000, text: "three"),
            cue(2, 3000, 5000, text: "two"),
        ]
        let sorted = cues.sorted { $0.startMs < $1.startMs }

        XCTAssertTrue(SubtitleOverlaySelector.activeCues(atMs: 999, in: sorted).isEmpty)
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 1000, in: sorted).map(\.id), [1])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 2999, in: sorted).map(\.id), [1])
        // End is exclusive, so the next cue starts exactly where the previous ends.
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 3000, in: sorted).map(\.id), [2])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 4999, in: sorted).map(\.id), [2])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 5000, in: sorted).map(\.id), [3])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 5999, in: sorted).map(\.id), [3])
        XCTAssertTrue(SubtitleOverlaySelector.activeCues(atMs: 6000, in: sorted).isEmpty)

        // Zero-length (and inverted, which clamps to zero-length) cues never show.
        let zero = cue(4, 2000, 2000)
        let inverted = cue(5, 2000, 1500)
        XCTAssertEqual(inverted.startMs, 2000)
        XCTAssertEqual(inverted.endMs, 2000)
        XCTAssertFalse(zero.isActive(atMs: 2000))
        XCTAssertTrue(SubtitleOverlaySelector.activeCues(atMs: 2000, in: [zero, inverted]).isEmpty)

        XCTAssertTrue(SubtitleOverlaySelector.activeCues(atMs: 0, in: []).isEmpty)
        XCTAssertTrue(SubtitleOverlaySelector.activeLines(atMs: 0, in: []).isEmpty)
    }

    func testOverlappingCuesAllReturnedInOrderWithLineMetadata() {
        let placement = SubtitlePlacement(horizontal: 0.25, vertical: 0.8)
        let lineA = SubtitleLine(text: "A")
        let lineB = SubtitleLine(text: "B", placement: placement, isForced: true, isBitmap: true)
        let lineC = SubtitleLine(text: "C")
        let lineD = SubtitleLine(text: "D")
        let cues = [
            SubtitleCue(id: 1, startMs: 1000, endMs: 4000, line: lineA),
            SubtitleCue(id: 2, startMs: 2000, endMs: 3000, line: lineB),
            SubtitleCue(id: 3, startMs: 2500, endMs: 5000, line: lineC),
            SubtitleCue(id: 4, startMs: 0, endMs: 1000, line: lineD),
        ]

        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 2500, in: cues).map(\.id), [1, 2, 3])
        XCTAssertEqual(SubtitleOverlaySelector.activeLines(atMs: 2500, in: cues), [lineA, lineB, lineC])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 1000, in: cues).map(\.id), [1])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 2999, in: cues).map(\.id), [1, 2, 3])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 3000, in: cues).map(\.id), [1, 3])
        XCTAssertEqual(SubtitleOverlaySelector.activeCues(atMs: 4000, in: cues).map(\.id), [3])
        XCTAssertTrue(SubtitleOverlaySelector.activeCues(atMs: 5000, in: cues).isEmpty)

        let active = SubtitleOverlaySelector.activeCues(atMs: 2500, in: cues)
        XCTAssertTrue(active[1].line.isForced)
        XCTAssertTrue(active[1].line.isBitmap)
        XCTAssertEqual(active[1].line.placement, placement)
        let plain = SubtitleLine(text: "plain")
        XCTAssertNil(plain.placement)
        XCTAssertFalse(plain.isForced)
        XCTAssertFalse(plain.isBitmap)
    }

    // MARK: - Formatting

    func testFormatterStripsAssOverrideTags() {
        XCTAssertEqual(
            SubtitleTextFormatter.format("{\\an8}{\\pos(320,240)}Hello {\\i1}world{\\i0}!"),
            "Hello world!"
        )
        XCTAssertEqual(SubtitleTextFormatter.format("{\\fad(200,200)}Plain line"), "Plain line")
        XCTAssertEqual(
            SubtitleTextFormatter.format("{\\b1}Start{\\b0} middle {\\c&H00FF00&}end"),
            "Start middle end"
        )
        XCTAssertEqual(SubtitleTextFormatter.format("A{}B"), "AB")
        // Unterminated override block is stripped through the end of the cue.
        XCTAssertEqual(SubtitleTextFormatter.format("Visible {\\pos(10,10"), "Visible")
        XCTAssertEqual(SubtitleTextFormatter.format("{\\an8}"), "")
    }

    func testFormatterHandlesBreakTagsAndWhitespaceCleanup() {
        XCTAssertEqual(SubtitleTextFormatter.format("First\\NSecond\\nThird"), "First\nSecond\nThird")
        XCTAssertEqual(SubtitleTextFormatter.format("Left\\hRight\\h!"), "Left Right !")
        XCTAssertEqual(SubtitleTextFormatter.format("a\r\nb\rc"), "a\nb\nc")
        XCTAssertEqual(SubtitleTextFormatter.format("  a   b  \n\n  \n c "), "a b\nc")
        XCTAssertEqual(SubtitleTextFormatter.format("\tone\t\ttwo\t"), "one two")
        XCTAssertEqual(SubtitleTextFormatter.format("  \\N \\N  "), "")
        XCTAssertEqual(SubtitleTextFormatter.format(""), "")
        XCTAssertEqual(SubtitleTextFormatter.format("   "), "")
        XCTAssertEqual(
            SubtitleTextFormatter.format("{\\i1}Spaced{\\i0}\\N\\h{\\b1}Line{\\b0}"),
            "Spaced\nLine"
        )
    }

    func testFormatterKeepsUnknownEscapesAndUnicode() {
        XCTAssertEqual(SubtitleTextFormatter.format("C:\\path\\file"), "C:\\path\\file")
        XCTAssertEqual(SubtitleTextFormatter.format("50\\% done"), "50\\% done")
        XCTAssertEqual(SubtitleTextFormatter.format("5\\x10"), "5\\x10")
        XCTAssertEqual(SubtitleTextFormatter.format("你好 {\\i1}世界"), "你好 世界")
        XCTAssertEqual(SubtitleTextFormatter.format("Été \\N déjà vu"), "Été\ndéjà vu")
        // A lone trailing backslash is kept, not dropped.
        XCTAssertEqual(SubtitleTextFormatter.format("end\\"), "end\\")
    }

    func testFormatterFlattensRichRuns() {
        let runs = [
            SubtitleRichRun(text: "{\\i1}Hello ", isItalic: true),
            SubtitleRichRun(text: "world", isBold: true),
            SubtitleRichRun(text: "\\Nagain"),
        ]
        XCTAssertEqual(SubtitleTextFormatter.flatten(runs), "Hello world\nagain")
        XCTAssertEqual(SubtitleTextFormatter.flatten([]), "")
        XCTAssertEqual(SubtitleTextFormatter.flatten([SubtitleRichRun(text: "  {\\an8}  ")]), "")
        XCTAssertEqual(SubtitleTextFormatter.flatten([SubtitleRichRun(text: "A\\hB", isBold: true)]), "A B")
    }

    // MARK: - Style

    func testSubtitleStyleMapsPreferencesAndClamps() {
        let preferences = PlayerPreferences(subtitleScale: 1.5, subtitleBackground: 0.8)
        let style = SubtitleStyle(preferences: preferences)
        XCTAssertEqual(style.scale, 1.5)
        XCTAssertEqual(style.weight, .semibold)
        XCTAssertEqual(style.backgroundOpacity, 0.8)
        XCTAssertEqual(style.bottomInset, 28)
        XCTAssertEqual(style.fontSize, 33, accuracy: 0.001)

        let custom = SubtitleStyle(preferences: preferences, weight: .bold, bottomInset: 40)
        XCTAssertEqual(custom.weight, .bold)
        XCTAssertEqual(custom.bottomInset, 40)
        XCTAssertEqual(SubtitleWeight.bold.rawValue, 700)
        XCTAssertEqual(SubtitleWeight.regular.rawValue, 400)

        let defaults = SubtitleStyle(preferences: .defaults)
        XCTAssertEqual(defaults.scale, 1.0)
        XCTAssertEqual(defaults.fontSize, 22)
        XCTAssertEqual(defaults.backgroundOpacity, 0.6)

        let clamped = SubtitleStyle(scale: 99, weight: .regular, backgroundOpacity: -2, bottomInset: -5)
        XCTAssertEqual(clamped.scale, 2.5)
        XCTAssertEqual(clamped.backgroundOpacity, 0)
        XCTAssertEqual(clamped.bottomInset, 0)
        XCTAssertEqual(clamped.fontSize, 55, accuracy: 0.001)

        let nonFinite = SubtitleStyle(scale: .nan, backgroundOpacity: .infinity, bottomInset: .nan)
        XCTAssertEqual(nonFinite.scale, 1.0)
        XCTAssertEqual(nonFinite.backgroundOpacity, 0.6)
        XCTAssertEqual(nonFinite.bottomInset, SubtitleStyle.defaultBottomInset)
    }
}
