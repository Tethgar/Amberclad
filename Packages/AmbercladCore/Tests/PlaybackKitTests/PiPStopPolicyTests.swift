import XCTest
@testable import PlaybackKit

/// `PiPStopPolicy`: defers a stop requested while AVKit is still starting the
/// PiP window (the 2026-12-26 gate `criterion=pip-stop` defect), re-issues an
/// unacknowledged stop a bounded number of times, and resets when the window
/// closes.
final class PiPStopPolicyTests: XCTestCase {
    func testStopBeforeAnyStartIsIgnored() {
        var policy = PiPStopPolicy()
        XCTAssertEqual(policy.requestStop(at: 0), .none)
        XCTAssertFalse(policy.isStopping)
        XCTAssertFalse(policy.hasArmedRetry)
    }

    func testStopDuringStartIsDeferredUntilDidStart() {
        var policy = PiPStopPolicy()
        // Gate timeline: willStart at 0, stop 4 ms later, didStart 0.16 s later.
        XCTAssertEqual(policy.handle(.willStart, at: 0), .none)
        XCTAssertTrue(policy.isActive)
        XCTAssertTrue(policy.isStarting)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertTrue(policy.isStopPending)
        XCTAssertFalse(policy.isStopping)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
        XCTAssertFalse(policy.isStopPending)
        XCTAssertTrue(policy.isStopping)
        XCTAssertFalse(policy.isStarting)
    }

