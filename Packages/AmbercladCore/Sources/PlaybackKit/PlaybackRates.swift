import Foundation

/// Pure playback-rate (speed) option model for the player speed menu
/// (gap increment #3, user-approved 2026-12-30). The engine caps the reliable
/// forward rate per session path (`maxSupportedRate`: 2.0 for video on the
/// native path, 3.0 for audio/software); the menu sizes its options against
/// that cap and `setRate` clamps selections to the same cap, so a rate that
/// would be silently clamped by the engine is never offered. Speed is
/// per-session: the app resets to `normal` at every load (user decision).
public enum PlaybackRates {
    /// Speed options in ascending order, offered when the engine supports them.
    /// Tops out at 2.0× — the reliable video-native ceiling — so the menu never
    /// offers a rate the native path would clamp.
    public static let standard: [Float] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    /// The normal (1.0×) rate.
    public static let normal: Float = 1.0

    /// Options from `standard` that fit within `maxRate`; always includes at
    /// least the normal rate so a menu is never empty.
    public static func supported(maxRate: Float) -> [Float] {
        let options = standard.filter { $0 <= maxRate }
        return options.isEmpty ? [normal] : options
    }

    /// Clamps a requested rate into the offered range: floored at the slowest
    /// standard option, capped at `maxRate` (never below the floor).
    public static func clamp(_ rate: Float, maxRate: Float) -> Float {
        let floor = standard.first ?? 0.25
        return min(max(rate, floor), max(maxRate, floor))
    }

    /// Menu label: "Normal" at 1.0×, otherwise a trimmed multiplier
    /// ("0.25×", "0.5×", "1.5×", "2×"). Locale-independent formatting.
    public static func label(_ rate: Float) -> String {
        if rate == normal { return "Normal" }
        let value = Double((rate * 100).rounded()) / 100
        var text = String(value)
        if text.hasSuffix(".0") { text.removeLast(2) }
        return text + "×"
    }
}
