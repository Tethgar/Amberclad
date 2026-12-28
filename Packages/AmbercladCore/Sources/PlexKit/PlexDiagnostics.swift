import Foundation

/// Hook so core (PlexKit) code can report diagnostics through the app's
/// logging channel without taking a dependency on it. The app installs
/// `Log.note` at startup; the core calls it for keychain/PIN lifecycle facts.
/// Nothing here ever receives tokens, JWTs, or key material.
public enum PlexDiagnostics {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _note: (@Sendable (String) -> Void)?

    public static func setNote(_ handler: (@Sendable (String) -> Void)?) {
        lock.lock()
        _note = handler
        lock.unlock()
    }

    public static func note(_ message: String) {
        lock.lock()
        let handler = _note
        lock.unlock()
        handler?(message)
    }
}