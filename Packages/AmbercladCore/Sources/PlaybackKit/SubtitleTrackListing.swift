import Foundation

/// Pure subtitle-track listing helpers (label honesty + cycle order). The app
/// maps these onto its menu option type; no engine or UI types here.
public struct SubtitleTrackLabel: Sendable, Equatable {
    /// Honest menu label: language, codec, flags, mode.
    public var title: String
    /// "Engine native" or "Overlay".
    public var modeLabel: String
    /// True iff the playback backend renders the track itself.
    public var isNativelyRendered: Bool

    public init(title: String, modeLabel: String, isNativelyRendered: Bool) {
        self.title = title
        self.modeLabel = modeLabel
        self.isNativelyRendered = isNativelyRendered
    }
}

/// How a subtitle track reaches the picture. Wire labels stay honest: a track
/// is called "Engine native" only when the backend renders it itself,
/// "Burn-in" only when the route is known to burn it into the video pixels,
/// otherwise "Overlay" (Amberclad draws decoded cues itself).
public enum SubtitleDeliveryMode: String, Sendable, Equatable, CaseIterable {
    case engineNative
    case overlay
    case burnIn

    public var label: String {
        switch self {
        case .engineNative: return SubtitleTrackPresentation.engineNativeModeLabel
        case .overlay: return SubtitleTrackPresentation.overlayModeLabel
        case .burnIn: return SubtitleTrackPresentation.burnInModeLabel
        }
    }
}

/// Shared off/on cycle order for the `C` (subtitles) and `A` (audio) keys.
public enum TrackSelectionCycle {
    /// Off (nil) → first track → … → last track → off (nil). An
    /// unknown/stale selected id behaves like off. Empty listings stay off.
    public static func nextSelection(trackIDs: [Int], selectedTrackID: Int?) -> Int? {
        guard !trackIDs.isEmpty else { return nil }
        guard let selectedTrackID,
              let index = trackIDs.firstIndex(of: selectedTrackID) else {
            return trackIDs[0]
        }
        let next = index + 1
        return next < trackIDs.count ? trackIDs[next] : nil
    }

    /// Wrapping cycle for tracks that have no "off" state (audio): first
    /// track → … → last track → first track. An unknown/stale selected id
    /// starts at the first track; empty listings yield nil.
    public static func nextWrappingSelection(trackIDs: [Int], selectedTrackID: Int?) -> Int? {
        guard let first = trackIDs.first else { return nil }
        guard let selectedTrackID,
              let index = trackIDs.firstIndex(of: selectedTrackID) else {
            return first
        }
        let next = index + 1
        return next < trackIDs.count ? trackIDs[next] : first
    }
}

public enum SubtitleTrackPresentation {
    public static let engineNativeModeLabel = "Engine native"
    public static let overlayModeLabel = "Overlay"
    public static let burnInModeLabel = "Burn-in"

    /// Delivery mode: burn-in only when explicitly reported; otherwise
    /// "Engine native" iff the playback backend renders the track itself
    /// (`isNativelyRenderedSubtitle`); otherwise "Overlay". Never claims
    /// engine-native rendering for a track delivered through cues, and never
    /// infers burn-in.
    public static func deliveryMode(isNativelyRendered: Bool,
                                    isBurnedIn: Bool = false) -> SubtitleDeliveryMode {
        if isBurnedIn { return .burnIn }
        return isNativelyRendered ? .engineNative : .overlay
    }

    /// Mode label: "Burn-in" iff explicitly reported, "Engine native" iff the
    /// playback backend renders the track itself, otherwise "Overlay".
    public static func modeLabel(isNativelyRendered: Bool, isBurnedIn: Bool = false) -> String {
        deliveryMode(isNativelyRendered: isNativelyRendered, isBurnedIn: isBurnedIn).label
    }

    /// Honest English label for a subtitle track: localized language (from the
    /// ISO code when known, else the track name), codec, Forced / SDH /
    /// Commentary / External flags, then the mode label. "Track <id>" precedes
    /// the mode when nothing else is known.
    public static func label(for track: EngineSubtitleTrack,
                             isBurnedIn: Bool = false) -> SubtitleTrackLabel {
        let mode = deliveryMode(isNativelyRendered: track.isNativelyRenderedSubtitle,
                                isBurnedIn: isBurnedIn)
        var parts: [String] = []
        let language = languageLabel(track.language, fallbackName: track.name)
        if !language.isEmpty { parts.append(language) }
        let codec = track.codec.trimmingCharacters(in: .whitespacesAndNewlines)
        if !codec.isEmpty { parts.append(codec) }
        if track.isForced { parts.append("Forced") }
        if track.isHearingImpaired { parts.append("SDH") }
        if track.isCommentary { parts.append("Commentary") }
        if track.isExternal { parts.append("External") }
        if parts.isEmpty { parts.append("Track \(track.id)") }
        parts.append(mode.label)
        return SubtitleTrackLabel(
            title: parts.joined(separator: " · "),
            modeLabel: mode.label,
            isNativelyRendered: track.isNativelyRenderedSubtitle
        )
    }

    /// Cycle order for the `C` key / next-subtitle control: off (nil) → first
    /// track → … → last track → off (nil). An unknown/stale selected id
    /// behaves like off. Empty listings stay off.
    public static func nextSelection(trackIDs: [Int], selectedTrackID: Int?) -> Int? {
        TrackSelectionCycle.nextSelection(trackIDs: trackIDs, selectedTrackID: selectedTrackID)
    }

    /// Localized language name for an ISO code (English UI labels); falls back
    /// to the upper-cased code, then to the track name when no code is set.
    public static func languageLabel(_ raw: String?, fallbackName: String) -> String {
        let code = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !code.isEmpty {
            let locale = Locale(identifier: "en_US")
            if let name = locale.localizedString(forLanguageCode: code), !name.isEmpty {
                return name
            }
            return code.uppercased()
        }
        return fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
