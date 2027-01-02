import Foundation

/// Transfer plumbing for downloads (Phase 6 PLAN §5). The transport is a
/// dumb HTTP streamer: it delivers response facts, body chunks and the
/// terminal outcome to a `DownloadSink` (owned by the engine, backed by the
/// `.part` file). The real implementation is a foreground `URLSession` data
/// task — the request (and its `X-Plex-Token` header) never leaves the
/// process, never touches disk, and never rides in a URL. Tests inject
/// scripted transports.

// MARK: - Request

/// One download fetch: URL (token-free) + headers (the only credential
/// carrier). Never log or persist the headers dictionary.
public struct DownloadHTTPRequest: Sendable, Equatable {
    public var url: URL
    public var headers: [String: String]

    public init(url: URL, headers: [String: String]) {
        self.url = url
        self.headers = headers
    }
}

// MARK: - Response facts

/// `Content-Range: bytes <first>-<last>/<total>` (total `*` when unknown).
public struct ContentRange: Sendable, Equatable, Hashable {
    public var firstByte: Int64
    public var lastByte: Int64
    public var total: Int64?

    public init(firstByte: Int64, lastByte: Int64, total: Int64?) {
        self.firstByte = firstByte
        self.lastByte = lastByte
        self.total = total
    }

    /// Tolerant parser; returns nil for anything not shaped like
    /// `bytes N-M/T` or `bytes N-M/*`.
    public static func parse(_ header: String) -> ContentRange? {
        let lowered = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard lowered.hasPrefix("bytes ") else { return nil }
        let spec = String(lowered.dropFirst("bytes ".count))
        // "<first>-<last>/<total>". An unsatisfied range has no first/last
        // bytes and is parsed separately by `unsatisfiedTotal` below.
        guard let slash = spec.firstIndex(of: "/") else { return nil }
        let rangePart = spec[spec.startIndex..<slash]
        let totalPart = spec[spec.index(after: slash)...]
        guard let dash = rangePart.firstIndex(of: "-") else { return nil }
        guard let first = Int64(rangePart[rangePart.startIndex..<dash]),
              let last = Int64(rangePart[rangePart.index(after: dash)...]) else { return nil }
        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else if let parsed = Int64(totalPart), parsed >= 0 {
            total = parsed
        } else {
            return nil
        }
        guard first >= 0, last >= 0, first <= last || total == nil else { return nil }
        return ContentRange(firstByte: first, lastByte: last, total: total)
    }

    /// Parses the RFC 9110 unsatisfied-range form `bytes */total`. This is
    /// deliberately separate from `parse`: a 416 has no byte range to append
    /// or seek to, and its total must never be inferred from Content-Length.
    public static func unsatisfiedTotal(_ header: String) -> Int64? {
        let lowered = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard lowered.hasPrefix("bytes */") else { return nil }
        let total = String(lowered.dropFirst("bytes */".count))
        guard let value = Int64(total), value >= 0 else { return nil }
        return value
    }
}

/// The response head the range policy decides on.
public struct RangeResponseFacts: Sendable, Equatable {
    public var statusCode: Int
    public var contentRange: ContentRange?
    /// Total from an unsatisfied `Content-Range: bytes */total` head. This is
    /// kept separate because `Content-Range` has no satisfiable byte range.
    public var unsatisfiedTotal: Int64?
    public var contentLength: Int64?
    public var etag: String?
    public var lastModified: String?

    public init(statusCode: Int, contentRange: ContentRange? = nil,
                unsatisfiedTotal: Int64? = nil, contentLength: Int64? = nil,
                etag: String? = nil, lastModified: String? = nil) {
        self.statusCode = statusCode
        self.contentRange = contentRange
        self.unsatisfiedTotal = unsatisfiedTotal
        self.contentLength = contentLength
        self.etag = etag
        self.lastModified = lastModified
    }
}

// MARK: - Errors

/// Transfer failures. Every message is redacted (no URLs, headers, tokens);
/// HTTP snippets are capped and scrubbed by the caller.
public enum TransferError: Error, LocalizedError, Equatable {
    case transport(String)
    case http(status: Int, snippet: String)
    case cancelled
    case writeFailure(String)
    /// A real local filesystem failure with an explicit download failure kind.
    /// Unlike `.writeFailure`, this does not assume every I/O error is disk-full.
    case fileFailure(kind: DownloadFailureKind)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .transport(let detail): return "Network failure: \(detail)"
        case .http(let status, let snippet):
            return snippet.isEmpty ? "Server returned HTTP \(status)." : "Server returned HTTP \(status): \(snippet)"
        case .cancelled: return "The download was cancelled."
        case .writeFailure(let detail): return "Could not write the download file: \(detail)"
        case .fileFailure(let kind): return kind.userMessage
        case .invalidResponse(let detail): return "Invalid server response: \(detail)"
        }
    }

    /// Converts Foundation/FileManager failures without leaking paths or other
    /// local details into diagnostics. Unknown local I/O failures fail closed as
    /// permission/write failures rather than being mislabeled as network errors.
    public static func fileFailure(for error: Error) -> TransferError {
        if let transferError = error as? TransferError { return transferError }
        let nsError = error as NSError
        let posix = nsError.domain == NSPOSIXErrorDomain ? nsError.code : 0
        if posix == 28 || posix == 122 || nsError.code == 644 {
            return .fileFailure(kind: .diskFull)
        }
        return .fileFailure(kind: .permissionDenied)
    }
}

// MARK: - Sink + directive

/// What the transport should do with the body, decided by the engine's
/// range policy against the current `.part` state.
public enum TransferDirective: Sendable, Equatable {
    /// Continue at `offset` (the partial keeps its existing bytes).
    case append(offset: Int64)
    /// Truncate and rewrite from byte 0.
    case restart
    /// Reject the response and stop the transfer.
    case abort(TransferError)
}

/// The byte pipeline of one transfer, owned by the engine and backed by the
/// `.part` file through the injected file system.
public protocol DownloadSink: Sendable {
    /// The response head arrived. Return the directive for the body; the
    /// sink applies truncation/seeking itself before the first chunk.
    func didReceiveResponse(facts: RangeResponseFacts) async throws -> TransferDirective

    /// A body chunk arrived (in order).
    func didReceiveData(_ data: Data) async throws

    /// The response body ended successfully.
    func didComplete() async throws

    /// The transfer failed (network, HTTP, or sink write error).
    func didFail(error: TransferError) async
}

/// Executes one download fetch and streams it to a sink.
///
/// Contract: the sink receives every outcome through its callbacks; `run`
/// returns normally once the sink has been notified of the terminal state.
/// It throws only when the transfer could not be set up at all (the sink is
/// then never called). Cancellation is expressed by the engine cancelling
/// the task running `run`; the sink may or may not see `.cancelled` after
/// that, and the engine treats task cancellation as a cancel regardless.
public protocol DownloadTransferring: Sendable {
    func run(_ request: DownloadHTTPRequest, sink: any DownloadSink) async throws
}
