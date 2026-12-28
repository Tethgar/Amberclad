import XCTest
@testable import DownloadsKit

/// Phase 6 Step 2: the pure state machine — every legal event per status,
/// invalid events refused, backoff scheduling for transient failures.
final class DownloadStateMachineTests: XCTestCase {
    private let now = 1_798_160_000

    // MARK: - Queued

    func testQueuedStartsAndPausesAndCancels() {
        XCTAssertEqual(DownloadStateMachine.transition(status: .queued, event: .start, now: now, attempts: 0)?.status,
                       .downloading)
        XCTAssertEqual(DownloadStateMachine.transition(status: .queued, event: .pauseRequested, now: now, attempts: 0)?.status,
                       .paused)
        let cancel = DownloadStateMachine.transition(status: .queued, event: .cancelRequested, now: now, attempts: 0)
        XCTAssertEqual(cancel?.deletesRow, true)
        XCTAssertEqual(cancel?.removesFiles, true)
        // A queued row refuses resume/retry/completion events.
        XCTAssertNil(DownloadStateMachine.transition(status: .queued, event: .resumeRequested, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .queued, event: .completed(byteCount: 1), now: now, attempts: 0))
    }

    // MARK: - Downloading

    func testDownloadingPauseKeepsPartial() {
        let pause = DownloadStateMachine.transition(status: .downloading, event: .pauseRequested, now: now, attempts: 0)
        XCTAssertEqual(pause?.status, .paused)
        XCTAssertFalse(pause?.removesFiles ?? true, "pause keeps the .part")
    }

    func testDownloadingCancelRemovesRowAndFiles() {
        let cancel = DownloadStateMachine.transition(status: .downloading, event: .cancelRequested, now: now, attempts: 1)
        XCTAssertEqual(cancel?.deletesRow, true)
        XCTAssertEqual(cancel?.removesFiles, true)
    }

    func testDownloadingCompletes() {
        let done = DownloadStateMachine.transition(status: .downloading, event: .completed(byteCount: 42), now: now, attempts: 0)
        XCTAssertEqual(done?.status, .completed)
        XCTAssertFalse(done?.deletesRow ?? true)
        XCTAssertFalse(done?.removesFiles ?? true)
    }

    func testTransientFailureKeepsPartialAndSchedulesRetry() {
        // `attempts` is the count so far; this failure makes it attempts+1,
        // so the first failure (attempts: 0) schedules 60 s out.
        let failure = DownloadStateMachine.transition(status: .downloading, event: .failed(kind: .network),
                                                      now: now, attempts: 0)
        XCTAssertEqual(failure?.status, .failed)
        XCTAssertFalse(failure?.removesFiles ?? true, "transient keeps the .part for resume")
        XCTAssertEqual(failure?.nextAttemptAt, now + 60, "first retry after 60 s")
        let second = DownloadStateMachine.transition(status: .downloading, event: .failed(kind: .serverError),
                                                     now: now, attempts: 1)
        XCTAssertEqual(second?.nextAttemptAt, now + 120)
        let third = DownloadStateMachine.transition(status: .downloading, event: .failed(kind: .diskFull),
                                                    now: now, attempts: 2)
        XCTAssertEqual(third?.nextAttemptAt, now + 240)
    }

    func testTerminalFailureRemovesPartialAndNeverSchedules() {
        for kind in [DownloadFailureKind.auth, .restricted, .remoteRemoved, .sizeMismatch, .permissionDenied] {
            let failure = DownloadStateMachine.transition(status: .downloading, event: .failed(kind: kind),
                                                          now: now, attempts: 1)
            XCTAssertEqual(failure?.status, .failed)
            XCTAssertEqual(failure?.removesFiles, true, "\(kind.rawValue) clears the .part")
            XCTAssertNil(failure?.nextAttemptAt, "\(kind.rawValue) never auto-retries")
        }
    }

    func testBackoffGrowsAndCaps() {
        XCTAssertEqual(DownloadStateMachine.backoffSeconds(attempt: 1), 60)
        XCTAssertEqual(DownloadStateMachine.backoffSeconds(attempt: 2), 120)
        XCTAssertEqual(DownloadStateMachine.backoffSeconds(attempt: 4), 480)
        XCTAssertEqual(DownloadStateMachine.backoffSeconds(attempt: 8), 3_600, "capped at one hour")
        XCTAssertEqual(DownloadStateMachine.backoffSeconds(attempt: 0), 60, "defensive")
    }

    func testDownloadingDeactivationAndReactivation() {
        let stop = DownloadStateMachine.transition(status: .downloading, event: .appDeactivated, now: now, attempts: 0)
        XCTAssertEqual(stop?.status, .paused, "quit normalises in-flight to paused")
        XCTAssertFalse(stop?.removesFiles ?? true)
        let back = DownloadStateMachine.transition(status: .downloading, event: .reactivated, now: now, attempts: 0)
        XCTAssertEqual(back?.status, .queued, "crash recovery re-queues")
    }

    // MARK: - Paused

    func testPausedResumesAndCancels() {
        let resume = DownloadStateMachine.transition(status: .paused, event: .resumeRequested, now: now, attempts: 0)
        XCTAssertEqual(resume?.status, .queued)
        XCTAssertNil(resume?.nextAttemptAt, "manual resume is immediate")
        let retry = DownloadStateMachine.transition(status: .paused, event: .retryRequested, now: now, attempts: 2)
        XCTAssertEqual(retry?.status, .queued)
        let cancel = DownloadStateMachine.transition(status: .paused, event: .cancelRequested, now: now, attempts: 0)
        XCTAssertEqual(cancel?.deletesRow, true)
        XCTAssertEqual(cancel?.removesFiles, true, "cancelling a paused download removes the .part")
        XCTAssertNil(DownloadStateMachine.transition(status: .paused, event: .failed(kind: .network), now: now, attempts: 0))
    }

    // MARK: - Failed

    func testFailedRetriesImmediatelyOrDeletes() {
        let retry = DownloadStateMachine.transition(status: .failed, event: .retryRequested, now: now, attempts: 3)
        XCTAssertEqual(retry?.status, .queued)
        XCTAssertNil(retry?.nextAttemptAt)
        let delete = DownloadStateMachine.transition(status: .failed, event: .deleteRequested, now: now, attempts: 3)
        XCTAssertEqual(delete?.deletesRow, true)
        XCTAssertEqual(delete?.removesFiles, true)
        XCTAssertNil(DownloadStateMachine.transition(status: .failed, event: .start, now: now, attempts: 3),
                     "a failed row only leaves via retry/delete")
    }

    // MARK: - Completed

    func testCompletedOnlyDeletes() {
        let delete = DownloadStateMachine.transition(status: .completed, event: .deleteRequested, now: now, attempts: 0)
        XCTAssertEqual(delete?.deletesRow, true)
        XCTAssertEqual(delete?.removesFiles, true, "deleting a completed download removes the final file")
        XCTAssertNil(DownloadStateMachine.transition(status: .completed, event: .pauseRequested, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .completed, event: .resumeRequested, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .completed, event: .failed(kind: .network), now: now, attempts: 0))
    }

    func testInvalidEventsEverywhereReturnNil() {
        // No event ever resurrects a completed row or double-starts a download.
        XCTAssertNil(DownloadStateMachine.transition(status: .downloading, event: .start, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .completed, event: .start, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .paused, event: .pauseRequested, now: now, attempts: 0))
        XCTAssertNil(DownloadStateMachine.transition(status: .failed, event: .pauseRequested, now: now, attempts: 0))
    }
}
