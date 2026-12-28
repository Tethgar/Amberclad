import Foundation

/// One chapter span mapped onto scrubber fractions `[0, 1]` (Phase 5 Step 13
/// scrubber v2). `id` is the engine chapter id (or the Plex chapter id when
/// the Plex fallback is used); titles are never invented beyond the
/// `Chapter N` fallback for empty engine names.
public struct ScrubberChapterSpan: Sendable, Equatable, Hashable, Identifiable {
    public var id: Int
    public var title: String
    public var startFraction: Double
    public var endFraction: Double

    public init(id: Int, title: String, startFraction: Double, endFraction: Double) {
        self.id = id
        self.title = title
        self.startFraction = startFraction
        self.endFraction = endFraction
    }
}

/// One span on the scrub track in fractions (engine-resident seekable ranges,
/// drawn as the thin underline under the buffered fill).
public struct ScrubberFractionSpan: Sendable, Equatable, Hashable {
    public var startFraction: Double
    public var endFraction: Double

    public init(startFraction: Double, endFraction: Double) {
        self.startFraction = startFraction
        self.endFraction = endFraction
    }
}

/// Hover / drag preview at a fraction of the scrub track: the preview time
/// and (when chapters exist) the chapter under the pointer.
public struct ScrubberHoverPreview: Sendable, Equatable {
    public var timeSeconds: Double
    public var chapterTitle: String?

    public init(timeSeconds: Double, chapterTitle: String?) {
        self.timeSeconds = timeSeconds
        self.chapterTitle = chapterTitle
    }
}

/// Pure chapter-span mapping for the scrub bar.
///
/// Sources, in order: engine-reported chapters (`EngineChapter`, the
/// authoritative media chapters the engine actually loaded); when the engine
/// reports none, Plex `PlaybackMarkers.chapters(from:)` rows as a fallback;
/// when both are absent, no spans at all (the bar stays silent — no fake
/// chapter ticks). Rows with unusable starts are dropped, ends are clamped to
/// the duration, missing/zero ends resolve to the next chapter start (or the
/// duration for the last chapter), and fractions are clamped to `[0, 1]`.
public enum ScrubberChapters {
    private struct RawChapter {
        var id: Int
        var title: String
        var start: Double
        var end: Double?
    }

    public static func spans(engine: [EngineChapter],
                             plex: [PlaybackChapter],
                             duration: Double) -> [ScrubberChapterSpan] {
        guard duration.isFinite, duration > 0 else { return [] }
        let raw: [RawChapter]
        if !engine.isEmpty {
            raw = engine.map { chapter in
                RawChapter(
                    id: chapter.id,
                    title: chapter.name,
                    start: chapter.startSeconds,
                    end: chapter.durationSeconds > 0
                        ? chapter.startSeconds + chapter.durationSeconds
                        : nil
                )
            }
        } else if !plex.isEmpty {
            raw = plex.map { chapter in
                RawChapter(
                    id: chapter.id,
                    title: chapter.title,
                    start: Double(chapter.startMs) / 1000,
                    end: Double(max(chapter.endMs, chapter.startMs)) / 1000
                )
            }
        } else {
            return []
        }

        let sorted = raw
            .filter { $0.start.isFinite && $0.start >= 0 && $0.start < duration }
            .sorted { $0.start < $1.start }

        var spans: [ScrubberChapterSpan] = []
        for (index, chapter) in sorted.enumerated() {
            let nextStart = index + 1 < sorted.count ? sorted[index + 1].start : duration
            var end = nextStart
            if let reported = chapter.end, reported.isFinite, reported > chapter.start {
                end = reported
            }
            end = min(max(end, chapter.start), duration)
            guard end - chapter.start > 0.0005 else { continue }
            let title = chapter.title.isEmpty ? "Chapter \(spans.count + 1)" : chapter.title
            spans.append(ScrubberChapterSpan(
                id: chapter.id,
                title: title,
                startFraction: ScrubberGeometry.clampFraction(chapter.start / duration),
                endFraction: ScrubberGeometry.clampFraction(end / duration)
            ))
        }
        return spans
    }

    /// The chapter containing `fraction`: half-open spans `[start, end)`; the
    /// final span also owns fraction `1` (the end of the track). Returns nil
    /// when there are no spans or the fraction sits in a gap between chapters.
    public static func activeSpan(atFraction fraction: Double,
                                  in spans: [ScrubberChapterSpan]) -> ScrubberChapterSpan? {
        let clamped = ScrubberGeometry.clampFraction(fraction)
        for (index, span) in spans.enumerated() {
            let inside = clamped >= span.startFraction
                && (clamped < span.endFraction
                    || (index == spans.count - 1 && clamped <= span.endFraction))
            if inside { return span }
        }
        return nil
    }
}

/// Pure scrub-bar geometry: fraction ↔ time mapping, hover preview and
/// engine-resident range projection. All inputs clamp; non-finite values map
/// to a neutral zero rather than producing NaN layout.
public enum ScrubberGeometry {
    public static func clampFraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    public static func fraction(atX x: Double, width: Double) -> Double {
        guard x.isFinite, width.isFinite, width > 0 else { return 0 }
        return clampFraction(x / width)
    }

    public static func seconds(atFraction fraction: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return clampFraction(fraction) * duration
    }

    /// Preview time + chapter title at the hovered/dragged fraction. Nil when
    /// there is no seekable duration (nothing honest to preview).
    public static func hoverPreview(fraction: Double,
                                    duration: Double,
                                    chapters: [ScrubberChapterSpan]) -> ScrubberHoverPreview? {
        guard duration.isFinite, duration > 0 else { return nil }
        let clamped = clampFraction(fraction)
        return ScrubberHoverPreview(
            timeSeconds: clamped * duration,
            chapterTitle: ScrubberChapters.activeSpan(atFraction: clamped, in: chapters)?.title
        )
    }

    /// Engine-resident ranges (`PlaybackCoordinator.residentRanges`, seconds)
    /// projected to clamped, sorted, overlapping-merged fraction spans. Empty
    /// input returns no spans — the bar then draws the buffered fill only.
    public static func residentSpans(ranges: [ClosedRange<Double>],
                                     duration: Double) -> [ScrubberFractionSpan] {
        guard duration.isFinite, duration > 0 else { return [] }
        let clamped: [ScrubberFractionSpan] = ranges.compactMap { range in
            guard range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
            let lower = max(0, range.lowerBound)
            let upper = min(duration, range.upperBound)
            guard upper > lower else { return nil }
            return ScrubberFractionSpan(
                startFraction: clampFraction(lower / duration),
                endFraction: clampFraction(upper / duration)
            )
        }
        .sorted { lhs, rhs in
            lhs.startFraction != rhs.startFraction
                ? lhs.startFraction < rhs.startFraction
                : lhs.endFraction < rhs.endFraction
        }
        var merged: [ScrubberFractionSpan] = []
        for span in clamped {
            if let last = merged.last, span.startFraction <= last.endFraction + 0.0005 {
                merged[merged.count - 1].endFraction = max(last.endFraction, span.endFraction)
            } else {
                merged.append(span)
            }
        }
        return merged
    }
}
