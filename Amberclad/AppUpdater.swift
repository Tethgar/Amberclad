import Foundation
import Observation
import Sparkle

/// Owns Sparkle's standard updater for the lifetime of the app. Sparkle
/// handles scheduled checks, EdDSA verification, download, installation and
/// relaunch; this wrapper exposes observable state for Settings and the app
/// menu. The EdDSA public key and feed come from the bundle's Info.plist
/// (see `project.yml`); the private signing key stays in the login Keychain.
@MainActor
@Observable
final class AppUpdater: NSObject {
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var autoCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var hasStarted = false

    /// Whether Sparkle can accept a manual check right now (no update session in progress).
    private(set) var canCheckForUpdates = false
    /// Mirrors Sparkle's persisted automatic-check preference; Info.plist
    /// supplies the launch default (on).
    private(set) var automaticallyChecksForUpdates = true

    override init() {
        controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        super.init()
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        canCheckForUpdates = controller.updater.canCheckForUpdates
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = value
            }
        }
        // Mirror Sparkle's persisted automatic-check preference so the Settings
        // toggle never drifts from the value Sparkle actually uses.
        autoCheckObservation = controller.updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.automaticallyChecksForUpdates = value
            }
        }
    }

    /// Starts Sparkle's schedule once at launch. Repeated calls are ignored.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        controller.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        controller.startUpdater()
    }

    /// Applies the Settings toggle to Sparkle's persisted preference.
    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        automaticallyChecksForUpdates = enabled
        guard hasStarted else { return }
        controller.updater.automaticallyChecksForUpdates = enabled
    }

    func checkForUpdates() {
        guard hasStarted else { return }
        controller.checkForUpdates(nil)
    }
}
