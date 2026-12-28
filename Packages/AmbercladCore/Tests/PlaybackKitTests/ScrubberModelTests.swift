import Foundation
import XCTest
@testable import PlaybackKit

final class ScrubberModelTests: XCTestCase {
    private func engineChapter(_ id: Int, _ name: String,
                               start: Double, duration: Double) -> EngineChapter {
        EngineChapter(id: id, name: name, startSeconds: start, durationSeconds: duration)
    }

    private func plexChapter(_ id: Int, _ title: String,
                             startMs: Int, endMs: Int) -> PlaybackChapter {
        PlaybackChapter(id: id, index: id, startMs: startMs, endMs: endMs, title: title)
    }

    // MARK: - Chapter spans

    func testEngineChaptersTakePrecedenceAndMapToFractions() {
        let engine = [
            engineChapter(1, "Opening", start: 0, duration: 300),
            engineChapter(2, "The Crossing", start: 300, duration: 600),
        ]
        let plex = [plexChapter(9, "Plex Fallback", startMs: 0, endMs: 900_000)]

        let spans = ScrubberChapters.spans(engine: engine, plex: plex, duration: 1200)
        XCTAssertEqual(spans, [
            ScrubberChapterSpan(id: 1, title: "Opening", startFraction: 0, endFraction: 0.25),
            ScrubberChapterSpan(id: 2, title: "The Crossing", startFraction: 0.25, endFraction: 0.75),
        ])
    }

    func testPlexChaptersAreTheFallbackOnlyWhenEngineReportsNone() {
        let plex = [
            plexChapter(10, "Chapter 1", startMs: 0, endMs: 600_000),
            plexChapter(11, "Chapter 2", startMs: 600_000, endMs: 1_200_000),
        ]
        let spans = ScrubberChapters.spans(engine: [], plex: plex, duration: 1200)
        XCTAssertEqual(spans.map(\.title), ["Chapter 1", "Chapter 2"])
        XCTAssertEqual(spans[0].startFraction, 0)
        XCTAssertEqual(spans[0].endFraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(spans[1].startFraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(spans[1].endFraction, 1)
    }

    func testNoChapterSourceIsSilent() {
        XCTAssertEqual(ScrubberChapters.spans(engine: [], plex: [], duration: 1200), [])
        // No seekable duration: never invent fractions.
        XCTAssertEqual(
            ScrubberChapters.spans(engine: [engineChapter(1, "A", start: 0, duration: 10)],
                                   plex: [], duration: 0),
            []
        )
        XCTAssertEqual(
            ScrubberChapters.spans(engine: [engineChapter(1, "A", start: 0, duration: 10)],
                                   plex: [], duration: .nan),
            []
        )
    }

    func testZeroDurationChapterResolvesToNextStartOrDuration() {
        let engine = [
            engineChapter(1, "A", start: 0, duration: 0),
            engineChapter(2, "B", start: 400, duration: 0),
            engineChapter(3, "C", start: 800, duration: 0),
        ]
        let spans = ScrubberChapters.spans(engine: engine, plex: [], duration: 1000)
        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].endFraction, 0.4, accuracy: 1e-9, "missing end uses next start")
        XCTAssertEqual(spans[1].endFraction, 0.8, accuracy: 1e-9)
        XCTAssertEqual(spans[2].endFraction, 1.0, accuracy: 1e-9, "last chapter uses the duration")
    }

    func testInvalidRowsAreDroppedAndEndsClampToDuration() {
        let engine = [
            engineChapter(1, "", start: -5, duration: 100),          // negative start: dropped
            engineChapter(2, "A", start: 0, duration: 1500),         // end beyond duration: clamp
            engineChapter(3, "B", start: 1200, duration: 100),       // start at/past end: dropped
            engineChapter(4, "C", start: 300, duration: 0),          // zero duration: end falls back to the duration (last chapter)
        ]
        let spans = ScrubberChapters.spans(engine: engine, plex: [], duration: 1000)
        XCTAssertEqual(spans.map(\.id), [2, 4])
        XCTAssertEqual(spans[0].startFraction, 0)
        XCTAssertEqual(spans[0].endFraction, 1, accuracy: 1e-9)
        XCTAssertEqual(spans[1].startFraction, 0.3, accuracy: 1e-9)
        XCTAssertEqual(spans[1].endFraction, 1, accuracy: 1e-9)
        XCTAssertEqual(spans.map(\.title), ["A", "C"])
    }

    func testEmptyEngineTitleFallsBackToChapterNumber() {
        let spans = ScrubberChapters.spans(
            engine: [engineChapter(1, "", start: 0, duration: 10),
                     engineChapter(2, "", start: 10, duration: 10)],
            plex: [], duration: 20
        )
        XCTAssertEqual(spans.map(\.title), ["Chapter 1", "Chapter 2"])
    }

