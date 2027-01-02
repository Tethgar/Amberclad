import CryptoKit
import Foundation

/// Byte-capped, LRU-evicted disk cache for downsampled artwork bytes — the
/// L2 tier behind `PlexImageLoader`'s in-memory `NSCache` (disk-cache
/// increment, 2026-12-30; user-approved maximum via the Settings picker).
///
/// Hygiene: keys are SHA256-hashed to filenames, so nothing URL-shaped ever
/// touches the filesystem, and callers build token-free keys by construction
/// (Plex tokens ride headers only). Durability is intentionally weak: this
/// lives in the container's Caches directory (OS-purgeable) and every disk
/// failure degrades to a miss — the network path always remains available.
///
/// Eviction is true LRU: read hits touch the file's modification date, and
/// the byte cap is enforced by a sweep that resyncs the running total from
/// disk (cheap; also heals drift after OS purges) and deletes oldest-first.
public actor ArtworkDiskCache {
    /// Creates the cache directory and adopts any existing contents.
    /// `maxBytes == 0` disables the cache and clears existing entries.
    /// An adopted set already over the cap is pruned by the first sweep
    /// (first over-cap store or `setLimit`), not during init.
    public init(directory: URL, maxBytes: Int) throws {
        self.directory = directory
        self.maxBytes = max(0, maxBytes)
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        // Static helpers only: calling an instance method here would cut
        // off access to the isolated stored properties under Swift 6.
        if self.maxBytes == 0 {
            Self.removeAllContents(in: directory)
            // If a clear failed, report the entries that actually remain rather
            // than claiming a zero-byte cache.
            self.adoptedBytes = (try? Self.scanEntries(in: directory))?
                .reduce(0) { $0 + $1.size } ?? 0
        } else {
            self.adoptedBytes = (try? Self.scanEntries(in: directory))?
                .reduce(0) { $0 + $1.size } ?? 0
        }
    }

    /// The configured byte cap; `0` means disabled.
    public private(set) var maxBytes: Int

    /// Running estimate of cached bytes (resynced on every sweep). Assigned
    /// during init (no default: a defaulted var would already count as
    /// initialized in the nonisolated initializer under Swift 6 isolation).
    private var adoptedBytes: Int

    private let directory: URL

    // MARK: - Limits

    /// Applies a new byte cap. `0` disables the cache and clears the
    /// directory; raising simply grows the budget until the next sweep.
    public func setLimit(_ bytes: Int) {
        maxBytes = max(0, bytes)
        if maxBytes == 0 {
            Self.removeAllContents(in: directory)
            resyncAccounting()
            return
        }
        sweep()
    }

    // MARK: - Reads / writes

    /// Cached bytes for `key`, or nil on any miss/failure. A hit touches
    /// the entry's modification date so eviction stays LRU.
    public func data(forKey key: String) -> Data? {
        guard maxBytes > 0 else { return nil }
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()],
                                               ofItemAtPath: url.path)
        return data
    }

    /// Stores `key`'s bytes atomically; empty payloads and disabled caches
    /// are no-ops. Triggers the eviction sweep when the cap is exceeded.
    public func store(_ data: Data, forKey key: String) {
        guard maxBytes > 0, !data.isEmpty else { return }
        let url = fileURL(forKey: key)
        let existing = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size]) as? Int ?? 0
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
        adoptedBytes += data.count - existing
        if adoptedBytes > maxBytes {
            sweep()
        }
    }

    /// Current cached byte total (running estimate).
    public func currentBytes() -> Int { adoptedBytes }

    /// Removes every entry and resets the total.
    public func clear() {
        Self.removeAllContents(in: directory)
        resyncAccounting()
    }

    /// Re-reads visible entries after a failed clear/eviction. A failed remove
    /// must not be accounted as a successful byte subtraction.
    private func resyncAccounting() {
        guard let entries = try? Self.scanEntries(in: directory) else { return }
        adoptedBytes = entries.reduce(0) { $0 + $1.size }
    }

    // MARK: - Internals

    private struct Entry {
        let url: URL
        let size: Int
        let modified: Date
    }

    private nonisolated func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hex)
    }

    private nonisolated static func scanEntries(in directory: URL) throws -> [Entry] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])
        return contents.compactMap { url in
            guard let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize else { return nil }
            return Entry(url: url, size: size,
                         modified: values.contentModificationDate ?? .distantPast)
        }
    }

    /// Resyncs the running total from disk and deletes oldest-first entries
    /// until the total fits the cap.
    private func sweep() {
        guard let entries = try? Self.scanEntries(in: directory) else { return }
        var total = entries.reduce(0) { $0 + $1.size }
        adoptedBytes = total
        guard total > maxBytes else { return }
        var removeFailed = false
        for entry in entries.sorted(by: { $0.modified < $1.modified }) {
            guard total > maxBytes else { break }
            do {
                try FileManager.default.removeItem(at: entry.url)
                total -= entry.size
            } catch {
                removeFailed = true
            }
        }
        if removeFailed {
            resyncAccounting()
        } else {
            adoptedBytes = total
        }
    }

    /// Deletes every entry, hidden junk included (verifier fix 2026-12-30:
    /// `.DS_Store` or an interrupted atomic-write temp file once survived
    /// clear/disable). Accounting and eviction still ignore hidden files —
    /// only clearing enumerates them.
    private nonisolated static func removeAllContents(in directory: URL) {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in contents {
            try? FileManager.default.removeItem(at: url)
        }
    }
}