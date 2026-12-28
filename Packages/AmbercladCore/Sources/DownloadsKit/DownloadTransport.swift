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
        // "<first>-<last>/<total>"
        guard let slash = spec.firstIndex(of: "/") else { return nil }
        let rangePart = spec[spec.startIndex..<slash]
        let totalPart = spec[spec.index(after: slash)...]
        guard let dash = rangePart.firstIndex(of: "-") else { return nil }
        guard let first = Int64(rangePart[rangePart.startIndex..<dash]),
              let last = Int64(rangePart[rangePart.index(after: dash)...]) else { return nil }
        let total: Int64?
        if totalPart == "*" {
            total = nil
        } else if let parsed = Int64(totalPart) {
            total = parsed
        } else {
            return nil
        }
        guard first <= last || total == nil else { return nil }
        return ContentRange(firstByte: first, lastByte: last, total: total)
    }
}

/// The response head the range policy decides on.
public struct RangeResponseFacts: Sendable, Equatable {
    public var statusCode: Int
    public var contentRange: ContentRange?
    public var contentLength: Int64?
    public var etag: String?
    public var lastModified: String?

    public init(statusCode: Int, contentRange: ContentRange? = nil,
                contentLength: Int64? = nil, etag: String? = nil,
                lastModified: String? = nil) {
        self.statusCode = statusCode
        self.contentRange = contentRange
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
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .transport(let detail): return "Network failure: \(detail)"
        case .http(let status, let snippet):
            return snippet.isEmpty ? "Server returned HTTP \(status)." : "Server returned HTTP \(status): \(snippet)"
        case .cancelled: return "The download was cancelled."
        case .writeFailure(let detail): return "Could not write the download file: \(detail)"
        case .invalidResponse(let detail): return "Invalid server response: \(detail)"
        }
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
