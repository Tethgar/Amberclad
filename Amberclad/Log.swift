import Foundation
import os.log

/// File-backed diagnostic log for session/sign-in/keychain flows.
///
/// Unified logging (`log show`) is not readable from unprivileged shells on
/// this machine, so lifecycle facts are appended to a file inside the app's
/// own sandbox container, which is readable at:
///
/// ```
/// ~/Library/Containers/com.amberclad.app/Data/Library/Caches/amberclad-diagnostics.log
/// ```
///
/// Nothing here ever logs tokens, JWTs, or keys — only lifecycle facts
/// (PIN ids, server counts, error descriptions, which the error types
/// already redact). os.log mirrors the same lines at default level for
/// Console.app users.
enum Log {
    private static let osLog = Logger(subsystem: "com.amberclad.app", category: "session")

    private static let fileURL: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("amberclad-diagnostics.log")
    }()

    static func note(_ message: String) {
        let stamp = Self.timestamp()
        let line = "\(stamp)  \(message)\n"
        osLog.log(level: .default, "\(line, privacy: .public)")
        appendToFile(line)
        // stdout mirror: when the app is launched from a shell with output
        // redirected, lifecycle lines stay readable without container TCC access.
        if let data = line.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    private static func appendToFile(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        let path = fileURL.path
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: path),
           let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: fileURL)
        }
    }
}