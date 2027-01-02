import Foundation
@testable import DownloadsKit

/// In-memory `DownloadFileSystem` test double (Phase 6 Step 4). Content is
/// keyed by absolute path; `append`/`size`/`move`/`sha256` mirror the real
/// file system closely enough to drive the engine deterministically without
/// touching disk. `freeBytes` is configurable so tests can exercise the
/// disk-space pre-check.
final class FakeFileSystem: DownloadFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var directories: Set<String> = []
    private var appendError: Error?
    private var removeError: Error?
    /// Free capacity (bytes) reported by `freeCapacity`. Tests shrink this to
    /// trigger the admission pre-check; the default is effectively unlimited.
    var freeBytes: Int64 = Int64.max

    private func key(_ url: URL) -> String { url.path }

    func exists(at url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return files[key(url)] != nil || directories.contains(key(url))
    }

    func size(at url: URL) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        guard let data = files[key(url)] else { return nil }
        return Int64(data.count)
    }

    func freeCapacity(at url: URL) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return freeBytes
    }

    func ensureDirectory(at url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        directories.insert(key(url))
    }

    func failAppends(with error: Error) {
        lock.lock(); appendError = error; lock.unlock()
    }

    func clearAppendFailure() {
        lock.lock(); appendError = nil; lock.unlock()
    }

    func append(data: Data, to url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        if let appendError { throw appendError }
        var existing = files[key(url)] ?? Data()
        existing.append(data)
        files[key(url)] = existing
    }

    func failRemovals(with error: Error) {
        lock.lock(); removeError = error; lock.unlock()
    }

    func removeIfExists(at url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        if let removeError { throw removeError }
        files.removeValue(forKey: key(url))
        directories.remove(key(url))
    }

    func move(from source: URL, to destination: URL) throws {
        lock.lock(); defer { lock.unlock() }
        guard let data = files[key(source)] else {
            throw DownloadError.storeFailure("move: source file is missing")
        }
        files.removeValue(forKey: key(source))
        files[key(destination)] = data
    }

    func sha256(at url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let data = files[key(url)] else { return nil }
        return DownloadIntegrity.sha256Hex(of: data)
    }

    // MARK: - Test inspection helpers

    /// The raw bytes stored at `url` (nil when absent).
    func content(at url: URL) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return files[key(url)]
    }

    /// Every file path currently stored (sorted), for wipe/delete assertions.
    func filePaths() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return files.keys.sorted()
    }
}
