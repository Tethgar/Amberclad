import Foundation

/// Compact summary for the single player-chrome status chip (Step 14).
/// Derived from `PresentationAdvisory.compute(_:)` rows; the pure advisory
/// semantics themselves are untouched.
public struct AdvisoryChipSummary: Sendable, Equatable {
    /// Row the chip shows: the first warning if any, else the first active
    /// (non-static) row — the same ranking as `PresentationAdvisory.statusChip`.
    public var primary: Advisory
    /// Number of chip-eligible rows (the static screen-recording note is a
    /// permanent disclaimer, not an active state, and never counts).
    public var count: Int
    /// Compact chip label: `primary.text` up to its first " — " qualifier.
    public var label: String
    /// Full text of every chip-eligible row, one per line (tooltip /
    /// VoiceOver value; nothing is hidden behind the count).
    public var help: String
    /// SF Symbol name for the primary row's severity.
    public var systemImage: String

    public var additionalCount: Int { max(count - 1, 0) }

    public init(primary: Advisory, count: Int, label: String, help: String, systemImage: String) {
        self.primary = primary
        self.count = count
        self.label = label
        self.help = help
        self.systemImage = systemImage
    }
}

/// Pure selection + formatting for the single status chip. The chip appears
/// only when at least one chip-eligible advisory exists; multiple advisories
/// still render exactly one chip (highest severity / first row) with the
/// remaining rows available through `summary.help`.
public enum AdvisoryStatusChip {
    /// The static screen-recording note is always supplied as an advisory row
    /// (Q6: a fixed honest note, never detection); it must not raise a
    /// permanent chip on its own.
    public static func isChipEligible(_ advisory: Advisory) -> Bool {
        advisory.id != PresentationAdvisory.IDs.screenRecording
    }

    /// Advisory rows that can raise/rank the chip, in their original order.
    public static func eligibleRows(from advisories: [Advisory]) -> [Advisory] {
        advisories.filter(isChipEligible)
    }

    /// Text before the first " — " qualifier, trimmed; the full text when
    /// there is no qualifier or the head would be empty.
    public static func compactLabel(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: " — ") else { return trimmed }
        let head = String(trimmed[..<range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? trimmed : head
    }

    /// One chip summary, or nil when no chip-eligible advisory is active.
    public static func summary(from advisories: [Advisory]) -> AdvisoryChipSummary? {
        let rows = eligibleRows(from: advisories)
        guard let primary = PresentationAdvisory.statusChip(for: rows) else { return nil }
        return AdvisoryChipSummary(
            primary: primary,
            count: rows.count,
            label: compactLabel(primary.text),
            help: rows.map(\.text).joined(separator: "\n"),
            systemImage: primary.severity == .warning
                ? "exclamationmark.triangle.fill"
                : "info.circle.fill"
        )
    }
}
