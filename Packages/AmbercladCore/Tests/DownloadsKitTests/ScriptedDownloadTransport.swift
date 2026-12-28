import Foundation
@testable import DownloadsKit

/// Scripted `DownloadTransferring` test double (Phase 6 Step 4). Each `run`
/// consumes the next queued `Step` and replays it into the sink: response
/// head, body chunks, then completion or a terminal error. A `hold` step
/// suspends after its chunks (until the task is cancelled) so tests can pause
/// / crash a transfer mid-flight. Requests are recorded so tests can assert
/// `Range`/`If-Range` headers and that the URL comes from the resolver.
///
/// Lock-based (not an actor) so tests can queue steps and inspect requests
/// synchronously; `run` stays `async` per the protocol.
final class ScriptedDownloadTransport: DownloadTransferring, @unchecked Sendable {
    /// One canned transfer outcome.
    struct Step {
        var facts: RangeResponseFacts
        var chunks: [Data]
        /// When set, `didFail` fires instead of `didComplete` after the chunks.
        var terminalError: TransferError?
        /// Suspend after the chunks (cancellable) — models an in-flight pause.
        var hold: Bool
    }

    private let lock = NSLock()
    private var queue: [Step] = []
    private var recorded: [DownloadHTTPRequest] = []

    /// Queues the outcome for the next `run`.
    func enqueueStep(facts: RangeResponseFacts, chunks: [Data] = [],
                     terminalError: TransferError? = nil, hold: Bool = false) {
        lock.lock()
        queue.append(Step(facts: facts, chunks: chunks,
                          terminalError: terminalError, hold: hold))
        lock.unlock()
    }

    /// Every request the engine has issued, in order.
    func recordedRequests() -> [DownloadHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Records the request and pops the next scripted step (synchronous so the
    /// NSLock calls stay out of an `async` lexical context).
    private func takeStep(for request: DownloadHTTPRequest) throws -> Step {
        lock.lock()
        recorded.append(request)
        guard !queue.isEmpty else {
            lock.unlock()
            throw TransferError.invalidResponse("no scripted step is queued")
        }
        let step = queue.removeFirst()
        lock.unlock()
        return step
    }

    func run(_ request: DownloadHTTPRequest, sink: any DownloadSink) async throws {
        let step = try takeStep(for: request)
        let directive = try await sink.didReceiveResponse(facts: step.facts)
        switch directive {
        case .abort:
            // The sink already recorded the outcome (size mismatch / hard fail).
            return
        case .append, .restart:
            for chunk in step.chunks {
                try Task.checkCancellation()
                try await sink.didReceiveData(chunk)
            }
            if step.hold {
                // Suspend until the task is cancelled (pause / cancel / quit).
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
            if let error = step.terminalError {
                await sink.didFail(error: error)
            } else {
                try await sink.didComplete()
            }
        }
    }
}

/// Scripted resolver test double (Phase 6 Step 4). Stands in for the app's
/// "re-resolve the part from live metadata" closure: returns a fixed URL +
/// headers + expected size, hands out a (possibly changing) part key per
/// call, and records every request so tests can prove the engine re-resolves
/// before each start/resume and never trusts the stored key.
///
/// Lock-based (not an actor) so tests can inspect calls synchronously.
final class ResolveStub: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL
    private var headers: [String: String]
    private var expectedSize: Int64?
    private var partKeys: [String]
    private var calls: [DownloadResolveRequest] = []

    init(url: URL, headers: [String: String] = [:], expectedSize: Int64? = nil,
         partKeys: [String] = ["resolved-part-key"]) {
        self.url = url
        self.headers = headers
        self.expectedSize = expectedSize
        self.partKeys = partKeys
    }

    func resolve(_ request: DownloadResolveRequest) -> ResolvedDownloadSource {
        lock.lock()
        calls.append(request)
        let index = min(calls.count - 1, max(0, partKeys.count - 1))
        let key = partKeys.isEmpty ? nil : partKeys[index]
        lock.unlock()
        return ResolvedDownloadSource(url: url, headers: headers,
                                      expectedSize: expectedSize, partKey: key)
    }

    func callCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.count
    }

    func lastRequest() -> DownloadResolveRequest? {
        lock.lock()
        defer { lock.unlock() }
        return calls.last
    }

    func allRequests() -> [DownloadResolveRequest] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}
