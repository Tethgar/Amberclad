import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

final class PlaybackSyncTrackerTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")
    private let duration = 2_573_627 // The Crossing S2E18 (ep 1142), ms
    private let episodeKey = "1142"

    private func makeTracker(startTimeMs: Int, viewCountAtStart: Int? = nil,
                             policy: WatchPolicy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3),
                             markers: [PlaybackMarker] = [],
                             now: TimeInterval = 1000) -> PlaybackSyncTracker {
        PlaybackSyncTracker(scope: scope, ratingKey: episodeKey, durationMs: duration,
                            startTimeMs: startTimeMs, viewCountAtStart: viewCountAtStart,
                            policy: policy, markers: markers, now: now)
    }

    private func timelineCommands(_ commands: [SyncCommand]) -> [SyncCommand] {
        commands.filter { if case .timeline = $0.kind { return true }; return false }
    }

    private func report(_ command: SyncCommand) -> TimelineReport {
        command.timelineReport!
    }

    // MARK: - First-report rules

    func testFirstReportPastThresholdIsIgnoredThenScrobbleAfterRefetch() {
        var tracker = makeTracker(startTimeMs: 2_500_000) // 97.1 %
        let first = tracker.handle(.started, now: 1000)
        XCTAssertEqual(first.count, 1)
        let command = first[0]
        XCTAssertEqual(report(command).state, "playing", "first report is always playing")
        XCTAssertEqual(report(command).timeMs, 2_500_000)
        XCTAssertTrue(command.mayComplete)
        XCTAssertTrue(command.scope == scope)
        XCTAssertEqual(report(command).key, "/library/metadata/1142")
        XCTAssertNil(report(command).playQueueItemID)

        // Server ignores a session's first report past the threshold.
        let afterIgnore = tracker.acknowledge(commandID: command.id, ack: .ignore)
        XCTAssertEqual(afterIgnore.count, 1)
        XCTAssertEqual(afterIgnore[0].kind, .refetch)
        XCTAssertEqual(afterIgnore[0].ratingKey, "1142")
        XCTAssertTrue(afterIgnore[0].scope == scope)

        // Refetch confirms no viewCount bump → one explicit scrobble.
        let afterRefetch = tracker.refetchResult(viewCount: 0)
        XCTAssertEqual(afterRefetch.count, 1)
        XCTAssertEqual(afterRefetch[0].kind, .scrobble)
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertTrue(tracker.hasSentScrobble)

        // Idempotent: no duplicate completion commands.
        XCTAssertEqual(tracker.refetchResult(viewCount: 0), [])
        XCTAssertEqual(tracker.acknowledge(commandID: command.id, ack: .ignore), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_550_000), now: 1030), [])
    }

    func testReconcilePendingCommandMovesPendingReportIdentity() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        let replacementID = first.id + 100
        tracker.reconcilePendingCommand(from: first.id, to: replacementID)
        XCTAssertEqual(tracker.pendingReportIDs, [replacementID],
                       "the coalescer's replacement command ID owns the pending report")
        XCTAssertEqual(tracker.acknowledge(commandID: first.id, ack: .ignore), [],
                       "the superseded ID cannot acknowledge the report twice")
        let refetch = tracker.acknowledge(commandID: replacementID, ack: .ignore)
        XCTAssertEqual(refetch.map(\.kind), [.refetch])
        XCTAssertTrue(tracker.pendingReportIDs.isEmpty)
    }

    func testIgnoreFallbackDoesNotScrobbleWhenRefetchCountAlreadyBumped() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        let refetch = tracker.acknowledge(commandID: first.id, ack: .ignore)
        XCTAssertEqual(refetch.map(\.kind), [.refetch])
        let afterBump = tracker.refetchResult(viewCount: 1)
        XCTAssertEqual(afterBump, [], "another path already completed — never double count")
        XCTAssertFalse(tracker.hasSentScrobble)
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertEqual(tracker.handle(.ended(timeMs: duration), now: 1005), [])
    }

    func testEstablishedProgressBelowThresholdEmitsNoCompletionWork() {
        var tracker = makeTracker(startTimeMs: 257_362) // 10 %
        let first = tracker.handle(.started, now: 1000)
        XCTAssertEqual(first.count, 1)
        XCTAssertFalse(first[0].mayComplete, "10 % is not completion-shaped")
        XCTAssertEqual(report(first[0]).state, "playing")
        let ack = tracker.acknowledge(commandID: first[0].id,
                                      ack: .progress(viewCount: 0, viewOffset: 257_362))
        XCTAssertEqual(ack, [])
        XCTAssertFalse(tracker.isCompletionHandled)
        XCTAssertFalse(tracker.hasSentScrobble)
    }

    // MARK: - Threshold crossing on an established session

    func testThresholdCrossingCompleteAckRefetchesAndNeverScrobbles() {
        var tracker = makeTracker(startTimeMs: 257_362)
        let first = tracker.handle(.started, now: 1000)[0]
        XCTAssertEqual(tracker.acknowledge(commandID: first.id,
                                           ack: .progress(viewCount: 0, viewOffset: 257_362)), [])

        let crossing = tracker.handle(.tick(timeMs: 2_450_000), now: 1010)
        XCTAssertEqual(crossing.count, 1)
        XCTAssertTrue(crossing[0].mayComplete, "95.2 % is past the 95 % threshold")
        XCTAssertEqual(report(crossing[0]).state, "playing")
        XCTAssertEqual(report(crossing[0]).timeMs, 2_450_000)

        let ackComplete = tracker.acknowledge(commandID: crossing[0].id, ack: .complete(viewCount: 1))
        XCTAssertEqual(ackComplete.map(\.kind), [.refetch], "complete ack → confirm by refetch, never scrobble")
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertFalse(tracker.hasSentScrobble)
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_500_000), now: 1030), [],
                       "no further reports after completion")
        XCTAssertEqual(tracker.handle(.ended(timeMs: duration), now: 1040), [])
    }

    func testThresholdCrossingProgressAckRefetchesAndScrobblesOnlyIfUnchanged() {
        var tracker = makeTracker(startTimeMs: 257_362)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 257_362))
        let crossing = tracker.handle(.tick(timeMs: 2_450_000), now: 1010)[0]
        let refetch = tracker.acknowledge(commandID: crossing.id,
                                          ack: .progress(viewCount: 0, viewOffset: 2_450_000))
        XCTAssertEqual(refetch.map(\.kind), [.refetch])
        XCTAssertFalse(tracker.isCompletionHandled)

        let scrobble = tracker.refetchResult(viewCount: 0)
        XCTAssertEqual(scrobble.map(\.kind), [.scrobble])
        XCTAssertTrue(tracker.hasSentScrobble)
        XCTAssertTrue(tracker.isCompletionHandled)
    }

    func testThresholdCrossingProgressAckRefetchBumpedDoesNotScrobble() {
        var tracker = makeTracker(startTimeMs: 257_362)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 257_362))
        let crossing = tracker.handle(.tick(timeMs: 2_450_000), now: 1010)[0]
        _ = tracker.acknowledge(commandID: crossing.id, ack: .progress(viewCount: 0, viewOffset: 2_450_000))
        XCTAssertEqual(tracker.refetchResult(viewCount: 2), [], "count moved → already complete, no scrobble")
        XCTAssertFalse(tracker.hasSentScrobble)
        XCTAssertTrue(tracker.isCompletionHandled)
    }

    // MARK: - Cadence

    func testHeartbeatEveryTenSecondsWhilePlaying() {
        var tracker = makeTracker(startTimeMs: 0, now: 1000)
        XCTAssertEqual(tracker.handle(.started, now: 1000), [], "never report at time 0")
        // First nonzero progress establishes the session immediately (lastSent is 10 s old by construction).
        let first = tracker.handle(.progress(timeMs: 500), now: 1000.5)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(report(first[0]).timeMs, 500)
        XCTAssertEqual(report(first[0]).state, "playing")
        XCTAssertFalse(first[0].mayComplete)
        XCTAssertEqual(tracker.handle(.progress(timeMs: 1_000), now: 1001), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 5_000), now: 1005), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 9_500), now: 1009.9), [])
        let second = tracker.handle(.tick(timeMs: 10_000), now: 1010.5)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(report(second[0]).timeMs, 10_000)
        XCTAssertEqual(tracker.handle(.tick(timeMs: 15_000), now: 1015), [])
        let third = tracker.handle(.tick(timeMs: 20_000), now: 1020.5)
        XCTAssertEqual(third.count, 1)
        XCTAssertEqual(report(third[0]).timeMs, 20_000)
    }

    func testNeverSendsTimeZeroReports() {
        var tracker = makeTracker(startTimeMs: 0, now: 1000)
        XCTAssertEqual(tracker.handle(.started, now: 1000), [])
        XCTAssertEqual(tracker.handle(.progress(timeMs: 0), now: 1001), [])
        XCTAssertEqual(tracker.handle(.paused(timeMs: 0), now: 1002), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 0), now: 1020), [])
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 0), now: 1021), [])
    }

    func testPauseResumeSeekAreImmediate() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 100_000))

        let paused = tracker.handle(.paused(timeMs: 120_000), now: 1001)
        XCTAssertEqual(paused.count, 1)
        XCTAssertEqual(report(paused[0]).state, "paused")
        XCTAssertEqual(report(paused[0]).timeMs, 120_000)
        _ = tracker.acknowledge(commandID: paused[0].id, ack: .progress(viewCount: 0, viewOffset: 120_000))

        let resumed = tracker.handle(.resumed(timeMs: 120_000), now: 1002)
        XCTAssertEqual(resumed.count, 1)
        XCTAssertEqual(report(resumed[0]).state, "playing")
        _ = tracker.acknowledge(commandID: resumed[0].id, ack: .progress(viewCount: 0, viewOffset: 120_000))

        let seeked = tracker.handle(.seeked(timeMs: 300_000), now: 1002.5)
        XCTAssertEqual(seeked.count, 1)
        XCTAssertEqual(report(seeked[0]).state, "playing")
        XCTAssertEqual(report(seeked[0]).timeMs, 300_000)
        XCTAssertTrue(seeked[0].scope == scope)
    }

    func testNoReportsDuringBufferingOrRecovery() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 100_000))
        XCTAssertEqual(tracker.handle(.buffering(true, timeMs: 100_500), now: 1001), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 101_000), now: 1020), [],
                       "no heartbeat while buffering")
        XCTAssertEqual(tracker.handle(.progress(timeMs: 101_000), now: 1021), [])
        XCTAssertEqual(tracker.handle(.buffering(false, timeMs: 101_000), now: 1022), [])
        XCTAssertEqual(tracker.currentMode, "playing")
        let resumed = tracker.handle(.tick(timeMs: 101_500), now: 1031)
        XCTAssertEqual(resumed.count, 1)
        XCTAssertEqual(report(resumed[0]).state, "playing")
    }

    // MARK: - End / stop

    func testEndedPastThresholdSendsFinalPlayingReport() {
        var tracker = makeTracker(startTimeMs: 257_362, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 257_362))

        let ended = tracker.handle(.ended(timeMs: 2_500_000), now: 1002)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(report(ended[0]).state, "playing", "ensure completion via a final playing report")
        XCTAssertEqual(report(ended[0]).timeMs, 2_500_000)
        XCTAssertTrue(ended[0].mayComplete)
        XCTAssertEqual(tracker.currentMode, "ended")

        let confirm = tracker.acknowledge(commandID: ended[0].id, ack: .complete(viewCount: 1))
        XCTAssertEqual(confirm.map(\.kind), [.refetch])
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertFalse(tracker.hasSentScrobble)
    }

    func testEndedBelowThresholdSendsStopped() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 100_000))
        let ended = tracker.handle(.ended(timeMs: 200_000), now: 1002)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(report(ended[0]).state, "stopped")
        XCTAssertEqual(report(ended[0]).timeMs, 200_000)
    }

    func testStoppedMidItemSendsFinalStoppedReport() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 100_000))
        let stopped = tracker.handle(.stopped(timeMs: 1_000_000), now: 1002)
        XCTAssertEqual(stopped.count, 1)
        XCTAssertEqual(report(stopped[0]).state, "stopped")
        XCTAssertEqual(report(stopped[0]).timeMs, 1_000_000)
        XCTAssertEqual(report(stopped[0]).durationMs, duration)
        XCTAssertEqual(report(stopped[0]).continuing, true)
        XCTAssertEqual(tracker.currentMode, "stopped")
        XCTAssertEqual(tracker.handle(.progress(timeMs: 1_100_000), now: 1003), [])
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 1_100_000), now: 1004), [], "one final stopped")
    }

    func testStoppedBeforeFirstReportIsSuppressed() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        // No started report yet: the first emitted report must be playing, so
        // an immediate Back does not send a stopped-shaped first report.
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 100_000), now: 1000), [])
    }

    // MARK: - Scope / durability

    func testScopeChangeFreezesTrackerAndDropsCommands() {
        var tracker = makeTracker(startTimeMs: 100_000, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        XCTAssertTrue(first.scope == scope)
        tracker.scopeChanged()
        XCTAssertEqual(tracker.handle(.progress(timeMs: 200_000), now: 1005), [])
        XCTAssertEqual(tracker.handle(.paused(timeMs: 200_000), now: 1006), [])
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 200_000), now: 1007), [])
        XCTAssertEqual(tracker.acknowledge(commandID: first.id, ack: .complete(viewCount: 1)), [])
        XCTAssertEqual(tracker.refetchResult(viewCount: 0), [])
    }

    func testCommandsRoundTripAsPlainData() throws {
        var tracker = makeTracker(startTimeMs: 257_362)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 257_362))
        let crossing = tracker.handle(.tick(timeMs: 2_450_000), now: 1010)[0]
        let refetch = tracker.acknowledge(commandID: crossing.id, ack: .complete(viewCount: 1))
        XCTAssertEqual(refetch.map(\.kind), [.refetch])
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        let commands = [first, crossing] + refetch
        let data = try JSONEncoder().encode(commands)
        let decoded = try JSONDecoder().decode([SyncCommand].self, from: data)
        XCTAssertEqual(decoded, commands)
        XCTAssertEqual(decoded[0].timelineReport?.state, "playing")
        XCTAssertEqual(decoded[1].mayComplete, true)
        XCTAssertEqual(decoded[2].kind, .refetch)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"state\":\"playing\""))
        XCTAssertTrue(json.contains("\"ratingKey\":\"1142\""))
        XCTAssertTrue(json.contains("\"serverID\":\"server-1\""))
    }

    // MARK: - WatchPolicy

    func testWatchPolicyThresholdAndCredits() {
        let policy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3)
        XCTAssertFalse(policy.isPastThreshold(timeMs: 2_444_000, durationMs: duration)) // 94.96 %
        XCTAssertFalse(policy.isPastThreshold(timeMs: 2_444_945, durationMs: duration)) // one ms under 95 %
        XCTAssertTrue(policy.isPastThreshold(timeMs: 2_444_946, durationMs: duration))   // 95.0 %
        XCTAssertTrue(policy.isPastThreshold(timeMs: 2_500_000, durationMs: duration))
        XCTAssertFalse(policy.isPastThreshold(timeMs: 0, durationMs: duration))
        XCTAssertFalse(policy.isPastThreshold(timeMs: 2_500_000, durationMs: 0))

        let credits = PlaybackMarker(kind: .credits, startMs: 2_518_251, endMs: 2_573_613, final: true)
        let creditsPolicy = WatchPolicy(thresholdPercent: 99, playedAtBehaviour: 3)
        XCTAssertFalse(creditsPolicy.isPastThreshold(timeMs: 2_520_000, durationMs: duration))
        XCTAssertTrue(creditsPolicy.isPastThreshold(timeMs: 2_520_000, durationMs: duration, markers: [credits]))
        let neverPolicy = WatchPolicy(thresholdPercent: 99, playedAtBehaviour: 1)
        XCTAssertFalse(neverPolicy.isPastThreshold(timeMs: 2_520_000, durationMs: duration, markers: [credits]))

        let prefs = PlexServerPrefs(playedThresholdPercent: 95, playedAtBehaviour: 3, onDeckWindow: 16)
        let fromPrefs = WatchPolicy(prefs: prefs)
        XCTAssertEqual(fromPrefs.thresholdPercent, 95)
        XCTAssertEqual(fromPrefs.playedAtBehaviour, 3)
        XCTAssertEqual(WatchPolicy().thresholdPercent, 90)
        XCTAssertEqual(WatchPolicy().playedAtBehaviour, 3)
    }

    // MARK: - Verifier follow-up (2026-12-25): epoch `updated`, completion-race
    // suppression, single final report after `ended`.

    func testUpdatedFieldIsInjectedWallClockEpoch() {
        // `now` is Unix epoch seconds; every report's `updated` must equal it
        // (Plex expects the epoch, not a reference-date relative value).
        let epoch: TimeInterval = 1_798_200_000
        var tracker = makeTracker(startTimeMs: 60_000, now: epoch)
        let commands = tracker.handle(.started, now: epoch)
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(report(commands[0]).updated, Int(epoch))
    }

    func testMayCompleteSuppressedWhileRefetchConfirmationPending() {
        // Verifier interleaving: a first report past the threshold is ignored;
        // while the confirming refetch is in flight, heartbeats must NOT emit
        // another mayComplete report — it could be completed server-side while
        // the refetch/scrobble path also counts the item (duplicate).
        var tracker = makeTracker(startTimeMs: 2_500_000) // 97.1 %
        let first = tracker.handle(.started, now: 1000)
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first[0].mayComplete)
        let afterIgnore = tracker.acknowledge(commandID: first[0].id, ack: .ignore)
        XCTAssertEqual(afterIgnore.count, 1)
        XCTAssertEqual(afterIgnore[0].kind, .refetch)

        // Two heartbeat windows pass while the refetch is pending: suppressed.
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_520_000), now: 1010), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_540_000), now: 1020), [])

        // Refetch confirms no bump → exactly one scrobble, then silence.
        let afterRefetch = tracker.refetchResult(viewCount: 0)
        XCTAssertEqual(afterRefetch.count, 1)
        XCTAssertEqual(afterRefetch[0].kind, .scrobble)
        tracker.scrobbleDelivered()
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_560_000), now: 1030), [])
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 2_560_000), now: 1031), [])
    }

    func testEndedBelowThresholdThenUserExitEmitsOneStoppedReport() {
        // `ended` below the threshold sends the final `stopped` report; the
        // later user-exit stop must not emit a second one with a contradictory
        // `continuing` value.
        var tracker = makeTracker(startTimeMs: 60_000) // 2.3 % of the episode
        let started = tracker.handle(.started, now: 1000)
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(report(started[0]).state, "playing")

        let ended = tracker.handle(.ended(timeMs: 61_000), now: 1010)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(report(ended[0]).state, "stopped")
        XCTAssertEqual(report(ended[0]).continuing, false)

        // User presses Back: WatchSyncService.stop → .stopped event.
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 61_000), now: 1011), [])
        XCTAssertEqual(tracker.currentMode, "ended")
    }

    // MARK: - M3 recovery (verifier re-verification 2026-12-25): a failed
    // confirmation refetch must not strand the session's completion flow.

    func testRefetchFailureReallowsThresholdReportRetry() {
        var tracker = makeTracker(startTimeMs: 2_500_000) // 97.1 %
        let first = tracker.handle(.started, now: 1000)
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first[0].mayComplete)
        let afterIgnore = tracker.acknowledge(commandID: first[0].id, ack: .ignore)
        XCTAssertEqual(afterIgnore.count, 1)
        XCTAssertEqual(afterIgnore[0].kind, .refetch)

        // Suppressed while the confirmation is pending.
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_520_000), now: 1010), [])

        // The refetch fails (network drop at the threshold, token expiry, …):
        // the slot clears and the next heartbeat retries the report.
        tracker.refetchFailed()
        let retry = tracker.handle(.tick(timeMs: 2_540_000), now: 1030)
        XCTAssertEqual(retry.count, 1)
        XCTAssertTrue(retry[0].mayComplete)
        XCTAssertEqual(report(retry[0]).state, "playing")

        // The retried report completing server-side ends the flow cleanly —
        // no scrobble on top.
        let afterComplete = tracker.acknowledge(commandID: retry[0].id, ack: .complete(viewCount: 1))
        XCTAssertEqual(afterComplete.count, 1)
        XCTAssertEqual(afterComplete[0].kind, .refetch)
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_560_000), now: 1040), [])
        XCTAssertEqual(tracker.handle(.stopped(timeMs: 2_560_000), now: 1041), [])
    }

    func testScrobbleDeliveryFailureRefetchesBeforeAnythingElse() {
        // M4: a scrobble whose response was lost may have committed. Recovery
        // must confirm via refetch FIRST — never re-emit a completion-shaped
        // report (it could auto-complete on top of the applied scrobble).
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)
        let afterIgnore = tracker.acknowledge(commandID: first[0].id, ack: .ignore)
        XCTAssertEqual(afterIgnore[0].kind, .refetch)
        let scrobble = tracker.refetchResult(viewCount: 0)
        XCTAssertEqual(scrobble.count, 1)
        XCTAssertEqual(scrobble[0].kind, .scrobble)
        XCTAssertTrue(tracker.isCompletionHandled)

        let recovery = tracker.scrobbleDeliveryFailed(now: 1000)
        XCTAssertEqual(recovery.count, 1)
        XCTAssertEqual(recovery[0].kind, .refetch)

        // Suppressed while the confirmation is in flight; a failed refetch
        // must NOT clear this slot (clearing would re-open the M4 window).
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_520_000), now: 1010), [])
        tracker.refetchFailed()
        // M5: the failed confirmation is re-issued on the heartbeat cadence
        // — still no completion-shaped report before confirmation lands.
        let retryRefetch = tracker.handle(.tick(timeMs: 2_540_000), now: 1020)
        XCTAssertEqual(retryRefetch.count, 1)
        XCTAssertEqual(retryRefetch[0].kind, .refetch)

        // The scrobble had in fact committed: count bumped → done, never
        // scrobble on top, no further reports.
        let applied = tracker.refetchResult(viewCount: 1)
        XCTAssertEqual(applied, [])
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertFalse(tracker.hasSentScrobble)
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_560_000), now: 1040), [])
    }

    func testScrobbleDeliveryFailureWhenNotAppliedRetriesScrobble() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)
        _ = tracker.acknowledge(commandID: first[0].id, ack: .ignore)
        _ = tracker.refetchResult(viewCount: 0)
        let recovery = tracker.scrobbleDeliveryFailed(now: 1000)
        XCTAssertEqual(recovery[0].kind, .refetch)

        // Confirmed not applied → exactly one scrobble retry, completion
        // handled; the scrobbleSent guard prevents further duplicates.
        let retry = tracker.refetchResult(viewCount: 0)
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry[0].kind, .scrobble)
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertTrue(tracker.hasSentScrobble)
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_540_000), now: 1030), [])
    }

    func testAfterScrobbleFailureConfirmationRefetchIsRetried() {
        // M5: a failed confirmation refetch must not strand the session's
        // completion — the heartbeat cadence re-issues the confirmation while
        // the slot stays pending, and still no completion-shaped report is
        // emitted before the confirmation lands.
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)
        _ = tracker.acknowledge(commandID: first[0].id, ack: .ignore)
        _ = tracker.refetchResult(viewCount: 0)
        let recovery = tracker.scrobbleDeliveryFailed(now: 1001)
        XCTAssertEqual(recovery[0].kind, .refetch)

        tracker.refetchFailed()   // confirmation #1 failed; slot retained
        // Before the heartbeat pace: no retry, no report.
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_520_000), now: 1005), [])
        // At the pace: exactly one retry refetch — still no timeline report.
        let retry = tracker.handle(.tick(timeMs: 2_530_000), now: 1001 + tracker.heartbeatInterval)
        XCTAssertEqual(retry.count, 1)
        XCTAssertEqual(retry[0].kind, .refetch)

        // The retry's outcome still resolves confirm-first: a bumped count
        // means the lost scrobble had applied — completion handled, no
        // scrobble on top.
        tracker.refetchFailed()
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertFalse(tracker.hasSentScrobble)
    }
}
