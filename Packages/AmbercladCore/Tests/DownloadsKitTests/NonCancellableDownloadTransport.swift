import Foundation
@testable import DownloadsKit

/// A `DownloadTransferring` double that deliberately does NOT observe task
/// cancellation (Phase 6 fix round — verifier Major). The production transport
/// stops when the engine cancels its task; this double keeps delivering body
/// chunks after cancellation so the tests can prove the engine's *own* guards
/// hold independently of a cooperative transport:
///
/// - the invalidated `PartTransferSink` refuses every append / complete / fail
///   once the row is paused, cancelled, deleted or wiped, so a non-cooperative
///   transport cannot grow or resurrect the `.part` behind a paused/removed row;
/// - the transfer-generation guard refuses a stale writer's outcome, so a
///   transfer superseded by a pause/cancel/resume can neither finalize nor
///   clobber the live task's bookkeeping.
///
/// Pacing uses `Task.sleep` with the cancellation error swallowed, so
/// `Task.cancel()` cannot stop the loop; the spam phase is bounded
/// (`spamChunks`) so a failing test cannot spin forever and hang the suite.
///
/// Lock-based (not an actor) so tests can queue runs and release the gate
/// synchronously; `run` stays `async` per the protocol.
final class NonCancellableDownloadTransport: DownloadTransferring, @unchecked Sendable {
    /// How a single `run` ends once its body (and any spam) has been delivered.
    enum Terminal {
        case complete            // `didComplete()` on the sink
        case fail(TransferError) // `didFail(error:)` on the sink
        case `throw`(TransferError) // throws from `run` (the setup-failure path)
    }

    /// One canned run: response head, initial chunks, an optional cancellation-
    /// proof gate, a bounded spam phase, and the terminal outcome.
    struct Run {
        var facts: RangeResponseFacts
        var chunks: [Data]
        /// Suspend after `chunks` until `releaseSpam()`. Task cancellation does
        /// not end the suspension (a continuation has no cancellation channel),
        /// which models an in-flight transfer that keeps running after the
        /// engine cancels its task.
        var holdAfterChunks: Bool
        /// Body chunks delivered after the gate, ignoring cancellation. The sink
        /// refuses them once the engine invalidated it. Bounded so a stuck test
        /// cannot spin forever.
        var spamChunks: Int
        var terminal: Terminal
    }

    private let lock = NSLock()
    private var queue: [Run] = []
    private var pendingGate: CheckedContinuation<Void, Never>?
    /// Set once `releaseSpam()` runs. A run that reaches the gate afterwards
    /// does not suspend, which closes the release-before-suspend race.
    private var released = false
    private var finishedRuns = 0

    /// Queues the outcome for the next `run`.
    func enqueueRun(facts: RangeResponseFacts, chunks: [Data] = [],
                    holdAfterChunks: Bool = false, spamChunks: Int = 0,
                    terminal: Terminal = .complete) {
        lock.lock()
        queue.append(Run(facts: facts, chunks: chunks,
                         holdAfterChunks: holdAfterChunks, spamChunks: spamChunks,
                         terminal: terminal))
        lock.unlock()
    }

    /// Opens the cancellation-proof gate, resuming a run suspended in
    /// `holdAfterChunks`. Idempotent, and safe to call before the run reaches
    /// the gate (the run then does not suspend).
    func releaseSpam() {
        lock.lock()
        released = true
        let gate = pendingGate
        pendingGate = nil
        lock.unlock()
        gate?.resume()
    }

    /// Number of `run` invocations that have finished (returned or thrown).
    func completedRuns() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return finishedRuns
    }

    /// Records the request and pops the next queued run (synchronous so the
    /// NSLock calls stay out of an `async` lexical context).
    private func takeRun(for request: DownloadHTTPRequest) throws -> Run {
        lock.lock()
        guard !queue.isEmpty else {
            lock.unlock()
            throw TransferError.invalidResponse("no run is queued")
        }
        let run = queue.removeFirst()
        lock.unlock()
        return run
    }

    func run(_ request: DownloadHTTPRequest, sink: any DownloadSink) async throws {
        let run = try takeRun(for: request)
        let directive = try await sink.didReceiveResponse(facts: run.facts)
        switch directive {
        case .abort:
            // The sink already recorded the outcome (size mismatch / hard fail /
            // invalidated). Stop.
            noteCompletion()
            return
        case .append, .restart:
            // Deliver the initial body even if the task was cancelled: the sink
            // is still valid at this point (invalidation happens on pause).
            for chunk in run.chunks {
                _ = try? await sink.didReceiveData(chunk)
            }
            await holdIfNeeded(run.holdAfterChunks)
            // Spam phase: keep delivering while ignoring cancellation. The sink
            // refuses these once the engine invalidated it — that refusal is
            // exactly what the tests assert.
            let filler = Data(repeating: 0x5A, count: 64)
            for _ in 0..<run.spamChunks {
                // Pace without a cancellation checkpoint: swallow the throw so
                // `Task.cancel()` cannot stop the loop.
                do { try await Task.sleep(nanoseconds: 1_000_000) } catch { /* keep going */ }
                _ = try? await sink.didReceiveData(filler)
            }
            switch run.terminal {
            case .complete:
                _ = try? await sink.didComplete()
            case .fail(let error):
                await sink.didFail(error: error)
            case .throw(let error):
                noteCompletion()
                throw error
            }
        }
        noteCompletion()
    }

    /// Suspend until `releaseSpam()`. Cancellation does not end the suspension.
    /// The release check happens under the lock where the continuation is
    /// stored, so a release that lands before the suspension resumes it
    /// immediately instead of hanging.
    private func holdIfNeeded(_ hold: Bool) async {
        guard hold else { return }
        await withCheckedContinuation { cont in
            lock.lock()
            if released {
                lock.unlock()
                cont.resume() // release beat us to the gate
                return
            }
            pendingGate = cont
            lock.unlock()
        }
    }

    private func noteCompletion() {
        lock.lock()
        finishedRuns += 1
        lock.unlock()
    }
}