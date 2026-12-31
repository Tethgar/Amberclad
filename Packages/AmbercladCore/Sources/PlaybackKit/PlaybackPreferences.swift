import Foundation

/// User-adjustable player presentation preferences (persisted by the app as
/// JSON). Decoding is tolerant: missing, null, wrong-typed, or unknown-valued
/// fields fall back to defaults, and numeric fields are clamped to safe
/// ranges. `dynamicTheaterEnabled` defaults to `false` (opt-in P1 feature).
public struct PlayerPreferences: Sendable, Equatable, Codable {
    public static let subtitleScaleRange: ClosedRange<Double> = 0.5...2.5
    public static let subtitleBackgroundRange: ClosedRange<Double> = 0...1
    public static let autoHideChromeDelayRange: ClosedRange<Double> = 0...60
    public static let volumeRange: ClosedRange<Double> = 0...1

    public var skipIntro: SkipIntroPolicy
    public var skipCredits: SkipCreditsPolicy
    /// Multiplier applied to subtitle text size (default 1.0).
    public var subtitleScale: Double
    /// Subtitle background pill opacity (default 0.6).
    public var subtitleBackground: Double
    /// Seconds of pointer idle before player chrome auto-hides (default 3 s).
    public var autoHideChromeDelay: Double
    /// P1 Dynamic Theater window tracking (default off).
    public var dynamicTheaterEnabled: Bool
    /// QuickTime-style aspect-ratio lock while Dynamic Theater has shrunk the
    /// window to the video viewport (default on; toggled from player chrome).
    public var aspectRatioLockEnabled: Bool
    /// Starts the next episode automatically after one ends (default on; user
    /// decision 2026-12-30). The Finished card shows a 10-second countdown with
    /// a cancel; off leaves the card manual.
    public var upNextAutoplayEnabled: Bool
    /// ISO 639-1 code (e.g. "en") of the preferred subtitle language, applied
    /// at playback start via `PlaybackSettings.preferredSubtitleLanguages`
    /// (default nil = no preference). An explicit in-player selection or clear
    /// always overrides it.
    public var preferredSubtitleLanguage: String?
    /// Playback volume 0...1 (default 1.0), persisted and re-asserted at load.
    public var volume: Double

    // Q13/Q14: the old theater dimming fields (`theaterDimmingEnabled` /
    // `theaterDimmingStrength`) were removed with the windowed theater mode;
    // the full-screen stage and inline always use the pure black backdrop.
    // `dynamicTheaterEnabled` above is the separate Q10 P1 opt-in for the
    // gated Wave D Dynamic Theater work, not the struck windowed mode. Older
    // persisted JSON that still contains the removed keys is tolerated
    // (unknown keys are ignored by the synthesized memberwise decoding below)
    // and falls back to the current defaults.

    public init(skipIntro: SkipIntroPolicy = .ask,
                skipCredits: SkipCreditsPolicy = .ask,
                subtitleScale: Double = 1.0,
                subtitleBackground: Double = 0.6,
                autoHideChromeDelay: Double = 3.0,
                dynamicTheaterEnabled: Bool = false,
                aspectRatioLockEnabled: Bool = true,
                upNextAutoplayEnabled: Bool = true,
                preferredSubtitleLanguage: String? = nil,
                volume: Double = 1.0) {
        self.skipIntro = skipIntro
        self.skipCredits = skipCredits
        self.subtitleScale = Self.sanitize(subtitleScale, in: Self.subtitleScaleRange, fallback: 1.0)
        self.subtitleBackground = Self.sanitize(subtitleBackground, in: Self.subtitleBackgroundRange, fallback: 0.6)
        self.autoHideChromeDelay = Self.sanitize(autoHideChromeDelay, in: Self.autoHideChromeDelayRange, fallback: 3.0)
        self.dynamicTheaterEnabled = dynamicTheaterEnabled
        self.aspectRatioLockEnabled = aspectRatioLockEnabled
        self.upNextAutoplayEnabled = upNextAutoplayEnabled
        self.preferredSubtitleLanguage = Self.normalizedLanguage(preferredSubtitleLanguage)
        self.volume = Self.sanitize(volume, in: Self.volumeRange, fallback: 1.0)
    }

    /// Defaults used when nothing has been saved.
    public static let defaults = PlayerPreferences()

    enum CodingKeys: String, CodingKey {
        case skipIntro, skipCredits, subtitleScale, subtitleBackground
        case autoHideChromeDelay, dynamicTheaterEnabled, aspectRatioLockEnabled
        case upNextAutoplayEnabled, preferredSubtitleLanguage, volume
    }

    /// Tolerant decoding: every field is optional and independently falls
    /// back to its default when missing, null, or of the wrong type.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = PlayerPreferences.defaults
        let intro = try? container.decode(SkipIntroPolicy.self, forKey: .skipIntro)
        let credits = try? container.decode(SkipCreditsPolicy.self, forKey: .skipCredits)
        let scale = try? container.decode(Double.self, forKey: .subtitleScale)
        let background = try? container.decode(Double.self, forKey: .subtitleBackground)
        let delay = try? container.decode(Double.self, forKey: .autoHideChromeDelay)
        let dynamicTheater = try? container.decode(Bool.self, forKey: .dynamicTheaterEnabled)
        let aspectLock = try? container.decode(Bool.self, forKey: .aspectRatioLockEnabled)
        let autoplay = try? container.decode(Bool.self, forKey: .upNextAutoplayEnabled)
        let language = try? container.decode(String.self, forKey: .preferredSubtitleLanguage)
        let volumeValue = try? container.decode(Double.self, forKey: .volume)

        self.init(
            skipIntro: intro ?? fallback.skipIntro,
            skipCredits: credits ?? fallback.skipCredits,
            subtitleScale: scale ?? fallback.subtitleScale,
            subtitleBackground: background ?? fallback.subtitleBackground,
            autoHideChromeDelay: delay ?? fallback.autoHideChromeDelay,
            dynamicTheaterEnabled: dynamicTheater ?? fallback.dynamicTheaterEnabled,
            aspectRatioLockEnabled: aspectLock ?? fallback.aspectRatioLockEnabled,
            upNextAutoplayEnabled: autoplay ?? fallback.upNextAutoplayEnabled,
            preferredSubtitleLanguage: language ?? fallback.preferredSubtitleLanguage,
            volume: volumeValue ?? fallback.volume
        )
    }

    /// Decodes JSON, returning `defaults` when the payload is absent or not
    /// decodable JSON at all.
    public static func decode(from data: Data) -> PlayerPreferences {
        (try? JSONDecoder().decode(PlayerPreferences.self, from: data)) ?? .defaults
    }

    private static func sanitize(_ value: Double, in range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Trims and lower-cases a persisted language code; empty or whitespace-only
    /// collapses to nil ("no preference").
    static func normalizedLanguage(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed.lowercased()
    }
}
