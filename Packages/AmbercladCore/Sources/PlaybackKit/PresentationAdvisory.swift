import Foundation

/// Everything `PresentationAdvisory.compute(_:)` needs to state honestly how
/// the current session is being presented. All fields are optional or
/// boolean so unknown hardware facts stay unknown rather than optimistic.
public struct PresentationAdvisoryInputs: Sendable, Equatable {
    /// Format the engine reports presenting, if any.
    public var engineFormat: EngineVideoFormat?
    /// Free-form engine format description (used only when `engineFormat` is
    /// nil, e.g. "Dolby Vision, 3840×2160").
    public var engineFormatDescription: String?
    /// Effective engine video route, if known.
    public var route: EngineVideoRoute?
    /// Plan-time warning messages already redacted for display.
    public var planWarnings: [String]
    /// `AVPlayer.eligibleForHDRPlayback` for the current display; `nil` means
    /// unknown (treated as not eligible for HDR claims).
    public var displayEligible: Bool?
    /// `NSScreen.maximumExtendedDynamicRangeColorComponentValue`; `nil`
    /// means unknown (treated as unavailable).
    public var edrHeadroom: Double?
    public var lowPowerMode: Bool
    public var pipActive: Bool
    /// Short description of the presentation state ("inline", "mini",
    /// "full-screen", "PiP").
    public var presentationState: String?
    /// Static honest screen-recording note supplied by the app; nil or empty
    /// when it should not be shown.
    public var screenRecordingNote: String?

    public init(engineFormat: EngineVideoFormat? = nil,
                engineFormatDescription: String? = nil,
                route: EngineVideoRoute? = nil,
                planWarnings: [String] = [],
                displayEligible: Bool? = nil,
                edrHeadroom: Double? = nil,
                lowPowerMode: Bool = false,
                pipActive: Bool = false,
                presentationState: String? = nil,
                screenRecordingNote: String? = nil) {
        self.engineFormat = engineFormat
        self.engineFormatDescription = engineFormatDescription
        self.route = route
        self.planWarnings = planWarnings
        self.displayEligible = displayEligible
        self.edrHeadroom = edrHeadroom
        self.lowPowerMode = lowPowerMode
        self.pipActive = pipActive
        self.presentationState = presentationState
        self.screenRecordingNote = screenRecordingNote
    }
}

/// One honest presentation advisory row for Playback Info and the optional
/// chrome status chip.
public struct Advisory: Sendable, Equatable, Identifiable {
    public enum Severity: String, Sendable, Equatable, CaseIterable {
        case info
        case warning
    }

    public var id: String
    public var text: String
    public var severity: Severity

    public init(id: String, text: String, severity: Severity) {
        self.id = id
        self.text = text
        self.severity = severity
    }
}

extension EngineVideoFormat {
    /// True for every format that asks the display for more than SDR.
    public var isHDRFormat: Bool {
        self != .sdr
    }
}

/// Pure advisory derivation for Playback Info, diagnostics, and the status
/// chip. It never claims HDR/Dolby Vision presentation when EDR headroom or
/// display eligibility is unknown or false, and it never turns an unknown
/// fact into a reassuring one.
public enum PresentationAdvisory {
    /// Stable advisory identifiers for UI/diagnostics/tests.
    public enum IDs {
        public static let dolbyVisionNotPresented = "dolbyVisionNotPresented"
        public static let hdrNotPresented = "hdrNotPresented"
        public static let lowPowerToneMap = "lowPowerToneMap"
        public static let pipSDRComposite = "pipSDRComposite"
        public static let screenRecording = "screenRecording"
        public static let softwareRoute = "softwareRoute"
        public static let planWarning = "planWarning"
    }

