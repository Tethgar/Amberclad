import Foundation

/// The production transport (Phase 6 PLAN §5): a foreground `URLSession` data
/// task that streams the response body into the engine's `.part` sink.
///
/// Chosen over a background `URLSessionDownloadTask` because:
/// - the request (and its `X-Plex-Token` header) stays in-process and is never
///   handed to `nsurlsessiond` or written to disk;
/// - the resume point is our own `.part` length (`Range: bytes=N-` +
///   `If-Range`), inspectable and repairable, rather than an opaque resume blob;
/// - pause/cancel/rename stay under our control (no daemon relaunch events).
///
/// This type is stateless (each `run` builds its own ephemeral session +
/// delegate), so it is trivially `Sendable`. `run` observes task cancellation
/// at every event boundary (and once more after the stream ends): pause,
/// cancel, delete, wipe and quit all cancel the task running `run`, and the
/// transport then stops the URLSession task + session so the body never keeps
/// appending to the `.part` behind a paused or removed row. It is not exercised
/// by unit tests (no network in the test suite); correctness is established by
/// the smoke and live-probe passes.
public final class URLSessionDownloadTransport: DownloadTransferring, @unchecked Sendable {
    public init() {}

    public func run(_ request: DownloadHTTPRequest, sink: any DownloadSink) async throws {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "GET"
        urlRequest.allHTTPHeaderFields = request.headers
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        // Never let a cache or cookie jar touch the request/response.
        // (URLSessionConfiguration is a class — the binding is `let`; the
        // object's properties are configured below.)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldUsePipelining = false
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 7 * 24 * 60 * 60

        let delegate = _StreamDelegate()
        let stream = AsyncStream<DownloadStreamEvent> { continuation in
            delegate.eventContinuation = continuation
        }
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: urlRequest)
        task.resume()
        // Every exit—including sink exceptions and cancellation—must tear down
        // the task/session and terminate the delegate continuation.
        defer {
            task.cancel()
            session.invalidateAndCancel()
            delegate.eventContinuation?.finish()
        }

        var sawResponse = false
        var aborted = false
        var completionError: Error?

        for await event in stream {
            // Pause/cancel/quit cancels the task running `run`. Observe it at
            // every event boundary: tear the URLSession task + session down so
            // the body stops streaming into the `.part`, stop the delegate, and
            // surface the cancellation as `CancellationError` (the engine treats
            // it as a cancel, never a failure). The engine also invalidates the
            // sink independently, so even an event that slips past this check
            // cannot append to a paused/removed row.
            if Task.isCancelled {
                task.cancel()
                session.invalidateAndCancel()
                delegate.eventContinuation?.finish()
                throw CancellationError()
            }
            if aborted { continue } // stop feeding the sink once we abort
            switch event {
            case .response(let facts):
                sawResponse = true
                let directive = try await sink.didReceiveResponse(facts: facts)
                switch directive {
                case .abort:
                    aborted = true
                    task.cancel()
                case .append, .restart:
                    () // the sink applies truncation/seeking; keep streaming
                }
            case .data(let data):
                try await sink.didReceiveData(data)
            case .finished(let error):
                completionError = error
            }
        }

        // The stream has finished (the delegate ended it on completion, or the
        // cancellation check above tore it down). A cancellation landing after
        // the last event must still not complete or fail the sink.
        if Task.isCancelled {
            task.cancel()
            session.invalidateAndCancel()
            delegate.eventContinuation?.finish()
            throw CancellationError()
        }
        if aborted {
            // The sink already recorded the outcome in didReceiveResponse.
            session.invalidateAndCancel()
            return
        }
        if let error = completionError {
            await sink.didFail(error: Self.mapTransportError(error))
        } else if sawResponse {
            try await sink.didComplete()
        } else {
            await sink.didFail(error: .invalidResponse("The server did not return a response."))
        }
        session.invalidateAndCancel()
    }

    /// Maps a URLSession terminal error to a redacted `TransferError`. Without
    /// a response head there is no HTTP status, so this is transport-level.
    private static func mapTransportError(_ error: Error) -> TransferError {
        // Deliberately generic: the raw error text can embed URLs, and PLAN §9
        // forbids URLs/headers/tokens in surfaced messages.
        return .transport("The connection to the server failed.")
    }
}

/// Events delivered in order by the delegate: the response head, body chunks,
/// then the terminal outcome. File-scoped so both the transport and its
/// delegate can name it.
fileprivate enum DownloadStreamEvent: Sendable {
    case response(RangeResponseFacts)
    case data(Data)
    case finished(error: Error?)
}

// MARK: - Delegate

/// Per-transfer delegate: forwards the response head, body chunks, and terminal
/// outcome to the `run` loop through one ordered `AsyncStream`.
private final class _StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var eventContinuation: AsyncStream<DownloadStreamEvent>.Continuation?

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let facts = Self.facts(from: response)
        eventContinuation?.yield(.response(facts))
        // Allow the body through; the sink/range policy decides whether to keep it.
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        eventContinuation?.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        eventContinuation?.yield(.finished(error: error))
        eventContinuation?.finish()
    }

    /// Extracts the range-relevant head from an `URLResponse`.
    private static func facts(from response: URLResponse) -> RangeResponseFacts {
        guard let http = response as? HTTPURLResponse else {
            return RangeResponseFacts(statusCode: 0)
        }
        let statusCode = http.statusCode
        let contentRangeHeader = http.value(forHTTPHeaderField: "Content-Range")
        let contentRange = contentRangeHeader.flatMap(ContentRange.parse)
        let unsatisfiedTotal = contentRangeHeader.flatMap(ContentRange.unsatisfiedTotal)
        let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap { Int64($0) }
        let etag = http.value(forHTTPHeaderField: "ETag")
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")
        return RangeResponseFacts(statusCode: statusCode, contentRange: contentRange,
                                  unsatisfiedTotal: unsatisfiedTotal,
                                  contentLength: contentLength, etag: etag,
                                  lastModified: lastModified)
    }
}
