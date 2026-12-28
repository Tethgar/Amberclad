import XCTest
@testable import SyncKit
@testable import PlexKit

/// Phase 4 Step 4: pure remote-monitor poll/debounce logic + engine hint handling.
final class RemoteMonitorLogicTests: XCTestCase {
    private typealias D = EngineTestDefaults

    func testPollDueEveryTenSecondsWhileActive() {
        var state = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        XCTAssertFalse(state.pollDue(now: 1000), "inactive monitor never polls")
        state.setActive(true, now: 1000)
        XCTAssertTrue(state.pollDue(now: 1000), "activation makes a poll due immediately")
        state.notePoll(now: 1000)
        XCTAssertFalse(state.pollDue(now: 1000.1))
        XCTAssertFalse(state.pollDue(now: 1005))
        XCTAssertFalse(state.pollDue(now: 1009.9))
        XCTAssertTrue(state.pollDue(now: 1010), "due every 10 s while active")
        state.notePoll(now: 1010)
        XCTAssertFalse(state.pollDue(now: 1015))
        XCTAssertFalse(state.pollDue(now: 1019.99))
        XCTAssertTrue(state.pollDue(now: 1020))
    }

    func testPollSkippedWhenInactive() {
        var state = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        state.setActive(true, now: 1000)
        state.notePoll(now: 1000)
        state.setActive(false, now: 1001)
        XCTAssertFalse(state.pollDue(now: 1001))
        XCTAssertFalse(state.pollDue(now: 1010))
        XCTAssertFalse(state.pollDue(now: 5000), "inactive monitor never polls, even long after the interval")

        // Deactivation drops pending hints.
        state.setActive(true, now: 2000)
        state.noteHint(RemoteHint.hint(for: D.key, at: 2001), now: 2001)
        state.setActive(false, now: 2002)
        XCTAssertTrue(state.pendingHintKeys.isEmpty)
    }

    func testPollImmediateOnActivationAndReconnect() {
        var state = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        XCTAssertFalse(state.pollDue(now: 1000))
        state.setActive(true, now: 1000)
        XCTAssertTrue(state.pollDue(now: 1000), "immediate poll on activation")
        state.notePoll(now: 1000)
        XCTAssertFalse(state.pollDue(now: 1004), "not due inside the interval")

        // Reconnect / manual refresh / wake request an immediate poll.
        state.requestImmediatePoll()
        XCTAssertTrue(state.pollDue(now: 1004), "immediate poll on reconnect")
        state.notePoll(now: 1004)
        XCTAssertFalse(state.pollDue(now: 1005))
        XCTAssertFalse(state.pollDue(now: 1013.9))
        XCTAssertTrue(state.pollDue(now: 1014), "then back to the 10 s cadence")
    }

    func testDebounceCollapsesHintBurst() {
        var state = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        state.setActive(true, now: 100)
        state.notePoll(now: 100)

        state.noteHint(RemoteHint(ratingKeys: [D.key], receivedAt: 100.0), now: 100.0)
        state.noteHint(RemoteHint(ratingKeys: ["20082"], receivedAt: 100.1), now: 100.1)
        state.noteHint(RemoteHint(ratingKeys: [D.key, "30001"], receivedAt: 100.2), now: 100.2)
        XCTAssertEqual(state.pendingHintKeys, [D.key, "20082", "30001"], "burst keys collapse into one set")
        XCTAssertNil(state.dueHintKeys(now: 100.5), "still debouncing")
        XCTAssertNil(state.dueHintKeys(now: 100.69), "trailing debounce: 0.5 s after the LAST hint")
        XCTAssertEqual(state.dueHintKeys(now: 100.7), [D.key, "20082", "30001"], "one batch for the whole burst")
        XCTAssertEqual(state.consumeHintKeys(), [D.key, "20082", "30001"])
        XCTAssertNil(state.dueHintKeys(now: 100.8), "consumed: nothing left")
        XCTAssertTrue(state.pendingHintKeys.isEmpty)

        // The next hint starts a fresh debounce window.
        state.noteHint(RemoteHint(ratingKeys: ["30001"], receivedAt: 101), now: 101)
        XCTAssertNil(state.dueHintKeys(now: 101.4))
        XCTAssertEqual(state.dueHintKeys(now: 101.5), ["30001"])

        // Empty hints are ignored (no synthetic invalidation).
        var empty = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        empty.noteHint(RemoteHint(ratingKeys: []), now: 1)
        XCTAssertFalse(empty.hubInvalidationPending)
        XCTAssertNil(empty.dueHintKeys(now: 100))

        // Active-key detection helper.
        var active = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        active.setActiveKey(D.key, active: true)
        XCTAssertTrue(active.touchesActiveKey([D.key]))
        XCTAssertFalse(active.touchesActiveKey(["20082"]))
    }

