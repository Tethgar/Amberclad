import Foundation

/// Where the app's SQLite database lives. The default uses the sandbox
/// container's Application Support directory — no new entitlement is needed.
public enum StoreLocation {
    /// `~/Library/Application Support/Amberclad/amberclad.sqlite` inside the
    /// sandbox container (via `FileManager`'s applicationSupportDirectory).
    public static func defaultDatabaseURL() throws -> URL {
        let fileManager = FileManager.default
        let base = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                       appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("Amberclad", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("amberclad.sqlite", isDirectory: false)
    }
}
