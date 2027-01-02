import Foundation
import CryptoKit

/// The file-system surface the download engine needs (Phase 6 PLAN Step 4).
///
/// Every path the engine touches is resolved by the caller (the coordinator
/// maps root-relative record paths onto the active root and holds any
/// security-scoped access); this abstraction only performs the primitive
/// operations. Keeping it injectable lets the engine be unit-tested against
/// an in-memory fake and the real app against `DefaultDownloadFileSystem`.
///
/// Resume truth is the `.part` file's size on disk (`size(at:)`), never a
/// stored column. "Restart" is expressed by removing the partial file and
/// letting `append` recreate it from zero — `truncateFile(atOffset: 0)` was
/// measured not to shrink reliably on this toolchain, so removal is the
/// dependable primitive.
public protocol DownloadFileSystem: Sendable {
    /// True when a file (or directory) exists at `url`.
    func exists(at url: URL) -> Bool

    /// The size in bytes of the file at `url`; nil when it does not exist.
    func size(at url: URL) -> Int64?

    /// Free bytes on the volume that would hold `url` (walking up to the
    /// nearest existing ancestor); nil when it cannot be determined.
    func freeCapacity(at url: URL) -> Int64?

    /// Creates `url` and any missing parents (idempotent).
    func ensureDirectory(at url: URL) throws

    /// Appends `data` to the file at `url`, creating it (and its parent
    /// directory) when absent. This is the only write path: partial files and
    /// artwork are both appended.
    func append(data: Data, to url: URL) throws

    /// Removes the file at `url` if present; a missing file is not an error.
    func removeIfExists(at url: URL) throws

    /// Moves `source` to `destination`, replacing any existing destination.
    /// Same-volume moves are atomic renames (the `.part` → final step).
    func move(from source: URL, to destination: URL) throws

    /// Streaming SHA-256 (hex, lowercase) of the file at `url`; nil when the
    /// file is missing or unreadable. Large files are hashed in chunks so the
    /// whole payload is never held in memory.
    func sha256(at url: URL) -> String?
}

/// The production file system: plain `FileManager`/`FileHandle` operations.
/// Security-scoped access for a user-selected root is the coordinator's job
/// (it wraps the root URL before handing paths to the engine); this type stays
/// sandbox-agnostic.
public struct DefaultDownloadFileSystem: DownloadFileSystem {
    public init() {}

    public func exists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func size(at url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        return attributes[FileAttributeKey.size] as? Int64
    }

    public func freeCapacity(at url: URL) -> Int64? {
        // Walk up to the nearest existing ancestor so a not-yet-created
        // partial directory still resolves to its volume's free space.
        var candidate = url
        var previousPath: String?
        while !FileManager.default.fileExists(atPath: candidate.path) {
            previousPath = candidate.path
            candidate = candidate.deletingLastPathComponent()
            // Stop if the path stopped changing (volume root) or we ran out.
            if previousPath == candidate.path { break }
        }
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: candidate.path) else {
            return nil
        }
        return attributes[FileAttributeKey.systemFreeSize] as? Int64
    }

    public func ensureDirectory(at url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw TransferError.fileFailure(for: error)
        }
    }

    public func append(data: Data, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw TransferError.fileFailure(kind: .permissionDenied)
                }
            }
            let handle = try FileHandle(forWritingTo: url)
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                // Close explicitly so a close failure is classified rather than
                // silently discarded by a defer.
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        } catch {
            throw TransferError.fileFailure(for: error)
        }
    }

    public func removeIfExists(at url: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            throw TransferError.fileFailure(for: error)
        }
    }

    public func move(from source: URL, to destination: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw TransferError.fileFailure(for: error)
        }
    }

    public func sha256(at url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        var hasher = DownloadIntegrity.Hasher()
        let chunkSize = 1_048_576
        while true {
            let chunk = try? handle.read(upToCount: chunkSize)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(chunk)
        }
        try? handle.close()
        return hasher.finish()
    }
}
