import Foundation

/// Normalized placement of a subtitle cue inside the video rect. Both values
/// are fractions of the video rect (`0` = leading/top, `1` = trailing/bottom).
///
/// The two-fraction model approximates ASS `\pos` anchor-mode combinations:
/// the cue point named by `horizontal`/`vertical` is placed at the same
/// fraction of the cue as of the hero (see `SubtitleCueMapping.placement`),
/// so a `\pos` combined with an `\an` whose anchor differs from the `\pos`
/// side is off by up to half the cue extent on that axis. Full `\an`+`\pos`
/// fidelity (an explicit anchor-mode field) is deferred until the P15
/// hardware review flags it.
public struct SubtitlePlacement: Sendable, Equatable {
    public var horizontal: Double?
    public var vertical: Double?

    public init(horizontal: Double? = nil, vertical: Double? = nil) {
        self.horizontal = horizontal
        self.vertical = vertical
    }
}

/// One text (or bitmap-described) subtitle line for the overlay.
public struct SubtitleLine: Sendable, Equatable {
    public var text: String
    public var placement: SubtitlePlacement?
    /// Forced narrative line (styled distinctly, still hideable by track off).
    public var isForced: Bool
    /// Bitmap/descriptor line (PGS/VobSub style) whose pixels are not
    /// represented as text; `text` is then a description only.
    public var isBitmap: Bool
    /// Formatted rich runs (bold/italic) when the engine supplied styled
    /// runs; `nil` for plain-text and bitmap lines. `text` is the flattened
    /// rendering of these runs.
    public var richRuns: [SubtitleRichRun]?

    public init(text: String,
                placement: SubtitlePlacement? = nil,
                isForced: Bool = false,
                isBitmap: Bool = false,
                richRuns: [SubtitleRichRun]? = nil) {
        self.text = text
        self.placement = placement
        self.isForced = isForced
        self.isBitmap = isBitmap
        self.richRuns = richRuns
    }
}

/// One timed subtitle cue: a line active on the half-open window
/// `startMs ..< endMs`.
public struct SubtitleCue: Sendable, Equatable, Identifiable {
    public var id: Int
    public var startMs: Int
    public var endMs: Int
    public var line: SubtitleLine

    /// `id` is required so independently decoded cues never collide as
    /// `Identifiable` (engine cue ids are unique per track).
    public init(id: Int, startMs: Int, endMs: Int, line: SubtitleLine) {
        self.id = id
        self.startMs = startMs
        self.endMs = max(endMs, startMs)
        self.line = line
    }

    /// Half-open containment: `startMs <= ms < endMs`. Zero-length cues are
    /// never active.
    public func isActive(atMs ms: Int) -> Bool {
        ms >= startMs && ms < endMs
    }
}

/// Pure, single-pass cue selection for the subtitle overlay.
public enum SubtitleOverlaySelector {
    /// Every cue active at `timeMs` (`startMs <= t < endMs`), in input order.
    /// Overlapping cues are all returned, so transitions never drop a line.
    public static func activeCues(atMs timeMs: Int, in cues: [SubtitleCue]) -> [SubtitleCue] {
        cues.filter { $0.isActive(atMs: timeMs) }
    }

    /// Convenience: the lines of every active cue at `timeMs`.
    public static func activeLines(atMs timeMs: Int, in cues: [SubtitleCue]) -> [SubtitleLine] {
        cues.filter { $0.isActive(atMs: timeMs) }.map(\.line)
    }
}

/// One text run of a rich subtitle cue. This mirror carries only the run's
/// text plus its bold/italic emphasis flags; colour and other ASS attribute
/// data are not modeled here yet and will arrive with the Step 6
/// `EngineSubtitleCue` mirror (conversion work stays aligned with the engine
/// type rather than inventing a parallel attribute API in the core). The
/// overlay renders runs when available and falls back to `flatten(_:)`.
public struct SubtitleRichRun: Sendable, Equatable {
    public var text: String
    public var isBold: Bool
    public var isItalic: Bool

