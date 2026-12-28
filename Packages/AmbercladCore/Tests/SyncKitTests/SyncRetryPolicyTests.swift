import XCTest
@testable import SyncKit

/// Phase 4 Step 2: retry/backoff schedule and calibratable timing defaults.
final class SyncRetryPolicyTests: XCTestCase {
    func testBackoffGrowsAndCaps() {
        let policy = RetryPolicy()
        XCTAssertEqual(policy.base, 1)
        XCTAssertEqual(policy.factor, 2)
        XCTAssertEqual(policy.maxDelay, 60)
        XCTAssertEqual(policy.jitterFraction, 0.2)
        XCTAssertEqual(policy.maxCompletionAttempts, 5)
        XCTAssertEqual(policy.maxExplicitAttempts, 3)

        // No jitter (random 0.5): base * factor^(attempt - 1), capped at maxDelay.
        XCTAssertEqual(policy.delay(attempt: 1, random: 0.5), 1, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 2, random: 0.5), 2, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 3, random: 0.5), 4, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 4, random: 0.5), 8, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 5, random: 0.5), 16, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 6, random: 0.5), 32, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 7, random: 0.5), 60, accuracy: 0.000_001, "capped at maxDelay")
        XCTAssertEqual(policy.delay(attempt: 100, random: 0.5), 60, accuracy: 0.000_001)

        // Nominal growth is monotonic non-decreasing; no jitter value exceeds the cap.
        var previous: TimeInterval = 0
        for attempt in 1...12 {
            for random in [0.0, 0.25, 0.5, 0.75, 1.0] {
                let delay = policy.delay(attempt: attempt, random: random)
                XCTAssertGreaterThan(delay, 0)
                XCTAssertLessThanOrEqual(delay, policy.maxDelay)
            }
            let nominal = policy.delay(attempt: attempt, random: 0.5)
            XCTAssertGreaterThanOrEqual(nominal, previous)
            previous = nominal
        }
        XCTAssertEqual(policy.delay(attempt: 0), 0, "attempts are 1-based")
    }

    func testJitterDeterministicWithInjectedRandom() {
        let policy = RetryPolicy(base: 2, factor: 2, maxDelay: 60, jitterFraction: 0.2,
                                 maxCompletionAttempts: 5, maxExplicitAttempts: 3)
        // Same inputs → same output.
        XCTAssertEqual(policy.delay(attempt: 3, random: 0.25), policy.delay(attempt: 3, random: 0.25))
        XCTAssertEqual(policy.delay(attempt: 4, random: 0.9), policy.delay(attempt: 4, random: 0.9))
        // random 0.5 is no jitter.
        XCTAssertEqual(policy.delay(attempt: 1, random: 0.5), 2, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 3, random: 0.5), 8, accuracy: 0.000_001)
        // Extremes move ±jitterFraction around nominal.
        XCTAssertEqual(policy.delay(attempt: 1, random: 0), 2 * 0.8, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 1, random: 1), 2 * 1.2, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 3, random: 0), 8 * 0.8, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 3, random: 1), 8 * 1.2, accuracy: 0.000_001)
        // Jitter is monotonic in the injected random value.
        let low = policy.delay(attempt: 2, random: 0.1)
        let mid = policy.delay(attempt: 2, random: 0.5)
        let high = policy.delay(attempt: 2, random: 0.9)
        XCTAssertLessThan(low, mid)
        XCTAssertLessThan(mid, high)
        // Jitter never pushes past the cap.
        XCTAssertEqual(policy.delay(attempt: 10, random: 1), 60, accuracy: 0.000_001)
        XCTAssertEqual(policy.delay(attempt: 10, random: 0), 60 * 0.8, accuracy: 0.000_001)
        // Out-of-range random is clamped rather than flipping the jitter sign.
        XCTAssertEqual(policy.delay(attempt: 1, random: -3), policy.delay(attempt: 1, random: 0))
        XCTAssertEqual(policy.delay(attempt: 1, random: 7), policy.delay(attempt: 1, random: 1))
    }

    func testPolicyGivesUpAfterMaxAttempts() {
        let policy = RetryPolicy()
        XCTAssertFalse(policy.givesUp(attempts: 0, explicit: false))
        XCTAssertFalse(policy.givesUp(attempts: 4, explicit: false))
        XCTAssertTrue(policy.givesUp(attempts: 5, explicit: false), "completion rows get 5 attempts")
        XCTAssertTrue(policy.givesUp(attempts: 6, explicit: false))
        XCTAssertFalse(policy.givesUp(attempts: 2, explicit: true))
        XCTAssertTrue(policy.givesUp(attempts: 3, explicit: true), "explicit intents get 3 attempts")
        XCTAssertTrue(policy.canRetry(attempts: 4, explicit: false))
        XCTAssertFalse(policy.canRetry(attempts: 5, explicit: false))
        XCTAssertTrue(policy.canRetry(attempts: 2, explicit: true))
        XCTAssertFalse(policy.canRetry(attempts: 3, explicit: true))
        XCTAssertEqual(policy.maxAttempts(explicit: false), 5)
        XCTAssertEqual(policy.maxAttempts(explicit: true), 3)

        // Every budget is overridable.
        let custom = RetryPolicy(base: 0.5, factor: 3, maxDelay: 10, jitterFraction: 0.1,
                                 maxCompletionAttempts: 2, maxExplicitAttempts: 1)
        XCTAssertEqual(custom.delay(attempt: 1, random: 0.5), 0.5, accuracy: 0.000_001)
        XCTAssertEqual(custom.delay(attempt: 2, random: 0.5), 1.5, accuracy: 0.000_001)
        XCTAssertEqual(custom.delay(attempt: 3, random: 0.5), 4.5, accuracy: 0.000_001)
        XCTAssertEqual(custom.delay(attempt: 4, random: 0.5), 10, accuracy: 0.000_001)
        XCTAssertFalse(custom.givesUp(attempts: 1, explicit: false))
        XCTAssertTrue(custom.givesUp(attempts: 2, explicit: false))
        XCTAssertFalse(custom.givesUp(attempts: 0, explicit: true))
        XCTAssertTrue(custom.givesUp(attempts: 1, explicit: true))
    }

    func testTimingDefaultsAndOverrides() {
        let timing = SyncTiming()
        XCTAssertEqual(timing.heartbeat, 10)
        XCTAssertEqual(timing.settleDelay, 1.0)
        XCTAssertEqual(timing.explicitSettleDelay, 1.5)
        XCTAssertEqual(timing.terminationFlushTimeout, 1.2)
        XCTAssertEqual(timing.scopeSwitchFlushTimeout, 1.5)
        XCTAssertEqual(timing.pollInterval, 10)
        XCTAssertEqual(timing.remoteDebounce, 0.5)
        XCTAssertEqual(timing.mirrorWriteInterval, 5)
        XCTAssertEqual(SyncTiming.default, timing)

        let custom = SyncTiming(heartbeat: 5, settleDelay: 2, explicitSettleDelay: 3,
                                terminationFlushTimeout: 0.5, scopeSwitchFlushTimeout: 0.75,
                                pollInterval: 20, remoteDebounce: 0.25, mirrorWriteInterval: 1)
        XCTAssertEqual(custom.heartbeat, 5)
        XCTAssertEqual(custom.settleDelay, 2)
        XCTAssertEqual(custom.explicitSettleDelay, 3)
        XCTAssertEqual(custom.terminationFlushTimeout, 0.5)
        XCTAssertEqual(custom.scopeSwitchFlushTimeout, 0.75)
        XCTAssertEqual(custom.pollInterval, 20)
        XCTAssertEqual(custom.remoteDebounce, 0.25)
        XCTAssertEqual(custom.mirrorWriteInterval, 1)
    }
}
