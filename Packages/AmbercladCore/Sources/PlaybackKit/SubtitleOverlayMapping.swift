import Foundation

/// Pure mapping from the engine subtitle-cue mirror (`EngineSubtitleCue`) to
/// the overlay selection model (`SubtitleCue` / `SubtitleLine`). Formatting
/// happens here once per cue array change (never per tick); the overlay view
/// then selects active cues with `SubtitleOverlaySelector`.
public enum SubtitleCueMapping {
    /// Normalized overlay placement for an engine text placement:
    /// - `position` (ASS `\pos`) wins per axis and is clamped to `0...1`
    ///   (a cue anchored off-picture is drawn at the nearest visible edge);
    /// - otherwise the numpad `alignment` (`\an` 1...9) maps to the matching
    ///   anchor fraction (1/4/7 left, 2/5/8 centre, 3/6/9 right; 1–3 bottom,
    ///   4–6 middle, 7–9 top);
    /// - `nil`/unknown placement returns `nil` (host default: bottom-centre).
    public static func placement(from placement: EngineSubtitlePlacement?) -> SubtitlePlacement? {
        guard let placement else { return nil }
        let alignment = alignmentFractions(placement.alignment)
        let positionX = placement.position.flatMap { clampedFraction($0.x) }
        let positionY = placement.position.flatMap { clampedFraction($0.y) }
        let horizontal = positionX ?? alignment.horizontal
        let vertical = positionY ?? alignment.vertical
        guard horizontal != nil || vertical != nil else { return nil }
        return SubtitlePlacement(horizontal: horizontal, vertical: vertical)
    }

    /// Overlay line for one engine cue: plain and rich text are formatted with
    /// `SubtitleTextFormatter`; rich runs keep bold/italic (the engine mirror
    /// carries no colour data); bitmap cues become a `isBitmap` description
    /// line whose placement is the line's normalized placement.
    public static func line(from cue: EngineSubtitleCue) -> SubtitleLine {
        let placement = placement(from: cue.placement)
        if let image = cue.image {
            return SubtitleLine(
                text: "",
                placement: placement,
                isForced: cue.isForced || image.isForced,
                isBitmap: true,
                richRuns: nil
            )
        }
        if let runs = cue.richRuns, !runs.isEmpty {
            let formatted = SubtitleTextFormatter.formatRuns(runs)
            return SubtitleLine(
                text: formatted.map(\.text).joined(),
                placement: placement,
                isForced: cue.isForced,
                isBitmap: false,
                richRuns: formatted.isEmpty ? nil : formatted
            )
        }
        return SubtitleLine(
            text: SubtitleTextFormatter.format(cue.text ?? ""),
            placement: placement,
            isForced: cue.isForced,
            isBitmap: false,
            richRuns: nil
        )
    }

    /// Overlay cue for one engine cue mirror (id/window preserved).
    public static func overlayCue(from cue: EngineSubtitleCue) -> SubtitleCue {
        SubtitleCue(id: cue.id, startMs: cue.startMs, endMs: cue.endMs, line: line(from: cue))
    }

    /// Maps an entire engine cue array in input order.
    public static func overlayCues(from cues: [EngineSubtitleCue]) -> [SubtitleCue] {
        cues.map(overlayCue(from:))
    }

    // MARK: - Helpers

    private static func clampedFraction(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    private static func alignmentFractions(_ alignment: Int?) -> (horizontal: Double?, vertical: Double?) {
        guard let alignment, (1...9).contains(alignment) else { return (nil, nil) }
        let columns = [0.0, 0.5, 1.0]
        // Numpad rows: 1–3 are the bottom row, 4–6 the middle, 7–9 the top.
        let rows = [1.0, 0.5, 0.0]
        let index = alignment - 1
        return (columns[index % 3], rows[index / 3])
    }
}

/// Playback clock (seconds, Double) → cue time base (milliseconds, Int).
public enum SubtitleOverlayClock {
    /// Half-open cue windows are in whole milliseconds; negative/non-finite
    /// positions clamp to 0 and the conversion floors so a cue does not switch
    /// before its start boundary is actually reached.
    public static func timeMs(forSeconds seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let milliseconds = (seconds * 1000).rounded(.down)
        if milliseconds >= Double(Int.max) { return Int.max }
        return Int(milliseconds)
    }
}

/// Phase/route gate for the live subtitle overlay.
public enum SubtitleOverlayVisibility {
    /// The overlay draws over the inline and full-screen stage (and their
    /// morph flights), never while mini, hidden, closing, in PiP, or when the
    /// backend already renders the captions itself (engine-native or burned
    /// into the video pixels — drawing a parallel overlay would double them).
    public static func showsOverlay(phase: PlayerPresentationPhase,
                                    pipActive: Bool,
                                    nativeTrackActive: Bool = false,
                                    burnInActive: Bool = false) -> Bool {
        if pipActive || nativeTrackActive || burnInActive { return false }
        switch phase {
        case .hidden, .mini, .closing:
            return false
        case .awaitingAnchor:
            return false
        case .inline, .fullscreen, .tracking, .settling:
            return true
        }
    }
}