    func testPlexRowsWithoutEndOffsetsUseNextStart() {
        // PlaybackMarkers.chapters sets end = max(endTimeOffset ?? start, start).
        let plex = [
            plexChapter(1, "First", startMs: 0, endMs: 0),
            plexChapter(2, "Second", startMs: 500_000, endMs: 500_000),
        ]
        let spans = ScrubberChapters.spans(engine: [], plex: plex, duration: 1000)
        XCTAssertEqual(spans[0].endFraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(spans[1].endFraction, 1, accuracy: 1e-9)
    }

    // MARK: - Active chapter / hover preview

    func testActiveSpanHalfOpenBoundariesAndLastIncludesEnd() {
        let spans = [
            ScrubberChapterSpan(id: 1, title: "One", startFraction: 0, endFraction: 0.25),
            ScrubberChapterSpan(id: 2, title: "Two", startFraction: 0.25, endFraction: 0.5),
        ]
        XCTAssertEqual(ScrubberChapters.activeSpan(atFraction: 0, in: spans)?.title, "One")
        XCTAssertEqual(ScrubberChapters.activeSpan(atFraction: 0.2499, in: spans)?.title, "One")
        XCTAssertEqual(ScrubberChapters.activeSpan(atFraction: 0.25, in: spans)?.title, "Two")
        XCTAssertEqual(ScrubberChapters.activeSpan(atFraction: 0.5, in: spans)?.title, "Two")
        XCTAssertNil(ScrubberChapters.activeSpan(atFraction: 0.6, in: spans))
        XCTAssertNil(ScrubberChapters.activeSpan(atFraction: 0.5, in: []))
    }

    func testActiveSpanReturnsNilInGaps() {
        let spans = [
            ScrubberChapterSpan(id: 1, title: "One", startFraction: 0, endFraction: 0.2),
            ScrubberChapterSpan(id: 2, title: "Two", startFraction: 0.6, endFraction: 1),
        ]
        XCTAssertNil(ScrubberChapters.activeSpan(atFraction: 0.4, in: spans))
        XCTAssertEqual(ScrubberChapters.activeSpan(atFraction: 0.7, in: spans)?.title, "Two")
    }

    func testHoverPreviewCarriesTimeAndChapterTitle() {
        let spans = [
            ScrubberChapterSpan(id: 1, title: "One", startFraction: 0, endFraction: 0.5),
            ScrubberChapterSpan(id: 2, title: "Two", startFraction: 0.5, endFraction: 1),
        ]
        XCTAssertEqual(
            ScrubberGeometry.hoverPreview(fraction: 0.75, duration: 1200, chapters: spans),
            ScrubberHoverPreview(timeSeconds: 900, chapterTitle: "Two")
        )
        // No chapters: time only, no invented title.
        XCTAssertEqual(
            ScrubberGeometry.hoverPreview(fraction: 0.5, duration: 1200, chapters: []),
            ScrubberHoverPreview(timeSeconds: 600, chapterTitle: nil)
        )
        // Fractions clamp; no duration = no preview.
        XCTAssertEqual(
            ScrubberGeometry.hoverPreview(fraction: 1.4, duration: 1200, chapters: spans),
            ScrubberHoverPreview(timeSeconds: 1200, chapterTitle: "Two")
        )
        XCTAssertNil(ScrubberGeometry.hoverPreview(fraction: 0.5, duration: 0, chapters: spans))
    }

    // MARK: - Geometry helpers

    func testFractionAndSecondsMappingClamps() {
        XCTAssertEqual(ScrubberGeometry.fraction(atX: 0, width: 400), 0)
        XCTAssertEqual(ScrubberGeometry.fraction(atX: 100, width: 400), 0.25)
        XCTAssertEqual(ScrubberGeometry.fraction(atX: -50, width: 400), 0)
        XCTAssertEqual(ScrubberGeometry.fraction(atX: 900, width: 400), 1)
        XCTAssertEqual(ScrubberGeometry.fraction(atX: 50, width: 0), 0)
        XCTAssertEqual(ScrubberGeometry.fraction(atX: .nan, width: 400), 0)

        XCTAssertEqual(ScrubberGeometry.seconds(atFraction: 0.25, duration: 1200), 300)
        XCTAssertEqual(ScrubberGeometry.seconds(atFraction: 2, duration: 1200), 1200)
        XCTAssertEqual(ScrubberGeometry.seconds(atFraction: -1, duration: 1200), 0)
        XCTAssertEqual(ScrubberGeometry.seconds(atFraction: 0.5, duration: .nan), 0)
    }

    // MARK: - Resident ranges

    func testResidentSpansClampSortAndMerge() {
        let spans = ScrubberGeometry.residentSpans(
            ranges: [300...600, 100...200, 150...450, 0...10, 590...1200, 2000...2100],
            duration: 1000
        )
        // 0...10, then 100...200 + 150...450 + 300...600 + 590...1200 merged → 100...1000.
        XCTAssertEqual(spans, [
            ScrubberFractionSpan(startFraction: 0, endFraction: 0.01),
            ScrubberFractionSpan(startFraction: 0.1, endFraction: 1),
        ])
    }

    func testResidentSpansEmptyOrInvalidIsSilent() {
        XCTAssertEqual(ScrubberGeometry.residentSpans(ranges: [], duration: 1000), [])
        XCTAssertEqual(ScrubberGeometry.residentSpans(ranges: [100...200], duration: 0), [])
        XCTAssertEqual(ScrubberGeometry.residentSpans(ranges: [100...100], duration: 1000), [])
        XCTAssertEqual(ScrubberGeometry.residentSpans(ranges: [1200...1300], duration: 1000), [])
    }
}