    /// Resolves the engine-reported format, falling back to a tolerant
    /// keyword scan of `engineFormatDescription` when the enum is absent.
    public static func resolvedFormat(_ inputs: PresentationAdvisoryInputs) -> EngineVideoFormat? {
        if let format = inputs.engineFormat { return format }
        guard let raw = inputs.engineFormatDescription?.lowercased(), !raw.isEmpty else { return nil }
        if raw.contains("dolby vision") || raw.contains("dovi") { return .dolbyVision }
        if raw.contains("hdr10+") || raw.contains("hdr10 plus") { return .hdr10Plus }
        if raw.contains("hdr10") { return .hdr10 }
        if raw.contains("hlg") { return .hlg }
        if raw.contains("hdr") { return .hdr10 }
        if raw.contains("sdr") { return .sdr }
        return nil
    }

    /// Whether the display can currently be trusted to present HDR: it must
    /// be explicitly eligible *and* report EDR headroom above SDR (1.0).
    /// Unknown (`nil`) never counts as capable.
    public static func isHDRDisplayAvailable(_ inputs: PresentationAdvisoryInputs) -> Bool {
        inputs.displayEligible == true && (inputs.edrHeadroom ?? 0) > 1.0
    }

    /// Derives the ordered advisory rows for the current presentation.
    ///
    /// Order:
    /// 1. Dolby Vision / HDR not presented (display not eligible or EDR
    ///    unavailable/unknown),
    /// 2. Low Power Mode tone-map note (HDR content only),
    /// 3. PiP SDR-composite note (HDR content only),
    /// 4. static screen-recording note (when supplied),
    /// 5. software-route note,
    /// 6. plan warnings passthrough (each non-empty warning).
    public static func compute(_ inputs: PresentationAdvisoryInputs) -> [Advisory] {
        var rows: [Advisory] = []
        let format = resolvedFormat(inputs)
        let hdrAvailable = isHDRDisplayAvailable(inputs)
        // Name the fact that is actually missing/false instead of always
        // blaming EDR headroom when display eligibility itself is unknown.
        let unavailableReason: String
        switch inputs.displayEligible {
        case .some(false):
            unavailableReason = "display is not HDR eligible"
        case .none:
            unavailableReason = "display HDR eligibility unknown"
        case .some(true):
            unavailableReason = "display EDR unavailable"
        }

        if let format, format.isHDRFormat {
            switch format {
            case .dolbyVision:
                if !hdrAvailable {
                    rows.append(Advisory(
                        id: IDs.dolbyVisionNotPresented,
                        text: "Dolby Vision not presented — \(unavailableReason).",
                        severity: .warning
                    ))
                }
            default:
                if !hdrAvailable {
                    rows.append(Advisory(
                        id: IDs.hdrNotPresented,
                        text: "\(format.label) not presented — \(unavailableReason).",
                        severity: .warning
                    ))
                }
            }

            if inputs.lowPowerMode {
                rows.append(Advisory(
                    id: IDs.lowPowerToneMap,
                    text: "Low Power Mode may tone-map HDR to SDR.",
                    severity: .info
                ))
            }
            if inputs.pipActive {
                rows.append(Advisory(
                    id: IDs.pipSDRComposite,
                    text: "Picture in Picture composites video in SDR.",
                    severity: .info
                ))
            }
        }

        if let note = inputs.screenRecordingNote?.trimmingCharacters(in: .whitespacesAndNewlines),
           !note.isEmpty {
            rows.append(Advisory(id: IDs.screenRecording, text: note, severity: .info))
        }

        if inputs.route == .software {
            rows.append(Advisory(
                id: IDs.softwareRoute,
                text: "Software decode route — video is CPU-decoded; HDR presentation may vary.",
                severity: .info
            ))
        }

        for (index, warning) in inputs.planWarnings.enumerated() {
            let trimmed = warning.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            rows.append(Advisory(
                id: "\(IDs.planWarning).\(index)",
                text: trimmed,
                severity: .warning
            ))
        }

        return rows
    }

    /// The single optional status chip for the chrome: the first warning if
    /// any, otherwise the first info advisory, otherwise nil.
    public static func statusChip(for advisories: [Advisory]) -> Advisory? {
        advisories.first(where: { $0.severity == .warning }) ?? advisories.first
    }
}