    func testRepeatedStopRequestsDuringStartIssueOneStop() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.01), .none)
        XCTAssertEqual(policy.requestStop(at: 0.02), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
        XCTAssertEqual(policy.requestStop(at: 0.17), .none)
    }

    func testStopAfterActiveSignalBeforeWillStartEventIsDeferred() {
        // `$isActive` publishes true at willStart, before the willStart event
        // is delivered: a stop in that gap must still be deferred, not lost.
        var policy = PiPStopPolicy()
        policy.handleActive(true)
        XCTAssertTrue(policy.isActive)
        XCTAssertTrue(policy.isStarting)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertTrue(policy.isStopPending)
        XCTAssertEqual(policy.handle(.willStart, at: 0.005), .none)
        XCTAssertTrue(policy.isStopPending)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
    }

    func testActiveSignalAndDidStartWithoutWillStartEventStillStops() {
        var policy = PiPStopPolicy()
        policy.handleActive(true)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
    }

    func testActiveSignalAloneIsNotAStopForIdlePolicy() {
        var policy = PiPStopPolicy()
        policy.handleActive(true)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .none)
        XCTAssertEqual(policy.requestStop(at: 1.0), .stop)
    }

    func testStopWhileActiveIssuesImmediately() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        _ = policy.handle(.didStart, at: 0.16)
        XCTAssertEqual(policy.requestStop(at: 1.0), .stop)
        XCTAssertTrue(policy.isStopping)
        XCTAssertTrue(policy.hasArmedRetry)
    }

    func testUnacknowledgedStopIsRetriedBoundedTimes() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        _ = policy.handle(.didStart, at: 0.16)
        XCTAssertEqual(policy.requestStop(at: 10.0), .stop)
        XCTAssertEqual(policy.retryIfDue(at: 10.0 + PiPStopPolicy.retryInterval / 2), .none)
        let firstRetry = 10.0 + PiPStopPolicy.retryInterval
        XCTAssertEqual(policy.retryIfDue(at: firstRetry), .stop)
        let secondRetry = firstRetry + PiPStopPolicy.retryInterval
        XCTAssertEqual(policy.retryIfDue(at: secondRetry - 0.01), .none)
        XCTAssertEqual(policy.retryIfDue(at: secondRetry), .stop)
        XCTAssertFalse(policy.hasArmedRetry)
        XCTAssertEqual(policy.retryIfDue(at: 60), .none)
    }

    func testWillStopDisarmsRetries() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        _ = policy.handle(.didStart, at: 0.16)
        XCTAssertEqual(policy.requestStop(at: 1.0), .stop)
        XCTAssertEqual(policy.handle(.willStop, at: 1.1), .none)
        XCTAssertTrue(policy.isStopping)
        XCTAssertFalse(policy.hasArmedRetry)
        XCTAssertEqual(policy.retryIfDue(at: 10), .none)
        // A second request while stopping is not re-issued by hand.
        XCTAssertEqual(policy.requestStop(at: 1.2), .none)
    }

    func testDeferredStopIsAlsoRetriedIfUnacknowledged() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
        XCTAssertEqual(policy.retryIfDue(at: 0.16 + PiPStopPolicy.retryInterval), .stop)
        XCTAssertEqual(policy.retryIfDue(at: 0.16 + 2 * PiPStopPolicy.retryInterval), .stop)
        XCTAssertFalse(policy.hasArmedRetry)
    }

    func testDidStopResetsForTheNextRound() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.01), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .stop)
        XCTAssertEqual(policy.handle(.willStop, at: 0.2), .none)
        XCTAssertEqual(policy.handle(.didStop, at: 0.4), .none)
        XCTAssertFalse(policy.isActive)
        XCTAssertFalse(policy.isStopping)
        XCTAssertFalse(policy.hasArmedRetry)

        // Next round: a stop during the new start is deferred again.
        XCTAssertEqual(policy.handle(.willStart, at: 10), .none)
        XCTAssertEqual(policy.requestStop(at: 10.01), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 10.16), .stop)
    }

    func testHandleActiveFalseClearsPendingStop() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        policy.handleActive(false)
        XCTAssertFalse(policy.isActive)
        XCTAssertFalse(policy.isStopPending)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .none)

        // A fresh start after the reset behaves normally.
        XCTAssertEqual(policy.handle(.willStart, at: 1), .none)
        XCTAssertEqual(policy.requestStop(at: 1.5), .none)
        XCTAssertEqual(policy.handle(.didStart, at: 1.6), .stop)
    }

    func testFailedStartClearsState() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertEqual(policy.handle(.failedToStart("no picture"), at: 0.1), .none)
        XCTAssertFalse(policy.isActive)
        XCTAssertFalse(policy.isStarting)
        XCTAssertFalse(policy.isStopPending)
        XCTAssertFalse(policy.hasArmedRetry)
        XCTAssertEqual(policy.requestStop(at: 0.2), .none)
    }

    func testRequestStopAfterRetryExhaustionRearmsAndReissues() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        _ = policy.handle(.didStart, at: 0.16)
        XCTAssertEqual(policy.requestStop(at: 10.0), .stop)
        // Exhaust the bounded retries without any willStop: every issued
        // stop was dropped again (the original defect persisting).
        let firstRetry = 10.0 + PiPStopPolicy.retryInterval
        XCTAssertEqual(policy.retryIfDue(at: firstRetry), .stop)
        XCTAssertEqual(policy.retryIfDue(at: firstRetry + PiPStopPolicy.retryInterval), .stop)
        XCTAssertFalse(policy.hasArmedRetry)

        // A later Exit PiP press must be able to re-issue the stop.
        XCTAssertEqual(policy.requestStop(at: 20.0), .stop)
        XCTAssertTrue(policy.hasArmedRetry)
        XCTAssertEqual(policy.retryIfDue(at: 20.0 + PiPStopPolicy.retryInterval), .stop)
    }

    func testWillStopWhileStopIsPendingClearsPending() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        XCTAssertEqual(policy.requestStop(at: 0.004), .none)
        XCTAssertTrue(policy.isStopPending)
        // AVKit acknowledges the stop even though the start transition had
        // not finished: the pending flag must not survive into the close
        // tail, and a late didStart must not re-issue it.
        XCTAssertEqual(policy.handle(.willStop, at: 0.05), .none)
        XCTAssertFalse(policy.isStopPending)
        XCTAssertTrue(policy.isStopping)
        XCTAssertEqual(policy.handle(.didStart, at: 0.16), .none)
        XCTAssertFalse(policy.hasArmedRetry)
    }

    func testRetryIfDueIsNoOpWhileNotStopping() {
        var policy = PiPStopPolicy()
        _ = policy.handle(.willStart, at: 0)
        _ = policy.handle(.didStart, at: 0.16)
        // Active but no stop requested: a stale retry tick must not issue one.
        XCTAssertEqual(policy.retryIfDue(at: 100), .none)
        XCTAssertFalse(policy.hasArmedRetry)
    }
}
