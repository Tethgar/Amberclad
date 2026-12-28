import XCTest
@testable import AmbercladStore
import SyncKit
import PlaybackKit
import PlexKit

/// Phase 4 Step 5: the real `SyncEngine` running on `SQLiteSyncStore` across a
/// close + reopen (crash/restart) boundary.
final class SyncEngineSQLiteIntegrationTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")
    private let key = "1142"
    private let duration = 2_573_627
    private let belowThreshold = 257_362
    private let pastThreshold = 2_450_000
    private let policy = WatchPolicy(thresholdPercent: 95, playedAtBehaviour: 3)

    private func makeTempDatabasePath() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-engine-sqlite-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("amberclad.sqlite").path
    }

    func testEngineSurvivesCloseAndReopenMidSend() async throws {
        let path = makeTempDatabasePath()
        let transport = ScriptedTransport()
        let sessionID = UUID()
        var store = try SQLiteSyncStore(path: path)
        var engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        await engine.activateScope(scope, now: 1010)
        await engine.beginSession(scope: scope, sessionID: sessionID, ratingKey: key,
                                  durationMs: duration, startTimeMs: belowThreshold,
                                  viewCountAtStart: 0, policy: policy, markers: [], historyItem: nil,
                                  now: 1000)
        await engine.step(now: 1000) // started report sent + acked (established session)
        await engine.handle(.tick(timeMs: pastThreshold), sessionID: sessionID, now: 1010)
        var rows = try await store.rows(scope: scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.mayComplete, true)
        XCTAssertEqual(rows.first?.status, .pending)

        // Crash point: the engine persisted `sending` before the network call,
        // the server applied the completion, and the process died before the
        // ack could be recorded.
        var sending = rows[0]
        sending.status = .sending
        sending.updatedAt = 1010
        _ = try await store.commit(SyncCommit(upsertRows: [sending]))
        await transport.setItem(key, viewCount: 1, viewOffsetMs: nil, lastViewedAt: 5_000)
        await store.close()
        let closed = await store.isClosed
        XCTAssertTrue(closed)

        // Reopen the same database file and recover.
        store = try SQLiteSyncStore(path: path)
        engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        await engine.activateScope(scope, now: 2000)
        await engine.recover(scope: scope, now: 2000)
        let rowsAfterRecover = try await store.rows(scope: scope)
        XCTAssertEqual(rowsAfterRecover.map(\.kind), [.refetch],
                       "a persisted sending may_complete row recovers as a read-only refetch")
        await engine.step(now: 2000)
        await engine.step(now: 2001)

        rows = try await store.rows(scope: scope)
        XCTAssertTrue(rows.isEmpty)
        let item = await transport.item(key)
        XCTAssertEqual(item.viewCount, 1, "the completion survived the restart and was not double-counted")
        let setWatchedCount = await transport.setWatchedCallCount()
        XCTAssertEqual(setWatchedCount, 0, "no scrobble on top of the applied completion")
        let timelineCount = await transport.timelineCallCount()
        XCTAssertEqual(timelineCount, 1,
                       "only the pre-crash started report; the ambiguous completion report is never replayed")
        let fetchCount = await transport.fetchCallCount()
        XCTAssertGreaterThanOrEqual(fetchCount, 1, "recovery went through the read-only refetch")
        let history = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(history.filter { $0.event == .completed }.count, 1)

        // Finishing the restored session: completion is already handled, so
        // ending it emits nothing new and the session record closes.
        await engine.endSession(sessionID: sessionID, timeMs: 2_500_000, now: 2002)
        await engine.step(now: 2002)
        let sessions = try await store.loadSessions(scope: scope)
        XCTAssertEqual(sessions.first?.state, .ended)
        let timelineAfterEnd = await transport.timelineCallCount()
        XCTAssertEqual(timelineAfterEnd, 1, "no extra report for an already-completed session")
        await store.close()
    }

    func testCrashMidScrobbleWithSQLiteNeverDoubleCounts() async throws {
        // --- Case A: the scrobble committed before the crash (lost response). ---
        let appliedPath = makeTempDatabasePath()
        let appliedTransport = ScriptedTransport()
        let sid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var tracker = PlaybackSyncTracker(scope: scope, sessionID: sid, ratingKey: key,
                                          durationMs: duration, startTimeMs: 2_500_000,
                                          viewCountAtStart: 0, policy: policy, now: 1000)
        let first = tracker.handle(.started, now: 1000)[0]
        _ = tracker.acknowledge(commandID: first.id, ack: .ignore, now: 1000)
        let scrobble = tracker.refetchResult(viewCount: 0)[0]
        XCTAssertEqual(scrobble.kind, .scrobble)
        let snapshot = tracker.snapshot()
        let session = SyncSessionRecord(sessionID: sid, scope: scope, ratingKey: key,
                                        state: .active, snapshot: snapshot, updatedAt: 1000)
        let scrobbleRow = OutboxRow(rowID: "crash-scrobble", sessionID: sid, scope: scope,
                                    ratingKey: key, kind: .scrobble, status: .sending,
                                    payload: .explicit, mayComplete: false, explicit: false,
                                    offline: false, eventEpoch: 1000, commandID: scrobble.id,
                                    base: ServerWatchBase(viewCount: 0), attempts: 0,
                                    sentAt: 1000, createdAt: 1000, updatedAt: 1000)
        var store = try SQLiteSyncStore(path: appliedPath)
        _ = try await store.commit(SyncCommit(upsertSessions: [session], upsertRows: [scrobbleRow]))
        await appliedTransport.setItem(key, viewCount: 1, lastViewedAt: 5_000)
        await store.close()

        store = try SQLiteSyncStore(path: appliedPath)
        var engine = SyncEngine(store: store, transportProvider: { _ in appliedTransport }, random: { 0.5 })
        await engine.activateScope(scope, now: 2000)
        await engine.recover(scope: scope, now: 2000)
        let recoveredRows = try await store.rows(scope: scope)
        XCTAssertEqual(recoveredRows.map(\.kind), [.refetch])
        await engine.step(now: 2000)
        await engine.step(now: 2010)

        let itemA = await appliedTransport.item(key)
        XCTAssertEqual(itemA.viewCount, 1, "the committed scrobble was confirmed, never retried")
        let setACount = await appliedTransport.setWatchedCallCount()
        XCTAssertEqual(setACount, 0, "never blindly retry a persisted sending scrobble")
        let rowsA = try await store.rows(scope: scope)
        XCTAssertTrue(rowsA.isEmpty)
        let historyA = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(historyA.filter { $0.event == .completed }.count, 1)
        await store.close()

        // --- Case B: the scrobble did not commit — one retry, still exactly one. ---
        let unappliedPath = makeTempDatabasePath()
        let unappliedTransport = ScriptedTransport()
        let storeB = try SQLiteSyncStore(path: unappliedPath)
        _ = try await storeB.commit(SyncCommit(upsertSessions: [session], upsertRows: [scrobbleRow]))
        let engineB = SyncEngine(store: storeB, transportProvider: { _ in unappliedTransport }, random: { 0.5 })
        await engineB.activateScope(scope, now: 2000)
        await engineB.recover(scope: scope, now: 2000)
        await engineB.step(now: 2000) // refetch confirms no completion → one scrobble row is sent
        let rowsB = try await storeB.rows(scope: scope)
        XCTAssertEqual(rowsB.map(\.kind), [.scrobble])
        XCTAssertEqual(rowsB.first?.status, .sentUnconfirmed)
        let setBCount = await unappliedTransport.setWatchedCallCount()
        XCTAssertEqual(setBCount, 1)
        await engineB.step(now: 2001) // settle confirms and deletes
        let rowsBAfter = try await storeB.rows(scope: scope)
        XCTAssertTrue(rowsBAfter.isEmpty)
        let itemB = await unappliedTransport.item(key)
        XCTAssertEqual(itemB.viewCount, 1, "exactly one completion effect after recovery")
        let setBAfterCount = await unappliedTransport.setWatchedCallCount()
        XCTAssertEqual(setBAfterCount, 1, "never two scrobbles")
        await storeB.close()
    }

    func testRestartWithPendingExplicitScrobbleFlushesAfterReopen() async throws {
        // Fix round M-A: an explicit intent persisted before quit/crash is not
        // orphaned when the database is reopened.
        let path = makeTempDatabasePath()
        let transport = ScriptedTransport()
        var store = try SQLiteSyncStore(path: path)
        var engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        await engine.activateScope(scope, now: 1010)
        await engine.enqueueExplicit([.markWatched(key, snapshot: nil)], scope: scope, now: 1000)
        let queued = try await store.rows(scope: scope)
        XCTAssertEqual(queued.map(\.kind), [.scrobble])
        XCTAssertNil(queued.first?.sessionID, "explicit rows have no playback session")
        XCTAssertEqual(queued.first?.status, .pending)
        await store.close()

        // Crash before the send; reopen the same database file.
        store = try SQLiteSyncStore(path: path)
        engine = SyncEngine(store: store, transportProvider: { _ in transport }, random: { 0.5 })
        await engine.activateScope(scope, now: 2000)
        await engine.recover(scope: scope, now: 2000)
        let recovered = try await store.rows(scope: scope)
        XCTAssertEqual(recovered.map(\.kind), [.scrobble],
                       "pending explicit rows are not orphaned on reopen")
        await engine.step(now: 2000)
        await engine.step(now: 2002)

        let rows = try await store.rows(scope: scope)
        XCTAssertTrue(rows.isEmpty)
        let setCount = await transport.setWatchedCallCount()
        XCTAssertEqual(setCount, 1, "sent exactly once after reopen")
        let item = await transport.item(key)
        XCTAssertEqual(item.viewCount, 1)
        let history = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(history.filter { $0.event == .markedWatched }.count, 1)
        let mirror = try await store.mirror(scope: scope, ratingKey: key)
        XCTAssertFalse(mirror?.pending ?? true)
        XCTAssertEqual(mirror?.watched, true)
        await store.close()
    }
}