    public init(text: String, isBold: Bool = false, isItalic: Bool = false) {
        self.text = text
        self.isBold = isBold
        self.isItalic = isItalic
    }
}

/// Pure, linear-time ASS/SSA text cleanup for the subtitle overlay.
public enum SubtitleTextFormatter {
    /// Normalizes one cue's text:
    /// - strips ASS/SSA override blocks `{...}` (an unterminated `{` runs to
    ///   the end of the text),
    /// - turns ASS breaks `\N` / `\n` into newlines and `\h` into a space,
    /// - normalizes CRLF/CR to newlines,
    /// - collapses runs of spaces/tabs to one space, trims each line, and
    ///   drops empty lines.
    public static func format(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        // Normalize CRLF/CR first: in Swift "\r\n" is a single grapheme
        // cluster, so line endings must be canonicalized before scanning.
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let characters = Array(normalized)
        var stripped = String()
        stripped.reserveCapacity(normalized.count)

        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "{" {
                index += 1
                while index < characters.count, characters[index] != "}" {
                    index += 1
                }
                if index < characters.count { index += 1 }
                continue
            }
            if character == "\\", index + 1 < characters.count {
                switch characters[index + 1] {
                case "N", "n":
                    stripped.append("\n")
                    index += 2
                    continue
                case "h":
                    stripped.append(" ")
                    index += 2
                    continue
                default:
                    break
                }
            }
            stripped.append(character)
            index += 1
        }

        var lines: [String] = []
        for rawLine in stripped.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String()
            var pendingSpace = false
            for character in rawLine {
                if character == " " || character == "\t" || character == "\u{00A0}" {
                    if !line.isEmpty { pendingSpace = true }
                    continue
                }
                if pendingSpace {
                    line.append(" ")
                    pendingSpace = false
                }
                line.append(character)
            }
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    /// Flattens rich runs into one plain-text cue: run text is concatenated
    /// in order and passed through `format(_:)`; run emphasis and any
    /// attribute data (including ASS override tags such as `{\c&H…&}`) are
    /// discarded.
    public static func flatten(_ runs: [SubtitleRichRun]) -> String {
        format(runs.map(\.text).joined())
    }

