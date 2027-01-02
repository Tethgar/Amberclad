import XCTest
@testable import SyncKit
@testable import PlaybackKit
@testable import PlexKit

/// Phase 4 Step 2: the Appendix C.2 coalescing table. Each test drives the
/// coalescer through sequences of commands against an accumulating row set
/// (the in-memory store assigns the same ordering semantics at commit).
final class SyncOutboxCoalescerTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")
    private let otherScope = SyncScope(serverID: "server-2", userID: "123456787")
    private let policy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3)
    private let duration = 2_573_627 // The Crossing, ms
    private let sessionA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let sessionB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    private var nextCommandID = 0

    private func timeline(_ timeMs: Int, sessionID: UUID? = nil, ratingKey: String = "1142",
                          scope: SyncScope? = nil, state: String = "playing",
                          mayComplete: Bool = false, now: TimeInterval = 1000) -> SyncCommand {
        nextCommandID += 1
        let report = TimelineReport(ratingKey: ratingKey, state: state, timeMs: timeMs,
                                    durationMs: duration, updated: Int(now), offline: false)
        return SyncCommand(id: nextCommandID, ratingKey: ratingKey, scope: scope ?? self.scope,
                           kind: .timeline(report), mayComplete: mayComplete,
                           sessionID: sessionID ?? sessionA)
    }

    private func command(_ kind: SyncCommand.Kind, ratingKey: String = "1142",
                         scope: SyncScope? = nil, id: Int? = nil,
                         explicit: Bool = true) -> SyncCommand {
        if let id {
            return SyncCommand(id: id, ratingKey: ratingKey, scope: scope ?? self.scope,
                               kind: kind, explicit: explicit)
        }
        nextCommandID += 1
        return SyncCommand(id: nextCommandID, ratingKey: ratingKey, scope: scope ?? self.scope,
                           kind: kind, explicit: explicit)
    }

    @discardableResult
    private func enqueue(_ command: SyncCommand, into rows: inout [OutboxRow], sessionID: UUID? = nil,
                         scope: SyncScope? = nil, now: TimeInterval = 1000,
                         offline: Bool = false,
                         base: ServerWatchBase? = nil) -> OutboxMutation {
        let mutation = OutboxCoalescer.enqueue(command: command, sessionID: sessionID,
                                               scope: scope ?? self.scope, policy: policy,
                                               existing: rows, now: now, offline: offline,
                                               base: base)
        rows = mutation.rows
        return mutation
    }

    // MARK: - Explicit unscrobble owns watched state (fix round M-B)

    func testPendingExplicitUnscrobbleSuppressesAutomaticThresholdTimeline() throws {
        var rows: [OutboxRow] = []
        let unscrobble = try XCTUnwrap(enqueue(command(.unscrobble), into: &rows, sessionID: nil,
                                               now: 1000).row)
        XCTAssertEqual(unscrobble.kind, .unscrobble)
        XCTAssertTrue(unscrobble.explicit)

        // The session crosses the threshold while the unscrobble is still pending.
        let crossing = try XCTUnwrap(enqueue(timeline(2_500_000, mayComplete: true, now: 1001),
                                             into: &rows, sessionID: sessionA, now: 1001).row)
        XCTAssertEqual(crossing.kind, .timeline)
        XCTAssertFalse(crossing.mayComplete,
                       "explicit unscrobble wins: the threshold timeline is downgraded to a progress report")
        XCTAssertEqual(crossing.sessionID, sessionA)
        XCTAssertGreaterThan(crossing.seq, unscrobble.seq)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.rowID == unscrobble.rowID }, unscrobble,
                       "the pending unscrobble row is untouched")

        // The same holds while the unscrobble is in flight: the queued timeline
        // stays a plain progress report (coalesced behind the explicit intent).
        rows[0].status = .sentUnconfirmed
        let inFlight = rows[0]
        let second = try XCTUnwrap(enqueue(timeline(2_510_000, mayComplete: true, now: 1002),
                                           into: &rows, sessionID: sessionA, now: 1002).row)
        XCTAssertFalse(second.mayComplete)
        XCTAssertEqual(rows.first { $0.rowID == inFlight.rowID }, inFlight)
        XCTAssertEqual(rows.count, 2)
    }

    func testAutomaticScrobbleIsNoOpWhileExplicitUnscrobblePending() throws {
        var rows: [OutboxRow] = []
        let base = ServerWatchBase(viewCount: 1, viewOffsetMs: 400_000, lastViewedAt: 900)
        let unscrobble = try XCTUnwrap(enqueue(command(.unscrobble), into: &rows, sessionID: nil,
                                               now: 1000, base: base).row)
        let before = rows

        // The tracker's confirm-first completion scrobble (explicit == false) arrives.
        let mutation = enqueue(command(.scrobble, explicit: false), into: &rows, sessionID: nil,
                               now: 1001, base: ServerWatchBase(viewCount: 0))
        XCTAssertEqual(mutation.rows, before, "automatic scrobble is folded away: no row created or changed")
        XCTAssertTrue(mutation.upserted.isEmpty)
        XCTAssertTrue(mutation.deletedRowIDs.isEmpty)
        XCTAssertNil(mutation.row, "automatic command produced no row")
        XCTAssertEqual(rows, before)
        XCTAssertEqual(rows.count, 1)

        // The explicit row keeps its kind, explicit attribution and base snapshot.
        let preserved = rows[0]
        XCTAssertEqual(preserved.rowID, unscrobble.rowID)
        XCTAssertEqual(preserved.kind, .unscrobble)
        XCTAssertTrue(preserved.explicit, "explicit attribution preserved")
        XCTAssertEqual(preserved.base, base, "explicit base snapshot not overwritten by the automatic command")
        XCTAssertEqual(preserved.status, .pending)
        XCTAssertNil(preserved.sessionID)

        // Repeating the automatic command never accumulates a queued row either.
        let again = enqueue(command(.scrobble, explicit: false), into: &rows, sessionID: nil, now: 1002)
        XCTAssertTrue(again.upserted.isEmpty)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.rowID, unscrobble.rowID)
    }

    func testAutomaticScrobbleIsNoOpWhileExplicitUnscrobbleInFlight() throws {
        for status in [OutboxRow.Status.sending, .sentUnconfirmed] {
            var rows: [OutboxRow] = []
            let base = ServerWatchBase(viewCount: 2, viewOffsetMs: nil, lastViewedAt: 900)
            _ = enqueue(command(.unscrobble), into: &rows, sessionID: nil, now: 1000, base: base)
            rows[0].status = status
            rows[0].sentAt = 1000
            let frozen = rows[0]

            let mutation = enqueue(command(.scrobble, explicit: false), into: &rows, sessionID: nil,
                                   now: 1001, base: ServerWatchBase(viewCount: 0))
            XCTAssertEqual(rows, [frozen],
                           "\(status): in-flight explicit unscrobble untouched and no automatic row queued")
            XCTAssertTrue(mutation.upserted.isEmpty)
            XCTAssertTrue(mutation.deletedRowIDs.isEmpty)
            XCTAssertNil(mutation.row)
        }
    }

    func testAutomaticCompletionStillEnqueuesWithoutLiveExplicitIntent() throws {
        // No explicit row at all: the tracker's automatic scrobble works as before.
        var rows: [OutboxRow] = []
        let mutation = enqueue(command(.scrobble, explicit: false), into: &rows, sessionID: sessionA,
                               now: 1000, base: ServerWatchBase(viewCount: 0))
        let row = try XCTUnwrap(mutation.row)
        XCTAssertEqual(row.kind, .scrobble)
        XCTAssertFalse(row.explicit, "automatic completion keeps its automatic attribution")
        XCTAssertEqual(row.sessionID, sessionA)
        XCTAssertEqual(rows.count, 1)

        // A failed explicit intent is not live: it does not swallow automatic completion.
        var failedRows: [OutboxRow] = []
        _ = enqueue(command(.unscrobble), into: &failedRows, sessionID: nil, now: 1000)
        failedRows[0].status = .failed
        let afterFailed = enqueue(command(.scrobble, explicit: false), into: &failedRows,
                                  sessionID: sessionA, now: 1001)
        XCTAssertEqual(afterFailed.row?.kind, .scrobble)
        XCTAssertEqual(failedRows.count, 2)
        XCTAssertEqual(failedRows.first { $0.kind == .unscrobble }?.status, .failed,
                       "the failed explicit row stays visible untouched")
    }

    // MARK: - Passive timeline coalescing

    func testThousandPassiveTicksCoalesceToOneRow() {
        var rows: [OutboxRow] = []
        for i in 0..<1000 {
            let now = TimeInterval(1000 + i)
            enqueue(timeline(1_000 + i * 1_000, now: now), into: &rows, sessionID: sessionA, now: now)
        }
        XCTAssertEqual(rows.count, 1, "1000 ticks must coalesce to a single row")
        let row = rows[0]
        XCTAssertEqual(row.kind, .timeline)
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(row.seq, 1)
        XCTAssertEqual(row.attempts, 0)
        XCTAssertEqual(row.sessionID, sessionA)
        XCTAssertEqual(row.createdAt, 1000)
        XCTAssertEqual(row.updatedAt, 1999)
        XCTAssertEqual(row.eventEpoch, 1999)
        guard case .timeline(let report) = row.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(report.timeMs, 1_000 + 999 * 1_000, "the latest state wins")
        XCTAssertEqual(report.updated, 1999)
        XCTAssertFalse(row.mayComplete)
    }

    func testCoalesceKeepsOriginalSeqAndUpdatesEpoch() throws {
        var rows: [OutboxRow] = []
        let first = try XCTUnwrap(enqueue(timeline(10_000, now: 1000), into: &rows,
                                          sessionID: sessionA, now: 1000).row)
        XCTAssertEqual(first.seq, 1)
        let second = try XCTUnwrap(enqueue(timeline(20_000, now: 1010), into: &rows,
                                           sessionID: sessionA, now: 1010).row)
        XCTAssertEqual(second.rowID, first.rowID, "same row is updated in place")
        XCTAssertEqual(second.seq, first.seq, "original seq is kept")
        XCTAssertEqual(second.createdAt, 1000)
        XCTAssertEqual(second.updatedAt, 1010)
        XCTAssertEqual(second.eventEpoch, 1010)
        XCTAssertNotEqual(second.payload, first.payload)
        XCTAssertEqual(rows.count, 1)
        guard case .timeline(let report) = second.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(report.timeMs, 20_000)
        XCTAssertEqual(report.updated, 1010)
    }

    func testCoalescePromotesMayComplete() throws {
        var rows: [OutboxRow] = []
        let first = try XCTUnwrap(enqueue(timeline(100_000, now: 1000), into: &rows,
                                          sessionID: sessionA, now: 1000).row)
        XCTAssertFalse(first.mayComplete)
        // 2_500_000 ms = 97.1 % of the episode: past the 95 % policy threshold.
        // The command's own flag is false, so the policy promotes it too.
        let crossing = try XCTUnwrap(enqueue(timeline(2_500_000, mayComplete: false, now: 1010),
                                             into: &rows, sessionID: sessionA, now: 1010).row)
        XCTAssertEqual(crossing.rowID, first.rowID, "replaced in place")
        XCTAssertEqual(crossing.seq, first.seq)
        XCTAssertTrue(crossing.mayComplete, "mayComplete promoted on the coalesced row")
        XCTAssertEqual(rows.count, 1)
        guard case .timeline(let report) = crossing.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(report.timeMs, 2_500_000)

        // A caller-supplied mayComplete above the policy threshold is honored.
        let strictPolicy = WatchPolicy(thresholdPercent: 99, playedAtBehaviour: 3)
        var strictRows: [OutboxRow] = []
        strictRows = OutboxCoalescer.enqueue(command: timeline(100_000, now: 1000),
                                             sessionID: sessionA, scope: scope, policy: strictPolicy,
                                             existing: strictRows, now: 1000).rows
        let flagged = OutboxCoalescer.enqueue(command: timeline(2_500_000, mayComplete: true, now: 1010),
                                              sessionID: sessionA, scope: scope, policy: strictPolicy,
                                              existing: strictRows, now: 1010)
        XCTAssertTrue(flagged.row?.mayComplete ?? false, "caller flag promotes mayComplete")
        XCTAssertEqual(flagged.rows.count, 1)
    }

    // MARK: - Explicit intents

    func testExplicitIntentQueuesBehindPendingTimeline() throws {
        var rows: [OutboxRow] = []
        let pendingTimeline = try XCTUnwrap(enqueue(timeline(100_000, now: 1000), into: &rows,
                                                    sessionID: sessionA, now: 1000).row)
        let scrobble = try XCTUnwrap(enqueue(command(.scrobble), into: &rows, sessionID: nil,
                                             now: 1001).row)
        XCTAssertEqual(rows.count, 2, "explicit intent is kept; it never replaces the timeline")
        XCTAssertEqual(rows.map(\.kind), [.timeline, .scrobble])
        XCTAssertEqual(scrobble.kind, .scrobble)
        XCTAssertEqual(scrobble.status, .pending)
        XCTAssertTrue(scrobble.explicit)
        XCTAssertNil(scrobble.sessionID, "explicit intents carry no session")
        XCTAssertEqual(scrobble.payload, .explicit)
        XCTAssertGreaterThan(scrobble.seq, pendingTimeline.seq, "ordered after the latest timeline")
        XCTAssertEqual(rows.first { $0.rowID == pendingTimeline.rowID }, pendingTimeline,
                       "timeline row is untouched")

        // A later timeline still coalesces into the pending timeline row and
        // stays ordered ahead of the explicit intent.
        enqueue(timeline(120_000, now: 1002), into: &rows, sessionID: sessionA, now: 1002)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.kind), [.timeline, .scrobble])
        XCTAssertEqual(rows.first?.rowID, pendingTimeline.rowID)
        XCTAssertEqual(rows.last?.rowID, scrobble.rowID)
    }

    func testPendingScrobbleThenUnscrobbleReplaces() throws {
        var rows: [OutboxRow] = []
        let scrobble = try XCTUnwrap(enqueue(command(.scrobble), into: &rows, sessionID: nil,
                                             now: 1000).row)
        let mutation = enqueue(command(.unscrobble), into: &rows, sessionID: nil, now: 1001)
        let unscrobble = try XCTUnwrap(mutation.row)
        XCTAssertEqual(rows.count, 1, "the pending scrobble is replaced by the unscrobble")
        XCTAssertEqual(unscrobble.rowID, scrobble.rowID)
        XCTAssertEqual(unscrobble.seq, scrobble.seq)
        XCTAssertEqual(unscrobble.kind, .unscrobble)
        XCTAssertEqual(unscrobble.payload, .explicit)
        XCTAssertTrue(unscrobble.explicit)
        XCTAssertEqual(unscrobble.createdAt, 1000)
        XCTAssertEqual(unscrobble.updatedAt, 1001)
        XCTAssertEqual(unscrobble.eventEpoch, 1001)
        XCTAssertEqual(mutation.deletedRowIDs, [])
    }

    func testPendingUnscrobbleThenScrobbleReplaces() throws {
        var rows: [OutboxRow] = []
        let unscrobble = try XCTUnwrap(enqueue(command(.unscrobble), into: &rows, sessionID: nil,
                                               now: 1000).row)
        let mutation = enqueue(command(.scrobble), into: &rows, sessionID: nil, now: 1001)
        let scrobble = try XCTUnwrap(mutation.row)
        XCTAssertEqual(rows.count, 1, "the pending unscrobble is replaced by the scrobble")
        XCTAssertEqual(scrobble.rowID, unscrobble.rowID)
        XCTAssertEqual(scrobble.seq, unscrobble.seq)
        XCTAssertEqual(scrobble.kind, .scrobble)
        XCTAssertEqual(scrobble.payload, .explicit)
        XCTAssertTrue(scrobble.explicit)
        XCTAssertEqual(scrobble.updatedAt, 1001)
        XCTAssertEqual(mutation.deletedRowIDs, [])

        // Same-kind dedupe also collapses in place (base snapshot refreshed).
        let dedupe = enqueue(command(.scrobble), into: &rows, sessionID: nil, now: 1002)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(dedupe.row?.rowID, scrobble.rowID)
        XCTAssertEqual(dedupe.row?.seq, scrobble.seq)
        XCTAssertEqual(dedupe.row?.updatedAt, 1002)
    }

    func testInFlightScrobbleNeverOverwrittenByUnscrobble() throws {
        for status in [OutboxRow.Status.sending, .sentUnconfirmed] {
            var rows: [OutboxRow] = []
            _ = enqueue(command(.scrobble, id: 1), into: &rows, sessionID: nil, now: 1000)
            rows[0].status = status
            rows[0].sentAt = 1000
            let frozen = rows[0]

            let mutation = enqueue(command(.unscrobble, id: 2), into: &rows, sessionID: nil, now: 1001)
            XCTAssertEqual(rows.count, 2, "\(status): reversal queues behind the in-flight row")
            XCTAssertEqual(rows.first { $0.rowID == frozen.rowID }, frozen,
                           "\(status): in-flight scrobble must never be mutated")
            let queued = try XCTUnwrap(mutation.row)
            XCTAssertEqual(queued.kind, .unscrobble)
            XCTAssertEqual(queued.status, .pending)
            XCTAssertNotEqual(queued.rowID, frozen.rowID)
            XCTAssertGreaterThan(queued.seq, frozen.seq)
            XCTAssertEqual(mutation.upserted.map(\.rowID), [queued.rowID])
            XCTAssertEqual(mutation.deletedRowIDs, [])
        }

        // Same-kind explicit intent also queues behind a sent/sending row.
        var rows: [OutboxRow] = []
        _ = enqueue(command(.scrobble, id: 3), into: &rows, sessionID: nil, now: 1000)
        rows[0].status = .sentUnconfirmed
        let inFlight = rows[0]
        let same = enqueue(command(.scrobble, id: 4), into: &rows, sessionID: nil, now: 1001)
        XCTAssertEqual(rows.count, 2, "same-kind intent queues behind a sent_unconfirmed row")
        XCTAssertEqual(rows.first { $0.rowID == inFlight.rowID }, inFlight)
        XCTAssertEqual(same.row?.kind, .scrobble)
        XCTAssertGreaterThan(same.row?.seq ?? 0, inFlight.seq)
    }

    // MARK: - Sessions / may_complete ordering

    func testNewSessionDropsOldUnsentTimelineForSameKey() throws {
        var rows: [OutboxRow] = []
        let old = try XCTUnwrap(enqueue(timeline(100_000, sessionID: sessionA, now: 1000),
                                        into: &rows, sessionID: sessionA, now: 1000).row)
        let mutation = enqueue(timeline(50_000, sessionID: sessionB, now: 1010), into: &rows,
                               sessionID: sessionB, now: 1010)
        XCTAssertEqual(mutation.deletedRowIDs, [old.rowID], "old session's unsent timeline is dropped")
        XCTAssertEqual(rows.count, 1)
        let fresh = try XCTUnwrap(mutation.row)
        XCTAssertEqual(fresh.sessionID, sessionB)
        XCTAssertNotEqual(fresh.rowID, old.rowID)
        XCTAssertGreaterThan(fresh.seq, old.seq)
        guard case .timeline(let report) = fresh.payload else {
            return XCTFail("expected timeline payload")
        }
        XCTAssertEqual(report.timeMs, 50_000)

        // A timeline already in flight is never dropped by a new session.
        var sendingRows: [OutboxRow] = []
        _ = enqueue(timeline(100_000, sessionID: sessionA, now: 1000), into: &sendingRows,
                    sessionID: sessionA, now: 1000)
        sendingRows[0].status = .sending
        let inFlight = sendingRows[0]
        let behind = enqueue(timeline(50_000, sessionID: sessionB, now: 1010), into: &sendingRows,
                             sessionID: sessionB, now: 1010)
        XCTAssertEqual(behind.deletedRowIDs, [])
        XCTAssertEqual(sendingRows.count, 2)
        XCTAssertEqual(sendingRows.first { $0.rowID == inFlight.rowID }, inFlight)
        XCTAssertNotEqual(behind.row?.rowID, inFlight.rowID)
        XCTAssertGreaterThan(behind.row?.seq ?? 0, inFlight.seq)
    }

    func testMayCompleteRowPreventsSecondCompletionRow() throws {
        var rows: [OutboxRow] = []
        let crossing = try XCTUnwrap(enqueue(timeline(2_500_000, now: 1000), into: &rows,
                                             sessionID: sessionA, now: 1000).row)
        XCTAssertTrue(crossing.mayComplete)

        // A later threshold report while the first may_complete row is pending
        // queues behind it and never becomes a second completion row.
        let second = enqueue(timeline(2_520_000, mayComplete: true, now: 1010), into: &rows,
                             sessionID: sessionA, now: 1010)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.rowID == crossing.rowID }, crossing,
                       "the pending may_complete row is preserved")
        let queued = try XCTUnwrap(second.row)
        XCTAssertNotEqual(queued.rowID, crossing.rowID)
        XCTAssertEqual(queued.kind, .timeline)
        XCTAssertFalse(queued.mayComplete, "later rows never trigger another completion")
        XCTAssertGreaterThan(queued.seq, crossing.seq)
        XCTAssertEqual(second.upserted.map(\.rowID), [queued.rowID])
        XCTAssertEqual(second.deletedRowIDs, [])

        // The same holds while the may_complete row is in flight.
        rows[0].status = .sentUnconfirmed
        let inFlight = rows[0]
        let third = enqueue(timeline(2_530_000, mayComplete: true, now: 1020), into: &rows,
                            sessionID: sessionA, now: 1020)
        XCTAssertEqual(rows.count, 2, "the queued plain-progress row is coalesced, not appended")
        XCTAssertEqual(rows.first { $0.rowID == inFlight.rowID }, inFlight)
        XCTAssertEqual(third.row?.mayComplete, false)
        XCTAssertEqual(third.row?.rowID, queued.rowID)
        XCTAssertEqual(third.row?.seq, queued.seq)
        XCTAssertEqual(third.row?.eventEpoch, 1020)
        XCTAssertEqual(third.deletedRowIDs, [])
    }

    func testExplicitScrobbleSuppressesAutomaticThresholdRow() throws {
        var rows: [OutboxRow] = []
        let scrobble = try XCTUnwrap(enqueue(command(.scrobble), into: &rows, sessionID: nil,
                                             now: 1000).row)
        XCTAssertEqual(scrobble.kind, .scrobble)

        // Past-threshold timeline for the same key while the explicit scrobble
        // is pending: explicit intent wins, the timeline stays progress-only.
        let crossing = try XCTUnwrap(enqueue(timeline(2_500_000, mayComplete: true, now: 1001),
                                             into: &rows, sessionID: sessionA, now: 1001).row)
        XCTAssertEqual(crossing.kind, .timeline)
        XCTAssertFalse(crossing.mayComplete, "no automatic completion beside an explicit scrobble")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.rowID == scrobble.rowID }, scrobble)

        // Same while the scrobble is sent_unconfirmed.
        rows[0].status = .sentUnconfirmed
        let sentScrobble = rows[0]
        let next = try XCTUnwrap(enqueue(timeline(2_510_000, mayComplete: true, now: 1002),
                                         into: &rows, sessionID: sessionA, now: 1002).row)
        XCTAssertFalse(next.mayComplete)
        XCTAssertEqual(next.rowID, crossing.rowID, "still coalesces as a passive progress row")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.rowID == sentScrobble.rowID }, sentScrobble)
    }

    // MARK: - Refetch

    func testRefetchRowsDeduplicatePerSession() throws {
        var rows: [OutboxRow] = []
        let first = try XCTUnwrap(enqueue(command(.refetch), into: &rows, sessionID: sessionA,
                                          now: 1000).row)
        XCTAssertEqual(first.kind, .refetch)
        XCTAssertEqual(first.payload, .refetch)
        XCTAssertFalse(first.explicit)

        let duplicate = enqueue(command(.refetch), into: &rows, sessionID: sessionA, now: 1001)
        XCTAssertEqual(rows.count, 1, "one pending refetch per session")
        XCTAssertEqual(duplicate.row?.rowID, first.rowID)
        XCTAssertTrue(duplicate.upserted.isEmpty, "duplicate refetch is a no-op")
        XCTAssertTrue(duplicate.deletedRowIDs.isEmpty)

        // A different session gets its own refetch row.
        let otherSession = enqueue(command(.refetch), into: &rows, sessionID: sessionB, now: 1002)
        XCTAssertEqual(rows.count, 2)
        XCTAssertNotEqual(otherSession.row?.rowID, first.rowID)
        XCTAssertEqual(otherSession.row?.sessionID, sessionB)

        // A refetch for another key is independent too.
        let otherKey = enqueue(command(.refetch, ratingKey: "20082"), into: &rows, sessionID: sessionA,
                               now: 1003)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(otherKey.row?.ratingKey, "20082")

        // An in-flight refetch for the session also dedupes.
        rows[0].status = .sending
        let duringSend = enqueue(command(.refetch), into: &rows, sessionID: sessionA, now: 1004)
        XCTAssertEqual(rows.count, 3, "no second refetch while one for the session is in flight")
        XCTAssertEqual(duringSend.row?.rowID, first.rowID)
        XCTAssertTrue(duringSend.upserted.isEmpty)
    }

    // MARK: - Isolation

    func testNoCoalesceAcrossKeysOrScopes() throws {
        var rows: [OutboxRow] = []
        let a = try XCTUnwrap(enqueue(timeline(100_000, ratingKey: "1142", now: 1000), into: &rows,
                                      sessionID: sessionA, now: 1000).row)
        let b = try XCTUnwrap(enqueue(timeline(200_000, ratingKey: "20082", now: 1001), into: &rows,
                                      sessionID: sessionA, now: 1001).row)
        XCTAssertEqual(rows.count, 2, "different keys never coalesce")
        XCTAssertNotEqual(a.rowID, b.rowID)
        XCTAssertEqual(b.ratingKey, "20082")
        XCTAssertEqual(b.seq, a.seq + 1, "provisional seq is monotonic within the scope")

        // Same key, different scope: own row, original scope's row untouched.
        let other = try XCTUnwrap(enqueue(timeline(150_000, ratingKey: "1142", scope: otherScope,
                                                   now: 1002), into: &rows, sessionID: sessionA,
                                          scope: otherScope, now: 1002).row)
        XCTAssertEqual(rows.count, 3, "different scopes never coalesce")
        XCTAssertNotEqual(other.rowID, a.rowID)
        XCTAssertEqual(other.scope, otherScope)
        XCTAssertEqual(rows.first { $0.rowID == a.rowID }, a, "scope A row is untouched")
        XCTAssertEqual(rows.first { $0.rowID == b.rowID }, b, "key 20082 row is untouched")

        // A newer timeline for key 1142 in scope A coalesces only into A's row.
        let aAgain = try XCTUnwrap(enqueue(timeline(120_000, ratingKey: "1142", now: 1003),
                                           into: &rows, sessionID: sessionA, now: 1003).row)
        XCTAssertEqual(aAgain.rowID, a.rowID)
        XCTAssertEqual(aAgain.seq, a.seq)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first { $0.rowID == other.rowID }, other)
        XCTAssertEqual(rows.first { $0.rowID == b.rowID }, b)

        // Explicit intent for one key never touches a pending explicit intent
        // for another key or scope.
        var explicitRows: [OutboxRow] = []
        let scrobbleA = try XCTUnwrap(enqueue(command(.scrobble, ratingKey: "1142"),
                                              into: &explicitRows, sessionID: nil, now: 1000).row)
        let scrobbleB = try XCTUnwrap(enqueue(command(.unscrobble, ratingKey: "20082"),
                                              into: &explicitRows, sessionID: nil, now: 1001).row)
        XCTAssertEqual(explicitRows.count, 2)
        XCTAssertEqual(explicitRows.first { $0.rowID == scrobbleA.rowID }?.kind, .scrobble)
        XCTAssertEqual(explicitRows.first { $0.rowID == scrobbleB.rowID }?.kind, .unscrobble)
    }

    // MARK: - Never touch sending / sent_unconfirmed

    func testNeverTouchesSendingOrUnconfirmedRows() throws {
        var rows: [OutboxRow] = []
        _ = enqueue(timeline(100_000, now: 1000), into: &rows, sessionID: sessionA, now: 1000)
        rows[0].status = .sending
        rows[0].attempts = 1
        rows[0].sentAt = 1000
        let sending = rows[0]

        // A new passive timeline cannot coalesce into a sending row: queued behind.
        let queued = enqueue(timeline(110_000, now: 1005), into: &rows, sessionID: sessionA, now: 1005)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.rowID == sending.rowID }, sending, "sending row untouched")
        let queuedRow = try XCTUnwrap(queued.row)
        XCTAssertEqual(queuedRow.kind, .timeline)
        XCTAssertEqual(queuedRow.status, .pending)
        XCTAssertEqual(queuedRow.attempts, 0)
        XCTAssertNotEqual(queuedRow.rowID, sending.rowID)
        XCTAssertGreaterThan(queuedRow.seq, sending.seq)
        XCTAssertEqual(queued.deletedRowIDs, [])

        // A sent_unconfirmed may_complete timeline is untouched and blocks.
        var unconfirmed: [OutboxRow] = []
        _ = enqueue(timeline(2_500_000, now: 1000), into: &unconfirmed, sessionID: sessionA, now: 1000)
        unconfirmed[0].status = .sentUnconfirmed
        unconfirmed[0].settleAfter = 1001
        let frozen = unconfirmed[0]
        let behind = enqueue(timeline(2_510_000, mayComplete: true, now: 1002), into: &unconfirmed,
                             sessionID: sessionA, now: 1002)
        XCTAssertEqual(unconfirmed.count, 2)
        XCTAssertEqual(unconfirmed.first { $0.rowID == frozen.rowID }, frozen,
                       "sent_unconfirmed row untouched")
        XCTAssertEqual(behind.row?.mayComplete, false)
        XCTAssertEqual(behind.deletedRowIDs, [])
        XCTAssertGreaterThan(behind.row?.seq ?? 0, frozen.seq)

        // A failed row is never overwritten either: visible until Retry/Discard.
        rows[1].status = .failed
        rows[1].lastError = "HTTP 400"
        let failed = rows[1]
        let afterFailed = enqueue(timeline(120_000, now: 1010), into: &rows, sessionID: sessionA,
                                  now: 1010)
        XCTAssertNotEqual(afterFailed.row?.rowID, failed.rowID, "failed rows are never overwritten")
        XCTAssertEqual(rows.first { $0.rowID == failed.rowID }, failed)
        XCTAssertEqual(afterFailed.deletedRowIDs, [])
    }
}