/// Minimal scripted PMS double for the SQLite integration tests (mirrors the
/// SyncKitTests `ScriptedTransport` rules needed by these scenarios).
actor ScriptedTransport: SyncTransport {
    private var items: [String: (viewCount: Int, viewOffsetMs: Int?, lastViewedAt: Int?)] = [:]
    private var calls: [String] = []
    private var establishedSessions: Set<UUID> = []
    private var completedSessions: Set<UUID> = []
    private var thresholdPercent = 95
    private var clock = 10_000

    func setItem(_ ratingKey: String, viewCount: Int, viewOffsetMs: Int? = nil, lastViewedAt: Int? = nil) {
        items[ratingKey] = (viewCount, viewOffsetMs, lastViewedAt)
    }

    func item(_ ratingKey: String) -> (viewCount: Int, viewOffsetMs: Int?, lastViewedAt: Int?) {
        items[ratingKey] ?? (0, nil, nil)
    }

    func allCalls() -> [String] { calls }
    func timelineCallCount() -> Int { calls.filter { $0 == "timeline" }.count }
    func setWatchedCallCount() -> Int { calls.filter { $0 == "setWatched" }.count }
    func fetchCallCount() -> Int { calls.filter { $0 == "fetch" }.count }

    func sendTimeline(_ report: TimelineReport, sessionID: UUID) async throws -> TimelineAck {
        calls.append("timeline")
        var item = items[report.ratingKey] ?? (0, nil, nil)
        clock += 1
        let pastThreshold = report.durationMs > 0 && report.timeMs > 0
            && report.timeMs * 100 >= report.durationMs * thresholdPercent
        switch report.state {
        case "playing" where pastThreshold:
            if completedSessions.contains(sessionID) {
                items[report.ratingKey] = item
                return .complete(viewCount: item.viewCount)
            }
            if !establishedSessions.contains(sessionID) {
                items[report.ratingKey] = item
                return .ignore
            }
            item.viewCount += 1
            item.viewOffsetMs = nil
            item.lastViewedAt = clock
            completedSessions.insert(sessionID)
            items[report.ratingKey] = item
            return .complete(viewCount: item.viewCount)
        case "playing":
            establishedSessions.insert(sessionID)
            item.viewOffsetMs = report.timeMs
            item.lastViewedAt = clock
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        case "stopped":
            if report.timeMs >= 120_000, report.durationMs == 0 || report.timeMs * 100 < report.durationMs * 97 {
                item.viewOffsetMs = report.timeMs
                item.lastViewedAt = clock
            }
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        default:
            if report.timeMs > 0 {
                item.viewOffsetMs = report.timeMs
                item.lastViewedAt = clock
            }
            items[report.ratingKey] = item
            return .progress(viewCount: item.viewCount, viewOffset: item.viewOffsetMs)
        }
    }

    func fetchWatchState(ratingKey: String) async throws -> PlexWatchState {
        calls.append("fetch")
        let item = items[ratingKey] ?? (0, nil, nil)
        return PlexWatchState(viewCount: item.viewCount, viewOffsetMs: item.viewOffsetMs,
                              lastViewedAt: item.lastViewedAt, durationMs: nil, mediaType: "episode")
    }

    func setWatched(ratingKey: String, watched: Bool) async throws {
        calls.append("setWatched")
        var item = items[ratingKey] ?? (0, nil, nil)
        clock += 1
        if watched {
            item.viewCount += 1
            item.viewOffsetMs = nil
            item.lastViewedAt = clock
        } else {
            item.viewCount = 0
            item.viewOffsetMs = nil
            item.lastViewedAt = nil
        }
        items[ratingKey] = item
    }
}
