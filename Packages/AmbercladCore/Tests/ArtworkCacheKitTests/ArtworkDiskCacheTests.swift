import CryptoKit
import XCTest
import Foundation
@testable import ArtworkCacheKit

/// Disk-cache contract: round-trip, key isolation, true-LRU eviction by
/// touched read hits, cap enforcement incl. shrink-on-lower, clear (hidden
/// junk included), disabled mode, SHA256 filename hygiene, over-cap
/// adoption pruned by the first store sweep, and sweep resync when the
/// disk changes behind the cache (2026-12-30 disk-cache increment;
/// on-disk assertions from the same-day verifier passes).
final class ArtworkDiskCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtworkDiskCacheTests-\(UUID().uuidString)",
                                    isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCache(maxBytes: Int) throws -> ArtworkDiskCache {
        try ArtworkDiskCache(directory: directory, maxBytes: maxBytes)
    }

    private func blob(_ marker: UInt8, size: Int = 1_000) -> Data {
        Data(repeating: marker, count: size)
    }

    private func onDiskNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    func testStoreReadRoundTripAndByteTotal() async throws {
        let cache = try makeCache(maxBytes: 10_000)
        let payload = blob(0x41)
        let key = "server|https://example.test/a?X-Plex-Token=SECRET|380x570"
        await cache.store(payload, forKey: key)
        let loaded = await cache.data(forKey: key)
        XCTAssertEqual(loaded, payload)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, payload.count)
        // On-disk hygiene: the single file is exactly SHA256(key) hex — no
        // URL or token fragment of the key appears (verifier fixes
        // 2026-12-30: hex shape first, then the exact digest).
        let expected = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try onDiskNames(), [expected])
    }

    func testKeysAreIsolatedAndMissesReturnNil() async throws {
        let cache = try makeCache(maxBytes: 10_000)
        await cache.store(blob(0x01), forKey: "alpha")
        await cache.store(blob(0x02), forKey: "beta")
        let alpha = await cache.data(forKey: "alpha")
        let beta = await cache.data(forKey: "beta")
        XCTAssertEqual(alpha, blob(0x01))
        XCTAssertEqual(beta, blob(0x02))
        let missing = await cache.data(forKey: "gamma")
        XCTAssertNil(missing)
    }

    func testReadHitMakesEntryNewestForEviction() async throws {
        // Cap fits exactly two 1 KB entries. Touch "a" with a read, then
        // store "c": the sweep must evict "b" (oldest), keeping a + c.
        let cache = try makeCache(maxBytes: 2_000)
        await cache.store(blob(0x01), forKey: "a")
        await cache.store(blob(0x02), forKey: "b")
        _ = await cache.data(forKey: "a") // LRU touch
        await cache.store(blob(0x03), forKey: "c")
        let a = await cache.data(forKey: "a")
        let b = await cache.data(forKey: "b")
        let c = await cache.data(forKey: "c")
        XCTAssertNotNil(a)
        XCTAssertNil(b)
        XCTAssertNotNil(c)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 2_000)
    }

    func testLoweringLimitEvictsOldestFirst() async throws {
        let cache = try makeCache(maxBytes: 3_000)
        await cache.store(blob(0x01), forKey: "a")
        await cache.store(blob(0x02), forKey: "b")
        await cache.store(blob(0x03), forKey: "c")
        await cache.setLimit(1_000)
        let a = await cache.data(forKey: "a")
        let b = await cache.data(forKey: "b")
        let c = await cache.data(forKey: "c")
        XCTAssertNil(a)
        XCTAssertNil(b)
        XCTAssertNotNil(c)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 1_000)
    }

    func testClearEmptiesCacheAndTotals() async throws {
        let cache = try makeCache(maxBytes: 10_000)
        await cache.store(blob(0x01), forKey: "a")
        // Hidden junk must be removed by clear too (verifier fix 2026-12-30).
        try Data("junk".utf8).write(
            to: directory.appendingPathComponent(".DS_Store"))
        await cache.clear()
        let loaded = await cache.data(forKey: "a")
        XCTAssertNil(loaded)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 0)
        XCTAssertEqual(try onDiskNames(), [])
        // Cache stays usable after clearing.
        await cache.store(blob(0x02), forKey: "b")
        let rebound = await cache.data(forKey: "b")
        XCTAssertEqual(rebound, blob(0x02))
    }

    func testDisabledModeRejectsStoresAndReads() async throws {
        // Seed the directory, then adopt it disabled: init must clear the
        // directory on disk, not merely refuse reads (verifier fix
        // 2026-12-30 — a nil-read assertion alone passed even if nothing
        // was ever deleted).
        let seeded = try makeCache(maxBytes: 10_000)
        await seeded.store(blob(0x01), forKey: "a")
        let cache = try makeCache(maxBytes: 0)
        await cache.store(blob(0x02), forKey: "b")
        let loaded = await cache.data(forKey: "a")
        XCTAssertNil(loaded)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 0)
        XCTAssertEqual(try onDiskNames(), [])
    }

    func testSetLimitZeroDisablesAndClearsExistingEntries() async throws {
        let cache = try makeCache(maxBytes: 10_000)
        await cache.store(blob(0x01), forKey: "a")
        await cache.setLimit(0)
        let loaded = await cache.data(forKey: "a")
        XCTAssertNil(loaded)
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 0)
        XCTAssertEqual(try onDiskNames(), [])
        // Re-enabling accepts stores again.
        await cache.setLimit(5_000)
        await cache.store(blob(0x02), forKey: "b")
        let rebound = await cache.data(forKey: "b")
        XCTAssertEqual(rebound, blob(0x02))
    }

    func testInitAdoptsExistingContentsAndEnforcesCapOnFirstSweep() async throws {
        let first = try makeCache(maxBytes: 10_000)
        await first.store(blob(0x01), forKey: "a")
        await first.store(blob(0x02), forKey: "b")
        // A second instance over the same directory adopts both entries…
        let second = try makeCache(maxBytes: 10_000)
        let adoptedBytes = await second.currentBytes()
        XCTAssertEqual(adoptedBytes, 2_000)
        let loaded = await second.data(forKey: "a")
        XCTAssertEqual(loaded, blob(0x01))
        // …and a cap below the adopted total is enforced by the next sweep.
        await second.setLimit(1_000)
        let bytes = await second.currentBytes()
        XCTAssertEqual(bytes, 1_000)
    }

    func testOverCapAdoptionPrunesOnFirstStoreSweep() async throws {
        // An adopted set already over the cap is pruned by the first
        // store-triggered sweep — no setLimit needed (verifier fix
        // 2026-12-30).
        let first = try makeCache(maxBytes: 10_000)
        await first.store(blob(0x01), forKey: "a")
        await first.store(blob(0x02), forKey: "b")
        let second = try makeCache(maxBytes: 1_500)
        // Adoption reports the true over-cap total; init does not prune.
        let adopted = await second.currentBytes()
        XCTAssertEqual(adopted, 2_000)
        // The first store crosses the cap: the sweep resyncs from disk and
        // evicts oldest-first — a, then b — keeping c.
        await second.store(blob(0x03), forKey: "c")
        let a = await second.data(forKey: "a")
        let b = await second.data(forKey: "b")
        let c = await second.data(forKey: "c")
        XCTAssertNil(a)
        XCTAssertNil(b)
        XCTAssertEqual(c, blob(0x03))
        let bytes = await second.currentBytes()
        XCTAssertEqual(bytes, 1_000)
    }

    func testFailedClearResyncsAccountingFromDisk() async throws {
        let cache = try makeCache(maxBytes: 10_000)
        let payload = blob(0x41)
        await cache.store(payload, forKey: "a")
        // A read/execute-only directory makes removeItem fail for the owner.
        // The cache must report the bytes that actually remain, not zero.
        try FileManager.default.setAttributes([.posixPermissions: 0o500],
                                               ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                        ofItemAtPath: directory.path) }
        await cache.setLimit(0)
        let remainingBytes = await cache.currentBytes()
        XCTAssertEqual(remainingBytes, payload.count)
        XCTAssertEqual(try onDiskNames().count, 1)
    }

    func testSweepResyncsTotalWhenDiskGrowsBehindTheCache() async throws {
        // A visible file written behind the cache's back makes the running
        // estimate stale; the store-triggered sweep must resync from disk.
        // A sweep starting from the stale estimate would evict one entry
        // too few and leave the junk file behind (verifier round 2,
        // 2026-12-30).
        let cache = try makeCache(maxBytes: 2_500)
        await cache.store(blob(0x01), forKey: "a")
        try blob(0x7E).write(
            to: directory.appendingPathComponent(String(repeating: "f", count: 64)))
        await cache.store(blob(0x02), forKey: "b")
        // Estimate 3000 > 2500 cap → sweep. True disk total is 4000
        // (a + junk + b + c): oldest-first eviction removes a, then junk.
        await cache.store(blob(0x03), forKey: "c")
        let a = await cache.data(forKey: "a")
        let b = await cache.data(forKey: "b")
        let c = await cache.data(forKey: "c")
        XCTAssertNil(a)
        XCTAssertEqual(b, blob(0x02))
        XCTAssertEqual(c, blob(0x03))
        let bytes = await cache.currentBytes()
        XCTAssertEqual(bytes, 2_000)
        let names = try onDiskNames()
        XCTAssertEqual(names.count, 2)
    }
}