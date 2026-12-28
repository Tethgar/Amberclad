import XCTest
@testable import AmbercladStore
import SyncKit
import PlexKit

/// Phase 4 Step 5: SQLiteSyncStore contract — atomic commits, monotonic seq,
/// scope isolation, settle/unconfirmed queries, failed/conflict visibility,
/// and token-free database bytes.
final class SyncStoreTests: XCTestCase {
    private let scopeA = SyncScope(serverID: "server-1", userID: "123456787")
    private let scopeB = SyncScope(serverID: "server-2", userID: "123456787")

    private func makeTempDatabasePath() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-store-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("amberclad.sqlite").path
    }

    private func row(_ rowID: String, scope: SyncScope, ratingKey: String = "1142",
                     kind: OutboxRow.Kind = .timeline, status: OutboxRow.Status = .pending,
                     sessionID: UUID? = nil, explicit: Bool = false, eventEpoch: Int = 100,
                     commandID: Int = 1, settleAfter: Int? = nil, lastError: String? = nil,
                     base: ServerWatchBase? = nil, createdAt: Int = 100,
                     updatedAt: Int = 100) -> OutboxRow {
        OutboxRow(rowID: rowID, sessionID: sessionID, scope: scope, ratingKey: ratingKey,
                  kind: kind, status: status,
                  payload: .timeline(TimelineReport(ratingKey: ratingKey, state: "playing",
                                                    timeMs: 1_000, durationMs: 2_000,
                                                    updated: eventEpoch, offline: false)),
                  mayComplete: false, explicit: explicit, offline: false, eventEpoch: eventEpoch,
                  commandID: commandID, base: base, settleAfter: settleAfter, lastError: lastError,
                  createdAt: createdAt, updatedAt: updatedAt)
    }

    private func session(_ id: UUID, scope: SyncScope, state: SyncSessionState = .active,
                         updatedAt: Int = 100) -> SyncSessionRecord {
        let tracker = PlaybackSyncTracker(scope: scope, sessionID: id, ratingKey: "1142",
                                          durationMs: 2_000, startTimeMs: 500, viewCountAtStart: 0,
                                          policy: WatchPolicy(), now: 100)
        return SyncSessionRecord(sessionID: id, scope: scope, ratingKey: "1142", state: state,
                                 snapshot: tracker.snapshot(), updatedAt: updatedAt)
    }

    func testCommitAtomicAcrossSessionRowMirrorHistory() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let sessionID = UUID()

        // One commit writes a session, an outbox row, a mirror row and history together.
        let seedSession = session(sessionID, scope: scopeA)
        let seedRow = row("row-1", scope: scopeA, sessionID: sessionID)
        let seedMirror = WatchStateRow(scope: scopeA, ratingKey: "1142", positionMs: 500,
                                       durationMs: 2_000, localUpdatedAt: 100, source: .playback,
                                       pending: true, title: "The Crossing")
        let seedHistory = HistoryEntry(scope: scopeA, ratingKey: "1142", event: .started,
                                       occurredAt: 100)
        let result = try await store.commit(SyncCommit(upsertSessions: [seedSession],
                                                       upsertRows: [seedRow],
                                                       upsertMirror: [seedMirror],
                                                       history: [seedHistory]))
        XCTAssertEqual(result.insertedRows.map(\.rowID), ["row-1"])

        let sessionsAfter = try await store.loadSessions(scope: scopeA)
        let rowsAfter = try await store.rows(scope: scopeA)
        let mirrorAfter = try await store.mirror(scope: scopeA, ratingKey: "1142")
        let historyAfter = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertEqual(sessionsAfter.count, 1)
        XCTAssertEqual(sessionsAfter.first?.sessionID, sessionID)
        XCTAssertEqual(rowsAfter.map(\.rowID), ["row-1"])
        XCTAssertEqual(mirrorAfter?.title, "The Crossing")
        XCTAssertEqual(historyAfter.count, 1)
        XCTAssertEqual(historyAfter.first?.event, .started)
        XCTAssertEqual(historyAfter.first?.id, 1)

        // A commit that fails part-way (duplicate explicit history id → PK
        // violation) rolls back everything, including the session/row/mirror
        // parts that preceded it in the same transaction.
        let secondSessionID = UUID()
        let failingHistory = HistoryEntry(id: 1, scope: scopeA, ratingKey: "999",
                                          event: .markedWatched, occurredAt: 200)
        let failingCommit = SyncCommit(
            upsertSessions: [session(secondSessionID, scope: scopeA)],
            upsertRows: [row("row-should-not-exist", scope: scopeA, ratingKey: "999")],
            upsertMirror: [WatchStateRow(scope: scopeA, ratingKey: "999", title: "Never")],
            history: [failingHistory]
        )
        do {
            _ = try await store.commit(failingCommit)
            XCTFail("expected the duplicate history id to fail the transaction")
        } catch let error as StoreError {
            guard case .sqlite = error else {
                return XCTFail("expected a sqlite constraint error, got \(error)")
            }
        }

        let sessionsAfterRollback = try await store.loadSessions(scope: scopeA)
        let rowsAfterRollback = try await store.rows(scope: scopeA)
        let mirrorAfterRollback = try await store.mirror(scope: scopeA, ratingKey: "999")
        let historyAfterRollback = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertEqual(sessionsAfterRollback.map(\.sessionID), [sessionID], "failing commit rolled the session back")
        XCTAssertEqual(rowsAfterRollback.map(\.rowID), ["row-1"], "failing commit rolled the row back")
        XCTAssertNil(mirrorAfterRollback)
        XCTAssertEqual(historyAfterRollback.count, 1, "failing commit rolled history back")
        await store.close()
    }

    func testSequenceMonotonicWithinScope() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)

        let result = try await store.commit(SyncCommit(upsertRows: [
            row("a-1", scope: scopeA),
            row("b-1", scope: scopeB),
            row("a-2", scope: scopeA),
        ]))
        XCTAssertEqual(result.insertedRows.count, 3)
        let inserted = Dictionary(uniqueKeysWithValues: result.insertedRows.map { ($0.rowID, $0) })
        let a1 = try XCTUnwrap(inserted["a-1"])
        let b1 = try XCTUnwrap(inserted["b-1"])
        let a2 = try XCTUnwrap(inserted["a-2"])
        XCTAssertGreaterThan(a1.seq, 0, "seq is store-assigned")
        XCTAssertGreaterThan(b1.seq, a1.seq)
        XCTAssertGreaterThan(a2.seq, b1.seq)

        let rowsA = try await store.rows(scope: scopeA)
        XCTAssertEqual(rowsA.map(\.rowID), ["a-1", "a-2"], "rows come back in seq order")
        XCTAssertEqual(rowsA.map(\.seq), [a1.seq, a2.seq], "per-scope seq is strictly increasing")

        // Updating an existing row keeps its seq and reports no insertion.
        var updated = a1
        updated.status = .sending
        updated.updatedAt = 150
        let updateResult = try await store.commit(SyncCommit(upsertRows: [updated]))
        XCTAssertTrue(updateResult.insertedRows.isEmpty)
        let afterUpdate = try await store.rows(scope: scopeA)
        XCTAssertEqual(afterUpdate.first?.seq, a1.seq)
        XCTAssertEqual(afterUpdate.first?.status, .sending)
        XCTAssertEqual(afterUpdate.first?.updatedAt, 150)

        // Deleting a row never reuses its seq: a new insert sorts after everything.
        _ = try await store.commit(SyncCommit(deleteRowIDs: ["a-2"]))
        let newResult = try await store.commit(SyncCommit(upsertRows: [row("a-3", scope: scopeA)]))
        let a3 = try XCTUnwrap(newResult.insertedRows.first)
        XCTAssertGreaterThan(a3.seq, a2.seq, "seq is monotonic and never reused within the scope")
        let finalRows = try await store.rows(scope: scopeA)
        XCTAssertEqual(finalRows.map(\.rowID), ["a-1", "a-3"])
        await store.close()
    }

    func testQueriesNeverCrossScope() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let sessionA = UUID()
        let sessionB = UUID()
        let historyA: [HistoryEntry] = [
            HistoryEntry(scope: scopeA, ratingKey: "1142", title: "A", event: .started, occurredAt: 100),
            HistoryEntry(scope: scopeA, ratingKey: "1142", title: "A", event: .completed, occurredAt: 200),
        ]
        let historyB = HistoryEntry(scope: scopeB, ratingKey: "20082", title: "B",
                                    event: .markedWatched, occurredAt: 150)
        _ = try await store.commit(SyncCommit(
            upsertSessions: [session(sessionA, scope: scopeA), session(sessionB, scope: scopeB)],
            upsertRows: [row("row-a", scope: scopeA, ratingKey: "1142"),
                         row("row-b", scope: scopeB, ratingKey: "20082")],
            upsertMirror: [
                WatchStateRow(scope: scopeA, ratingKey: "1142", localUpdatedAt: 1, source: .server, title: "A"),
                WatchStateRow(scope: scopeB, ratingKey: "20082", localUpdatedAt: 1, source: .server, title: "B"),
            ],
            history: historyA + [historyB]
        ))

        let sessionsA = try await store.loadSessions(scope: scopeA)
        let sessionsB = try await store.loadSessions(scope: scopeB)
        XCTAssertEqual(sessionsA.map(\.sessionID), [sessionA])
        XCTAssertEqual(sessionsB.map(\.sessionID), [sessionB])

        let rowsA = try await store.rows(scope: scopeA)
        let rowsB = try await store.rows(scope: scopeB)
        XCTAssertEqual(rowsA.map(\.rowID), ["row-a"])
        XCTAssertEqual(rowsB.map(\.rowID), ["row-b"])
        XCTAssertEqual(rowsA.first?.scope, scopeA)

        let mirrorRowsA = try await store.mirrorRows(scope: scopeA)
        let mirrorRowsB = try await store.mirrorRows(scope: scopeB)
        XCTAssertEqual(mirrorRowsA.map(\.ratingKey), ["1142"])
        XCTAssertEqual(mirrorRowsB.map(\.ratingKey), ["20082"])
        let mirrorCross = try await store.mirror(scope: scopeA, ratingKey: "20082")
        XCTAssertNil(mirrorCross, "single-key mirror lookup is scoped")

        let visibleA = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        let visibleB = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(visibleA.map(\.title), ["A", "A"])
        XCTAssertEqual(visibleB.map(\.title), ["B"])
        let historyBID = try XCTUnwrap(visibleB.first?.id)

        // Scope-scoped mutations: deleting/clearing one scope never touches the other.
        try await store.deleteHistory(scope: scopeA, id: historyBID, now: 500)
        let bAfterWrongScopeDelete = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(bAfterWrongScopeDelete.count, 1, "scope A cannot delete scope B history")
        try await store.clearHistory(scope: scopeA, now: 600)
        let aAfterClear = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertTrue(aAfterClear.isEmpty)
        let bAfterClear = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(bAfterClear.count, 1)
        let bAll = try await store.history(scope: scopeB, includeDeleted: true, limit: nil)
        XCTAssertNil(bAll.first?.deletedAt, "clearing scope A never tombstones scope B")
        let bIDCheck = try await store.history(scope: scopeB, includeDeleted: false, limit: 1)
        XCTAssertEqual(bIDCheck.first?.id, historyBID)
        await store.close()
    }

    func testSettleQueryReturnsOnlyDueUnconfirmedRows() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let due = row("due-1", scope: scopeA, kind: .scrobble, status: .sentUnconfirmed,
                      explicit: true, settleAfter: 1_000)
        let later = row("later-1", scope: scopeA, kind: .timeline, status: .sentUnconfirmed,
                        settleAfter: 5_000)
        let noSettle = row("nosettle-1", scope: scopeA, status: .sentUnconfirmed, settleAfter: nil)
        let pending = row("pending-1", scope: scopeA, status: .pending)
        let failed = row("failed-1", scope: scopeA, status: .failed)
        let otherScope = row("due-other", scope: scopeB, status: .sentUnconfirmed, settleAfter: 1_000)
        _ = try await store.commit(SyncCommit(upsertRows: [due, later, noSettle, pending, failed, otherScope]))

        let rows = try await store.rows(scope: scopeA)
        let now = 2_000
        let dueUnconfirmed = rows.filter {
            $0.status == .sentUnconfirmed && ($0.settleAfter ?? Int.max) <= now
        }
        XCTAssertEqual(dueUnconfirmed.map(\.rowID), ["due-1"],
                       "only sent_unconfirmed rows whose settle window is due")
        let storedDue = try XCTUnwrap(rows.first { $0.rowID == "due-1" })
        XCTAssertEqual(storedDue.settleAfter, 1_000)
        XCTAssertEqual(storedDue.kind, .scrobble)
        XCTAssertEqual(storedDue.explicit, true)
        let storedLater = try XCTUnwrap(rows.first { $0.rowID == "later-1" })
        XCTAssertEqual(storedLater.settleAfter, 5_000)
        let storedNoSettle = try XCTUnwrap(rows.first { $0.rowID == "nosettle-1" })
        XCTAssertNil(storedNoSettle.settleAfter)
        // The other scope's due row is never visible here.
        XCTAssertFalse(rows.contains { $0.rowID == "due-other" })
        await store.close()
    }

    func testFailedAndConflictRowsListedForStatus() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let failed = row("failed-1", scope: scopeA, kind: .scrobble, status: .failed,
                         explicit: true, lastError: "HTTP 400: Bad Request")
        let conflict = row("conflict-1", scope: scopeA, kind: .unscrobble, status: .conflict,
                           explicit: true, lastError: "Server state changed remotely")
        let pending = row("pending-1", scope: scopeA, status: .pending)
        let sending = row("sending-1", scope: scopeA, status: .sending)
        let unconfirmed = row("unconfirmed-1", scope: scopeA, status: .sentUnconfirmed, settleAfter: 5_000)
        _ = try await store.commit(SyncCommit(upsertRows: [failed, conflict, pending, sending, unconfirmed]))

        let rows = try await store.rows(scope: scopeA)
        XCTAssertEqual(rows.map(\.rowID), ["failed-1", "conflict-1", "pending-1", "sending-1", "unconfirmed-1"])
        let listed = rows.filter { $0.status == .failed || $0.status == .conflict }
        XCTAssertEqual(listed.map(\.rowID), ["failed-1", "conflict-1"],
                       "failed and conflict rows are listed for Sync Status")
        let storedFailed = try XCTUnwrap(rows.first { $0.rowID == "failed-1" })
        XCTAssertEqual(storedFailed.status, .failed)
        XCTAssertEqual(storedFailed.lastError, "HTTP 400: Bad Request")
        XCTAssertEqual(storedFailed.explicit, true)
        let storedConflict = try XCTUnwrap(rows.first { $0.rowID == "conflict-1" })
        XCTAssertEqual(storedConflict.status, .conflict)
        XCTAssertEqual(storedConflict.kind, .unscrobble)
        XCTAssertEqual(storedConflict.lastError, "Server state changed remotely")
        let counts = Dictionary(grouping: rows, by: \.status).mapValues(\.count)
        XCTAssertEqual(counts[.failed], 1)
        XCTAssertEqual(counts[.conflict], 1)
        XCTAssertEqual(counts[.pending], 1)
        XCTAssertEqual(counts[.sending], 1)
        XCTAssertEqual(counts[.sentUnconfirmed], 1)
        await store.close()
    }

    func testDatabaseBytesContainNoTokenSentinel() async throws {
        let path = makeTempDatabasePath()
        let tokenSentinel = "TOKEN-SENTINEL-9f3c2a7e-NEVER-PERSIST"
        let store = try SQLiteSyncStore(path: path)
        let leaky = LeakingTransport(tokenSentinel: tokenSentinel)
        let engine = SyncEngine(store: store, transportProvider: { _ in leaky }, random: { 0.5 })
        await engine.activateScope(scopeA, now: 1010)
        await engine.beginSession(scope: scopeA, sessionID: UUID(), ratingKey: "1142",
                                  durationMs: 2_000, startTimeMs: 500, viewCountAtStart: 0,
                                  policy: WatchPolicy(), markers: [], historyItem: nil, now: 1000)
        await engine.step(now: 1000) // send fails with an error whose text contains the token
        await engine.endSession(sessionID: UUID(), timeMs: 600, now: 1001) // no-op (unknown session)
        await engine.enqueueExplicit([.markWatched("20082", snapshot: nil)], scope: scopeA, now: 1002)
        await engine.step(now: 1002)

        let rows = try await store.rows(scope: scopeA)
        XCTAssertFalse(rows.isEmpty)
        let storedErrors = rows.compactMap(\.lastError)
        XCTAssertFalse(storedErrors.isEmpty, "the transport failure was persisted as a row error")
        for error in storedErrors {
            XCTAssertFalse(error.contains(tokenSentinel), "token leaked into last_error: \(error)")
            XCTAssertTrue(error.contains("<redacted>"), "error must be redacted: \(error)")
        }
        let status = await engine.status(scope: scopeA)
        let statusError = try XCTUnwrap(status.lastError)
        XCTAssertFalse(statusError.contains(tokenSentinel))
        XCTAssertTrue(statusError.contains("<redacted>"))
        let history = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        XCTAssertEqual(history.count, 1, "the started entry is in the database too")

        await store.close()

        // Scan the database file and any WAL/SHM companions for the sentinel.
        let sentinelData = Data(tokenSentinel.utf8)
        for suffix in ["", "-wal", "-shm"] {
            let filePath = path + suffix
            guard FileManager.default.fileExists(atPath: filePath) else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: filePath))
            XCTAssertNil(bytes.range(of: sentinelData),
                         "token sentinel found in \(URL(fileURLWithPath: filePath).lastPathComponent)")
        }
    }
}

/// Transport whose errors carry a token-looking sentinel (the engine must
/// redact it before anything is persisted).
private actor LeakingTransport: SyncTransport {
    private let tokenSentinel: String

    init(tokenSentinel: String) {
        self.tokenSentinel = tokenSentinel
    }

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        throw PlexAPIError.transport("POST /:/timeline failed: X-Plex-Token=\(tokenSentinel)&foo=bar")
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        throw PlexAPIError.transport("GET /library/metadata/\(ratingKey) failed: token=\(tokenSentinel)")
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        throw PlexAPIError.transport("PUT /:/scrobble failed: X-Plex-Token=\(tokenSentinel)")
    }
}
