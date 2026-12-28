import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Step 1: tracker snapshot/restore, command identity, unscrobble
/// command shape, and external view-count reconciliation.
final class PlaybackSyncTrackerSnapshotTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")
    private let duration = 2_573_627 // The Crossing S2E18 (ep 1142), ms
    private let episodeKey = "1142"
    private let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func makeTracker(startTimeMs: Int, viewCountAtStart: Int? = nil,
                             policy: WatchPolicy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3),
                             markers: [PlaybackMarker] = [],
                             heartbeatInterval: TimeInterval = 10,
                             now: TimeInterval = 1000) -> PlaybackSyncTracker {
        PlaybackSyncTracker(scope: scope, sessionID: sessionID, ratingKey: episodeKey,
                            durationMs: duration, startTimeMs: startTimeMs,
                            viewCountAtStart: viewCountAtStart, policy: policy, markers: markers,
                            heartbeatInterval: heartbeatInterval, now: now)
    }

    private func jsonRoundTrip(_ snapshot: PlaybackSyncTracker.Snapshot) throws -> PlaybackSyncTracker.Snapshot {
        let data = try JSONEncoder().encode(snapshot)
        return try JSONDecoder().decode(PlaybackSyncTracker.Snapshot.self, from: data)
    }

    /// Snapshot → JSON → snapshot → restored tracker (the real persistence path).
    private func restored(_ tracker: PlaybackSyncTracker) throws -> PlaybackSyncTracker {
        let snapshot = try jsonRoundTrip(tracker.snapshot())
        return try XCTUnwrap(PlaybackSyncTracker(restoring: snapshot))
    }

    // MARK: - Round trip

    func testSnapshotRoundTripsAllPrivateState() throws {
        let marker = PlaybackMarker(id: 3, kind: .credits, startMs: 2_500_000, endMs: 2_573_613, final: true)
        let policy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3)
        var tracker = makeTracker(startTimeMs: 100_000, viewCountAtStart: 2, policy: policy,
                                  markers: [marker], heartbeatInterval: 7)
        let started = tracker.handle(.started, now: 1000)
        XCTAssertEqual(started.count, 1)
        _ = tracker.acknowledge(commandID: started[0].id, ack: .progress(viewCount: 2, viewOffset: 100_000), now: 1000)
        // A paused report stays pending (not acked): pending map + playhead + mode.
        let paused = tracker.handle(.paused(timeMs: 250_000), now: 1003)
        XCTAssertEqual(paused.count, 1)

        let snapshot = tracker.snapshot()
        XCTAssertEqual(snapshot.version, 1)
        let decoded = try jsonRoundTrip(snapshot)
        XCTAssertEqual(decoded, snapshot, "snapshot must survive JSON encoding unchanged")

        let restoredTracker = try XCTUnwrap(PlaybackSyncTracker(restoring: decoded))
        XCTAssertEqual(restoredTracker.snapshot(), snapshot, "restored state must equal the persisted state")

        // Public accessors match the pre-snapshot tracker.
        XCTAssertEqual(restoredTracker.scope, scope)
        XCTAssertEqual(restoredTracker.sessionID, sessionID)
        XCTAssertEqual(restoredTracker.ratingKey, episodeKey)
        XCTAssertEqual(restoredTracker.durationMs, duration)
        XCTAssertEqual(restoredTracker.policy, policy)
        XCTAssertEqual(restoredTracker.markers, [marker])
        XCTAssertEqual(restoredTracker.heartbeatInterval, 7)
        XCTAssertEqual(restoredTracker.baselineViewCount, 2)
        XCTAssertEqual(restoredTracker.playheadMs, 250_000)
        XCTAssertEqual(restoredTracker.currentMode, "paused")
        XCTAssertEqual(restoredTracker.pendingReportIDs, tracker.pendingReportIDs)
        XCTAssertEqual(restoredTracker.pendingReportIDs, [paused[0].id])
        XCTAssertEqual(restoredTracker.hasSentFirstReport, tracker.hasSentFirstReport)
        XCTAssertEqual(restoredTracker.isCompletionHandled, tracker.isCompletionHandled)
        XCTAssertEqual(restoredTracker.hasSentScrobble, tracker.hasSentScrobble)
        XCTAssertNil(restoredTracker.awaitingRefetchReason)
        XCTAssertFalse(restoredTracker.isConfirmationInFlight)

        // Behavioural equality: feeding both copies the same follow-up
        // sequence produces identical commands (same ids, same fields).
        var original = tracker
        var copy = restoredTracker
        let ack = TimelineAck.progress(viewCount: 2, viewOffset: 250_000)
        XCTAssertEqual(copy.acknowledge(commandID: paused[0].id, ack: ack, now: 1004),
                       original.acknowledge(commandID: paused[0].id, ack: ack, now: 1004))

        let resumedOriginal = original.handle(.resumed(timeMs: 260_000), now: 1005)
        let resumedCopy = copy.handle(.resumed(timeMs: 260_000), now: 1005)
        XCTAssertEqual(resumedCopy, resumedOriginal)
        XCTAssertEqual(resumedCopy.count, 1)

        // Heartbeat cadence (7 s) resumes from the snapshot's lastEmittedAt.
        XCTAssertEqual(copy.handle(.tick(timeMs: 265_000), now: 1011),
                       original.handle(.tick(timeMs: 265_000), now: 1011))
        let notDueCopy = copy.handle(.tick(timeMs: 270_000), now: 1011.9)
        let notDueOriginal = original.handle(.tick(timeMs: 270_000), now: 1011.9)
        XCTAssertEqual(notDueCopy, notDueOriginal)
        XCTAssertEqual(notDueCopy, [], "not due until 7 s after the last report")
        let heartbeatOriginal = original.handle(.tick(timeMs: 275_000), now: 1012)
        let heartbeatCopy = copy.handle(.tick(timeMs: 275_000), now: 1012)
        XCTAssertEqual(heartbeatCopy, heartbeatOriginal)
        XCTAssertEqual(heartbeatCopy.count, 1)
        XCTAssertEqual(heartbeatCopy[0].timelineReport?.timeMs, 275_000)

        XCTAssertEqual(copy.handle(.stopped(timeMs: 300_000), now: 1013),
                       original.handle(.stopped(timeMs: 300_000), now: 1013))
        XCTAssertEqual(copy.snapshot(), original.snapshot(), "both copies stay in lockstep")
    }

    func testSnapshotVersionMismatchIsRejected() throws {
        var tracker = makeTracker(startTimeMs: 100_000)
        _ = tracker.handle(.started, now: 1000)
        var snapshot = tracker.snapshot()
        XCTAssertEqual(snapshot.version, 1)
        XCTAssertNotNil(PlaybackSyncTracker(restoring: snapshot))

        snapshot.version = 2
        XCTAssertNil(PlaybackSyncTracker(restoring: snapshot), "unknown newer version must be rejected")
        snapshot.version = 0
        XCTAssertNil(PlaybackSyncTracker(restoring: snapshot))
        snapshot.version = -1
        XCTAssertNil(PlaybackSyncTracker(restoring: snapshot))
    }

    // MARK: - Continuation

    func testSnapshotRestoreContinuesAwaitingRefetchWithoutReemitting() throws {
        var tracker = makeTracker(startTimeMs: 2_500_000) // 97.1 %
        let first = tracker.handle(.started, now: 1000)[0]
        let refetch = tracker.acknowledge(commandID: first.id, ack: .ignore)
        XCTAssertEqual(refetch.map(\.kind), [.refetch])

        var copy = try restored(tracker)
        XCTAssertEqual(copy.awaitingRefetchReason, .afterIgnore)
        XCTAssertFalse(copy.isCompletionHandled)

        // Heartbeats while the confirmation is pending must not re-emit a
        // threshold report (it could auto-complete on top of the scrobble).
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_520_000), now: 1010), [])
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_540_000), now: 1020), [])

        // The confirmation resolves exactly as it would have before the snapshot:
        // count unchanged → one explicit scrobble, then silence.
        let scrobble = copy.refetchResult(viewCount: 0)
        XCTAssertEqual(scrobble.map(\.kind), [.scrobble])
        XCTAssertEqual(scrobble[0].sessionID, sessionID)
        XCTAssertTrue(copy.isCompletionHandled)
        XCTAssertTrue(copy.hasSentScrobble)
        XCTAssertNil(copy.awaitingRefetchReason)
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_560_000), now: 1030), [])
    }

    func testSnapshotRestorePreservesCompletionHandledAndScrobbleSent() throws {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)
        XCTAssertEqual(tracker.refetchResult(viewCount: 0).map(\.kind), [.scrobble])
        tracker.scrobbleDelivered()
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertTrue(tracker.hasSentScrobble)

        var copy = try restored(tracker)
        XCTAssertTrue(copy.isCompletionHandled)
        XCTAssertTrue(copy.hasSentScrobble)
        XCTAssertTrue(copy.snapshot().completionHandled)
        XCTAssertTrue(copy.snapshot().scrobbleSent)
        XCTAssertTrue(copy.hasSentFirstReport)

        // A completed session never emits another report or completion command.
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_560_000), now: 1050), [])
        XCTAssertEqual(copy.handle(.ended(timeMs: duration), now: 1060), [])
        XCTAssertEqual(copy.handle(.stopped(timeMs: 2_560_000), now: 1061), [])
        XCTAssertEqual(copy.handle(.seeked(timeMs: 2_400_000), now: 1062), [])
        XCTAssertEqual(copy.refetchResult(viewCount: 1), [])
        XCTAssertEqual(copy.refetchResult(viewCount: 0), [])
        XCTAssertEqual(copy.noteExternalViewCount(2), [])
        XCTAssertTrue(copy.isCompletionHandled)
        XCTAssertEqual(copy.baselineViewCount, 2)
    }

    func testSnapshotRestorePreservesScrobbleFailureConfirmationInFlight() throws {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)
        _ = tracker.refetchResult(viewCount: 0) // scrobble emitted
        let recovery = tracker.scrobbleDeliveryFailed(now: 1001)
        XCTAssertEqual(recovery.map(\.kind), [.refetch])
        XCTAssertTrue(tracker.isConfirmationInFlight)

        var copy = try restored(tracker)
        XCTAssertTrue(copy.isConfirmationInFlight)
        XCTAssertEqual(copy.awaitingRefetchReason, .afterScrobbleFailure)
        XCTAssertFalse(copy.isCompletionHandled)
        XCTAssertFalse(copy.hasSentScrobble)
        XCTAssertEqual(copy.snapshot().lastConfirmationAt, 1001)

        // A failed confirmation keeps the M4 slot (never re-opens the
        // completion window) and the heartbeat pace re-issues one refetch.
        copy.refetchFailed()
        XCTAssertFalse(copy.isConfirmationInFlight)
        XCTAssertEqual(copy.awaitingRefetchReason, .afterScrobbleFailure)
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_520_000), now: 1005), [],
                       "before the heartbeat pace: nothing")
        let retry = copy.handle(.tick(timeMs: 2_530_000), now: 1011)
        XCTAssertEqual(retry.map(\.kind), [.refetch])
        XCTAssertTrue(copy.isConfirmationInFlight)

        // The restored confirmation still resolves confirm-first: the lost
        // scrobble had applied → handled, no scrobble on top.
        XCTAssertEqual(copy.refetchResult(viewCount: 1), [])
        XCTAssertTrue(copy.isCompletionHandled)
        XCTAssertFalse(copy.hasSentScrobble)
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_560_000), now: 1040), [])
    }

    func testRestoredTrackerSuppressesThresholdReportUntilConfirmation() throws {
        var tracker = makeTracker(startTimeMs: 2_500_000) // 97.1 %
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)

        var copy = try restored(tracker)
        XCTAssertEqual(copy.awaitingRefetchReason, .afterIgnore)
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_520_000), now: 1010), [],
                       "no threshold report while the confirmation is pending")

        // Position-only reports below the threshold still flow.
        let below = copy.handle(.seeked(timeMs: 100_000), now: 1011)
        XCTAssertEqual(below.count, 1)
        XCTAssertFalse(below[0].mayComplete)
        XCTAssertEqual(below[0].timelineReport?.state, "playing")

        // Back past the threshold while still unconfirmed: still suppressed.
        XCTAssertEqual(copy.handle(.tick(timeMs: 2_540_000), now: 1021), [])

        // Resolving the refetch releases the completion path exactly once.
        let scrobble = copy.refetchResult(viewCount: 0)
        XCTAssertEqual(scrobble.map(\.kind), [.scrobble])
        XCTAssertTrue(copy.isCompletionHandled)
    }

    func testRestoredFrozenTrackerEmitsNothing() throws {
        var tracker = makeTracker(startTimeMs: 100_000)
        let first = tracker.handle(.started, now: 1000)[0]
        tracker.scopeChanged()
        let snapshot = tracker.snapshot()
        XCTAssertTrue(snapshot.frozen)

        var copy = try XCTUnwrap(PlaybackSyncTracker(restoring: try jsonRoundTrip(snapshot)))
        XCTAssertTrue(copy.snapshot().frozen)
        XCTAssertEqual(copy.handle(.started, now: 1001), [])
        XCTAssertEqual(copy.handle(.progress(timeMs: 200_000), now: 1010), [])
        XCTAssertEqual(copy.handle(.paused(timeMs: 200_000), now: 1011), [])
        XCTAssertEqual(copy.handle(.stopped(timeMs: 200_000), now: 1012), [])
        XCTAssertEqual(copy.acknowledge(commandID: first.id, ack: .complete(viewCount: 1)), [])
        XCTAssertEqual(copy.refetchResult(viewCount: 0), [])
        XCTAssertEqual(copy.scrobbleDeliveryFailed(now: 1013), [])
        XCTAssertEqual(copy.noteExternalViewCount(5), [])
        copy.refetchFailed()
        XCTAssertEqual(copy.snapshot(), snapshot, "a frozen tracker never mutates")
    }

    func testRestoredTrackerKeepsNextCommandIDMonotonic() throws {
        var tracker = makeTracker(startTimeMs: 100_000)
        let first = tracker.handle(.started, now: 1000)[0]
        XCTAssertEqual(first.id, 1)
        _ = tracker.acknowledge(commandID: first.id, ack: .progress(viewCount: 0, viewOffset: 100_000))
        let paused = tracker.handle(.paused(timeMs: 120_000), now: 1001)[0]
        XCTAssertEqual(paused.id, 2)

        var copy = try restored(tracker)
        XCTAssertTrue(copy.pendingReportIDs.contains(paused.id),
                      "the unacknowledged report survives the snapshot")
        let resumed = copy.handle(.resumed(timeMs: 120_000), now: 1002)[0]
        XCTAssertEqual(resumed.id, paused.id + 1)
        XCTAssertEqual(resumed.sessionID, sessionID)
        XCTAssertEqual(resumed.scope, scope)
        let seeked = copy.handle(.seeked(timeMs: 130_000), now: 1003)[0]
        XCTAssertEqual(seeked.id, resumed.id + 1)
        XCTAssertGreaterThan(seeked.id, paused.id)

        // Acking the restored pending report by its original command id still works.
        XCTAssertEqual(copy.acknowledge(commandID: paused.id,
                                        ack: .progress(viewCount: 0, viewOffset: 120_000)), [])
        XCTAssertFalse(copy.pendingReportIDs.contains(paused.id))
    }

    // MARK: - External view count

    func testNoteExternalViewCountMarksCompletionWhenBumped() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)
        XCTAssertEqual(tracker.awaitingRefetchReason, .afterIgnore)
        XCTAssertFalse(tracker.isCompletionHandled)

        let commands = tracker.noteExternalViewCount(1)
        XCTAssertEqual(commands, [], "reconciliation never queues a command")
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertEqual(tracker.baselineViewCount, 1)
        XCTAssertNil(tracker.awaitingRefetchReason)

        // The already-watched session never emits a completion-shaped report.
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_540_000), now: 1030), [])
        XCTAssertEqual(tracker.handle(.ended(timeMs: duration), now: 1031), [])
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertFalse(tracker.hasSentScrobble)
    }

    func testNoteExternalViewCountNoopWhenUnchangedOrLower() {
        var tracker = makeTracker(startTimeMs: 2_500_000, viewCountAtStart: 1)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)
        let before = tracker.snapshot()

        XCTAssertEqual(tracker.noteExternalViewCount(1), [], "unchanged count is a no-op")
        XCTAssertEqual(tracker.snapshot(), before)
        XCTAssertEqual(tracker.noteExternalViewCount(0), [], "lower count is a no-op")
        XCTAssertEqual(tracker.snapshot(), before)
        XCTAssertEqual(tracker.awaitingRefetchReason, .afterIgnore,
                       "the pending confirmation is untouched by a no-op")
        XCTAssertFalse(tracker.isCompletionHandled)
    }

    func testNoteExternalViewCountClearsAwaitingConfirmation() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore)
        _ = tracker.refetchResult(viewCount: 0) // scrobble emitted
        _ = tracker.scrobbleDeliveryFailed(now: 1001)
        XCTAssertTrue(tracker.isConfirmationInFlight)
        XCTAssertEqual(tracker.awaitingRefetchReason, .afterScrobbleFailure)

        XCTAssertEqual(tracker.noteExternalViewCount(1), [])
        XCTAssertFalse(tracker.isConfirmationInFlight)
        XCTAssertNil(tracker.awaitingRefetchReason)
        XCTAssertTrue(tracker.isCompletionHandled)
        XCTAssertEqual(tracker.baselineViewCount, 1)

        // The stale confirmation can no longer scrobble or re-arm the slot.
        XCTAssertEqual(tracker.refetchResult(viewCount: 1), [])
        XCTAssertFalse(tracker.hasSentScrobble)
        XCTAssertEqual(tracker.handle(.tick(timeMs: 2_540_000), now: 1030), [])
    }

    // MARK: - Command identity / unscrobble

    func testUnscrobbleCommandRoundTrips() throws {
        let command = SyncCommand(id: 7, ratingKey: "1142", scope: scope, kind: .unscrobble,
                                  sessionID: sessionID, explicit: true)
        let data = try JSONEncoder().encode(command)
        let decoded = try JSONDecoder().decode(SyncCommand.self, from: data)
        XCTAssertEqual(decoded, command)
        XCTAssertEqual(decoded.kind, SyncCommand.Kind.unscrobble)
        XCTAssertTrue(decoded.explicit)
        XCTAssertEqual(decoded.sessionID, sessionID)
        XCTAssertNil(decoded.timelineReport)
    }

    func testTrackerStampsSessionIDAndNeverEmitsUnscrobble() {
        var tracker = makeTracker(startTimeMs: 2_500_000)
        var emitted = tracker.handle(.started, now: 1000)
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted[0].sessionID, sessionID)
        XCTAssertFalse(emitted[0].explicit)
        emitted += tracker.acknowledge(commandID: emitted[0].id, ack: .ignore)
        emitted += tracker.refetchResult(viewCount: 0)
        emitted += tracker.scrobbleDeliveryFailed(now: 1001)
        emitted += tracker.refetchResult(viewCount: 1)
        emitted += tracker.handle(.stopped(timeMs: 2_560_000), now: 1030)
        XCTAssertFalse(emitted.isEmpty)
        XCTAssertTrue(emitted.allSatisfy { $0.sessionID == sessionID })
        XCTAssertTrue(emitted.allSatisfy { !$0.explicit })
        XCTAssertFalse(emitted.contains { $0.kind == .unscrobble })
    }

    func testCommandDecodingToleratesMissingIdentityFields() throws {
        let json = #"{"id":3,"ratingKey":"1142","scope":{"serverID":"s","userID":"u"},"kind":{"refetch":{}},"mayComplete":false}"#
        let decoded = try JSONDecoder().decode(SyncCommand.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, 3)
        XCTAssertEqual(decoded.kind, .refetch)
        XCTAssertFalse(decoded.explicit)
        XCTAssertFalse(decoded.mayComplete)
    }
}