    func testHintForActiveKeyDoesNotOverwritePlayhead() async throws {
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        await D.begin(engine, startTimeMs: D.belowThreshold, now: 1000)
        await engine.step(now: 1000) // playing report sent, server offset = local playhead

        // Another device moved the item forward on the server.
        await transport.setViewOffset(D.key, 900_000)
        await engine.handleRemoteHint(RemoteHint.hint(for: D.key, at: 1001), now: 1001)

        // Inside the debounce window nothing is fetched.
        await engine.step(now: 1001.2)
        let fetchesDuringDebounce = await transport.fetchCalls()
        XCTAssertTrue(fetchesDuringDebounce.isEmpty)

        // After the debounce the hint is processed and the server state is read.
        await engine.step(now: 1001.5)
        let fetches = await transport.fetchCalls()
        XCTAssertEqual(fetches.count, 1)

        let overrides = await engine.mirrorOverrides(scope: D.scope)
        let mirror = try XCTUnwrap(overrides[D.key])
        XCTAssertEqual(mirror.positionMs, D.belowThreshold,
                       "hint for the active key never overwrites the local playhead")
        XCTAssertNotEqual(mirror.positionMs, 900_000)
        XCTAssertEqual(mirror.serverViewOffsetMs, 900_000, "the server cache is refreshed")

        // The tracker's playhead is equally untouched: a pause reports the local position.
        await engine.handle(.paused(timeMs: D.belowThreshold), sessionID: D.sessionID, now: 1002)
        await engine.step(now: 1002)
        let timeline = await transport.timelineCalls()
        XCTAssertEqual(timeline.last?.report?.state, "paused")
        XCTAssertEqual(timeline.last?.report?.timeMs, D.belowThreshold)
    }

    func testHintRequestsHubInvalidation() async throws {
        // Pure state flag.
        var state = RemoteMonitorState(pollInterval: 10, debounceInterval: 0.5)
        XCTAssertFalse(state.takeHubInvalidation())
        state.noteHint(RemoteHint.hint(for: D.key, at: 1), now: 1)
        XCTAssertTrue(state.hubInvalidationPending)
        XCTAssertTrue(state.takeHubInvalidation())
        XCTAssertFalse(state.takeHubInvalidation(), "consumed once")

        // Engine: processing a hint batch requests hub invalidation for the hinted keys.
        let store = SyncInMemoryStore()
        let transport = ScriptedTransport()
        let engine = makeEngine(store: store, transport: transport)
        await engine.activateScope(D.scope, now: 1000)
        let empty = await engine.consumeHubInvalidation()
        XCTAssertTrue(empty.isEmpty)

        await engine.handleRemoteHint(RemoteHint(ratingKeys: [D.key, "20082"], receivedAt: 1001), now: 1001)
        await engine.step(now: 1001.2) // still debouncing
        let beforeDue = await engine.consumeHubInvalidation()
        XCTAssertTrue(beforeDue.isEmpty)

        await engine.step(now: 1001.5) // hint batch processed
        let invalidated = await engine.consumeHubInvalidation()
        XCTAssertEqual(invalidated, [D.key, "20082"])
        let again = await engine.consumeHubInvalidation()
        XCTAssertTrue(again.isEmpty)
    }
}
