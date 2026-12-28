import AppKit
import AVFoundation
import Observation

/// Live display/power environment for presentation advisories (Phase 5
/// Wave C Step 14). Single source for the screen-derived inputs shared by
/// Playback Info, the chrome status chip and the diagnostics PRESENTATION
/// block:
///
///   • screen the key/main window is on (`localizedName`, backing scale),
///   • `NSScreen.maximumExtendedDynamicRangeColorComponentValue` (current
///     EDR headroom; `nil` when no screen) and
///     `maximumPotentialExtendedDynamicRangeColorComponentValue`,
///   • `AVPlayer.eligibleForHDRPlayback` (the same source the diagnostics
///     block always reported — not forked),
///   • `ProcessInfo.processInfo.isLowPowerModeEnabled`.
///
/// Observers are installed once in `start()` and removed in `stop()`/`deinit`:
/// `NSApplication.didChangeScreenParametersNotification`,
/// `NSWindow.didChangeScreenNotification` (window moved to another display)
/// and `NSProcessInfoPowerStateDidChange`. Read-only presentation facts: this
/// type never touches the engine session, the sync chain or playback state.
/// PiP state stays on `PlaybackCoordinator` (it is a session fact).
@MainActor
@Observable
final class DisplayEnvironment {
    /// `NSScreen.localizedName` of the current screen; `nil` when unknown.
    private(set) var screenName: String?
    /// Backing scale factor of the current screen (2.0 Retina, 1.0 SDR
    /// external, …); `nil` when unknown.
    private(set) var screenScale: Double?
    /// `NSScreen.maximumExtendedDynamicRangeColorComponentValue`; `nil` when
    /// unknown (no screen) — never treated as HDR-capable.
    private(set) var edrHeadroom: Double?
    /// `NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue`;
    /// `nil` when unknown.
    private(set) var potentialEDRHeadroom: Double?
    /// `AVPlayer.eligibleForHDRPlayback` for the current display.
    private(set) var displayEligible: Bool = AVPlayer.eligibleForHDRPlayback
    /// `ProcessInfo.processInfo.isLowPowerModeEnabled`.
    private(set) var lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// Static, honest screen-recording note (Q6): the app performs **no**
    /// recording/capture detection (no ScreenCaptureKit, no new entitlement,
    /// no heuristics). It is always supplied as an advisory input row and
    /// never raises the status chip (see `AdvisoryStatusChip`).
    static let screenRecordingNote =
        "Screen recording is not detected — if you record this window, the recording is not claimed as HDR."

    /// Observer tokens. `nonisolated(unsafe)` so `deinit` (nonisolated) can
    /// remove them: mutations happen only on the main actor and `deinit` is
    /// the last reference, so there is no concurrent access.
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false

    init() {
        refresh()
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// Installs the screen/power observers once and refreshes the values.
    /// Idempotent; safe before the app finishes launching.
    func start() {
        guard !started else { return }
        started = true
        refresh()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didChangeScreenParametersNotification,
            NSWindow.didChangeScreenNotification,
            .NSProcessInfoPowerStateDidChange,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            observers.append(token)
        }
    }

    /// Removes the observers (teardown); `start()` may be called again.
    /// No caller today — the coordinator is app-lifetime and `deinit`
    /// removes the same observers — kept for symmetry with `start()` and
    /// for a future explicit teardown.
    func stop() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        started = false
    }

    /// Re-reads the current screen / display eligibility / Low Power Mode.
    /// Publishes only changed values (no-op writes would still dirty
    /// Observation-tracked views on every window move).
    func refresh() {
        let screen = (NSApp?.keyWindow ?? NSApp?.mainWindow)?.screen ?? NSScreen.main
        set(\.screenName, screen?.localizedName)
        set(\.screenScale, screen.map { Double($0.backingScaleFactor) })
        set(\.edrHeadroom, screen.map { Double($0.maximumExtendedDynamicRangeColorComponentValue) })
        set(\.potentialEDRHeadroom,
            screen.map { Double($0.maximumPotentialExtendedDynamicRangeColorComponentValue) })
        set(\.displayEligible, AVPlayer.eligibleForHDRPlayback)
        set(\.lowPowerMode, ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private func set<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<DisplayEnvironment, Value>,
                                       _ value: Value) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }
}
