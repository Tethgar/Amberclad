import Foundation

/// Pure disk-space admission checks (Phase 6 PLAN Step 2).
///
/// Required = expected remaining bytes + a safety margin; the engine checks
/// this before starting a transfer and again is *not* repeated per chunk
/// (write errors map to `.diskFull` at transfer time).
public enum DownloadSpacePolicy {
    /// Safety margin kept free after a download completes (64 MiB).
    public static let marginBytes: Int64 = 64 * 1_024 * 1_024

    /// Bytes that must be available for `remainingBytes` of payload.
    public static func requiredBytes(remainingBytes: Int64) -> Int64 {
        remainingBytes + marginBytes
    }

    /// True when the volume has room for the payload plus the margin.
    public static func isSufficient(remainingBytes: Int64, availableBytes: Int64) -> Bool {
        availableBytes >= requiredBytes(remainingBytes: remainingBytes)
    }

    /// How many bytes short of sufficient, when insufficient.
    public static func shortfall(remainingBytes: Int64, availableBytes: Int64) -> Int64? {
        guard !isSufficient(remainingBytes: remainingBytes, availableBytes: availableBytes) else {
            return nil
        }
        return requiredBytes(remainingBytes: remainingBytes) - availableBytes
    }
}