    /// Formats rich runs while keeping each run's bold/italic flags:
    /// strips ASS/SSA override blocks, converts `\N`/`\n` breaks and `\h`
    /// spaces, normalizes line endings, collapses whitespace and trims each
    /// line (dropping empty lines) using the same rules as `format(_:)`, then
    /// merges adjacent characters that share a style. The concatenated run
    /// text equals `flatten(runs)` for runs whose override blocks do not
    /// span a run boundary. Single pass: pure and linear in total text size.
    public static func formatRuns(_ runs: [SubtitleRichRun]) -> [SubtitleRichRun] {
        guard !runs.isEmpty else { return [] }

        struct StyledCharacter {
            var character: Character
            var isBold: Bool
            var isItalic: Bool
        }

        var stream: [StyledCharacter] = []
        for run in runs {
            guard !run.text.isEmpty else { continue }
            let normalized = run.text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let characters = Array(normalized)
            var index = 0
            while index < characters.count {
                let character = characters[index]
                if character == "{" {
                    index += 1
                    while index < characters.count, characters[index] != "}" {
                        index += 1
                    }
                    if index < characters.count { index += 1 }
                    continue
                }
                if character == "\\", index + 1 < characters.count {
                    switch characters[index + 1] {
                    case "N", "n":
                        stream.append(StyledCharacter(character: "\n", isBold: run.isBold,
                                                      isItalic: run.isItalic))
                        index += 2
                        continue
                    case "h":
                        stream.append(StyledCharacter(character: " ", isBold: run.isBold,
                                                      isItalic: run.isItalic))
                        index += 2
                        continue
                    default:
                        break
                    }
                }
                stream.append(StyledCharacter(character: character, isBold: run.isBold,
                                              isItalic: run.isItalic))
                index += 1
            }
        }
        guard !stream.isEmpty else { return [] }

        // Split into lines on the formatted newlines.
        var lines: [[StyledCharacter]] = []
        var currentLine: [StyledCharacter] = []
        for styled in stream {
            if styled.character == "\n" {
                lines.append(currentLine)
                currentLine = []
            } else {
                currentLine.append(styled)
            }
        }
        lines.append(currentLine)

        var result: [SubtitleRichRun] = []
        func append(_ character: Character, bold: Bool, italic: Bool) {
            if let last = result.last, last.isBold == bold, last.isItalic == italic {
                result[result.count - 1].text.append(character)
            } else {
                result.append(SubtitleRichRun(text: String(character), isBold: bold, isItalic: italic))
            }
        }

        var previousLineLastStyle: (bold: Bool, italic: Bool)?
        for line in lines {
            // Collapse whitespace and trim per line, carrying each pending
            // space with the style of the character before it.
            var lineCharacters: [(Character, Bool, Bool)] = []
            var pendingSpace = false
            var lastStyle: (bold: Bool, italic: Bool) = (false, false)
            var didEmit = false
            for styled in line {
                if styled.character == " " || styled.character == "\t" || styled.character == "\u{00A0}" {
                    if didEmit { pendingSpace = true }
                    continue
                }
                if pendingSpace {
                    lineCharacters.append((" ", lastStyle.bold, lastStyle.italic))
                    pendingSpace = false
                }
                lineCharacters.append((styled.character, styled.isBold, styled.isItalic))
                lastStyle = (styled.isBold, styled.isItalic)
                didEmit = true
            }
            guard let last = lineCharacters.last else { continue }
            if let previous = previousLineLastStyle {
                append("\n", bold: previous.bold, italic: previous.italic)
            }
            for (character, bold, italic) in lineCharacters {
                append(character, bold: bold, italic: italic)
            }
            previousLineLastStyle = (last.1, last.2)
        }
        return result
    }
}

/// Font weight for overlay subtitles (numeric CSS-like weights).
public enum SubtitleWeight: Double, Sendable, Equatable, CaseIterable {
    case regular = 400
    case medium = 500
    case semibold = 600
    case bold = 700
}

/// Resolved overlay styling derived from `PlayerPreferences`. Pure data; the
/// view layer maps it to fonts and background pills.
public struct SubtitleStyle: Sendable, Equatable {
    public static let baseFontSize: Double = 22
    public static let defaultBottomInset: Double = 28

    public var scale: Double
    public var weight: SubtitleWeight
    public var backgroundOpacity: Double
    public var bottomInset: Double

    public init(scale: Double = 1.0,
                weight: SubtitleWeight = .semibold,
                backgroundOpacity: Double = 0.6,
                bottomInset: Double = SubtitleStyle.defaultBottomInset) {
        self.scale = min(max(scale.isFinite ? scale : 1.0, PlayerPreferences.subtitleScaleRange.lowerBound),
                         PlayerPreferences.subtitleScaleRange.upperBound)
        self.weight = weight
        self.backgroundOpacity = min(max(backgroundOpacity.isFinite ? backgroundOpacity : 0.6, 0), 1)
        self.bottomInset = bottomInset.isFinite ? max(0, bottomInset) : Self.defaultBottomInset
    }

    /// Maps the persisted preferences (subtitle size scale and background
    /// opacity) onto overlay styling.
    public init(preferences: PlayerPreferences,
                weight: SubtitleWeight = .semibold,
                bottomInset: Double = SubtitleStyle.defaultBottomInset) {
        self.init(
            scale: preferences.subtitleScale,
            weight: weight,
            backgroundOpacity: preferences.subtitleBackground,
            bottomInset: bottomInset
        )
    }

    /// Font size in points for the overlay's base size.
    public var fontSize: Double {
        Self.baseFontSize * scale
    }
}
