import Foundation

/// Pure HTTP range/resume decision logic (Phase 6 PLAN §5/§9).
///
/// Rule table:
/// - **206** with `Content-Range` starting exactly at our resume offset and
///   a total matching `Part.size` → `.append(offset:)`.
/// - **206** with a different start or no `Content-Range` → `.restartFromZero`
///   (the body does not continue our partial; truncate and rewrite).
/// - **200** on a ranged/resumed request (server ignored `Range`, or `If-Range`
///   entity mismatch) → `.restartFromZero`.
/// - **416**: offset ≥ total → `.alreadyComplete`; otherwise → `.restartFromZero`.
/// - Observed total ≠ `Part.size` → `.sizeMismatch` (never produce a final file).
/// - 401/403/404 → `.auth`/`.restricted`/`.remoteRemoved`; other 4xx/5xx →
///   `.serverError`; connection-level failures are `.network` (transport).
public enum DownloadRangePolicy {
    /// What the engine should do with the response body, given the resume
    /// offset and the expected total (`Part.size`, may be unknown).
    public enum RangeDecision: Sendable, Equatable {
        /// Continue appending at `offset` (the `.part` keeps its bytes).
        case append(offset: Int64)
        /// Truncate the `.part` and rewrite from byte 0.
        case restartFromZero
        /// The file is already complete; no transfer needed.
        case alreadyComplete
        /// The server's total disagrees with `Part.size` — fail, no final file.
        case sizeMismatch(expected: Int64?, observed: Int64)
        /// Hard failure with a classified kind.
        case fail(kind: DownloadFailureKind)
    }

    /// Maps an HTTP status to a failure kind (416 is handled by `decide`).
    public static func failureKind(forStatus status: Int) -> DownloadFailureKind {
        switch status {
        case 401: return .auth
        case 403: return .restricted
        case 404: return .remoteRemoved
        default:
            if (400..<600).contains(status) { return .serverError }
            return .network
        }
    }

    /// The single decision point for one response head.
    public static func decide(facts: RangeResponseFacts, resumeOffset: Int64,
                              expectedTotal: Int64?) -> RangeDecision {
        guard (200..<300).contains(facts.statusCode) else {
            if facts.statusCode == 416 {
                // RFC 9110 distinguishes `bytes N-M/total` from the
                // unsatisfied `bytes */total` form. Content-Length describes
                // the error body, never the resource, so it is not a fallback.
                guard resumeOffset > 0 else { return .fail(kind: .serverError) }
                guard let total = facts.contentRange?.total ?? facts.unsatisfiedTotal else {
                    return .fail(kind: .serverError)
                }
                if let expected = expectedTotal, total != expected {
                    return .sizeMismatch(expected: expected, observed: total)
                }
                if resumeOffset >= total { return .alreadyComplete }
                return .restartFromZero
            }
            return .fail(kind: failureKind(forStatus: facts.statusCode))
        }

        // Success family.
        let observedTotal = facts.contentRange?.total ?? facts.contentLength
        if resumeOffset > 0 {
            switch facts.statusCode {
            case 206:
                guard let range = facts.contentRange else { return .restartFromZero }
                guard range.firstByte == resumeOffset else { return .restartFromZero }
                if let total = range.total, let expected = expectedTotal, total != expected {
                    return .sizeMismatch(expected: expected, observed: total)
                }
                if let total = range.total, resumeOffset >= total { return .alreadyComplete }
                return .append(offset: resumeOffset)
            default: // 200 on a resumed request: Range ignored / If-Range mismatch.
                if let observed = observedTotal, let expected = expectedTotal, observed != expected {
                    return .sizeMismatch(expected: expected, observed: observed)
                }
                return .restartFromZero
            }
        } else {
            // Fresh request (offset 0).
            if let observed = observedTotal, let expected = expectedTotal, observed != expected {
                return .sizeMismatch(expected: expected, observed: observed)
            }
            if let observed = observedTotal, observed == 0 { return .alreadyComplete }
            return .append(offset: 0)
        }
    }
}
