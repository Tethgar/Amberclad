import Foundation
import CryptoKit

/// SHA-256 capture and on-demand verification (Phase 6 PLAN §4/§8).
///
/// The hasher is fed incrementally as transfer chunks arrive (the engine
/// owns one per in-flight download); verification streams the finished file
/// in 1 MiB chunks so huge downloads never load into memory. Server-side
/// verification is never claimed — this is a local integrity check only.
public enum DownloadIntegrity {
    /// Incremental SHA-256 (CryptoKit). One-shot use: update, then finish.
    public struct Hasher {
        private var context = SHA256()

        public init() {}

        public mutating func update(_ data: Data) {
            context.update(data: data)
        }

        /// Lowercase hex digest; consumes the context.
        public mutating func finish() -> String {
            context.finalize().withUnsafeBytes { buffer in
                Data(buffer).map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    /// One-shot hex digest of a whole buffer.
    public static func sha256Hex(of data: Data) -> String {
        var hasher = Hasher()
        hasher.update(data)
        return hasher.finish()
    }

    /// Result of verifying one file against expectations.
    public struct Result: Sendable, Equatable {
        public var fileExists: Bool
        public var actualBytes: Int64
        /// True when the expected size is unknown (nothing to compare).
        public var bytesMatch: Bool
        /// Computed digest (nil when the file is missing).
        public var computedSHA256: String?
        /// True when no expected hash was supplied (comparison skipped).
        public var hashComparisonSkipped: Bool
        public var hashMatch: Bool

        /// Everything we can check locally passed.
        public var isVerified: Bool {
            fileExists && bytesMatch && hashMatch
        }
    }

    /// Streams `fileURL` and verifies size + SHA-256. Missing/unreadable
    /// files surface as `fileExists = false`, never as a crash.
    public static func verify(fileURL: URL, expectedBytes: Int64?,
                              expectedSHA256: String?) -> Result {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return Result(fileExists: false, actualBytes: 0, bytesMatch: expectedBytes == nil,
                          computedSHA256: nil, hashComparisonSkipped: expectedSHA256 == nil,
                          hashMatch: expectedSHA256 == nil)
        }
        var hasher = Hasher()
        var total: Int64 = 0
        let chunkSize = 1_048_576
        while true {
            let chunk = try? handle.read(upToCount: chunkSize)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(chunk)
            total += Int64(chunk.count)
        }
        try? handle.close()
        let digest = hasher.finish()
        let bytesOK = expectedBytes == nil || total == expectedBytes
        let hashOK: Bool
        if let expected = expectedSHA256 {
            hashOK = digest.lowercased() == expected.lowercased()
        } else {
            hashOK = true
        }
        return Result(fileExists: true, actualBytes: total, bytesMatch: bytesOK,
                      computedSHA256: digest, hashComparisonSkipped: expectedSHA256 == nil,
                      hashMatch: hashOK)
    }
}
