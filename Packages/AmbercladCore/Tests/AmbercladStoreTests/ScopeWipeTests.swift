import XCTest
@testable import AmbercladStore
import SyncKit
import PlexKit

/// Phase 4 Wave B Step 10: `SQLiteSyncStore.wipeScope` deletes every row for
/// one `(server, user)` scope in a single transaction and leaves every other
/// scope byte-for-byte intact.
final class ScopeWipeTests: XCTestCase {
    private let scopeA = SyncScope(serverID: "server-1", userID: "123456787")
    private let scopeB = SyncScope(serverID: "server-2", userID: "123456787")
    private let scopeOtherUser = SyncScope(serverID: "server-1", userID: "9999999")

    private func makeTempDatabasePath() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-wipe-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("amberclad.sqlite").path
    }

    private func tracker(_ scope: SyncScope, sessionID: UUID) -> SyncSessionRecord {
        let tracker = PlaybackSyncTracker(scope: scope, sessionID: sessionID, ratingKey: "1142",
                                          durationMs: 2_573_627, startTimeMs: 250_000,
                                          viewCountAtStart: 0, policy: WatchPolicy(), now: 100)
        return SyncSessionRecord(sessionID: sessionID, scope: scope, ratingKey: "1142",
                                 state: .active, snapshot: tracker.snapshot(), updatedAt: 100)
    }

    private func row(_ rowID: String, scope: SyncScope, kind: OutboxRow.Kind = .timeline,
                     status: OutboxRow.Status = .pending) -> OutboxRow {
        OutboxRow(rowID: rowID, scope: scope, ratingKey: "1142", kind: kind, status: status,
                  payload: .timeline(TimelineReport(ratingKey: "1142", state: "playing",
                                                    timeMs: 250_000, durationMs: 2_573_627,
                                                    updated: 100, offline: false)),
                  explicit: kind == .scrobble || kind == .unscrobble, eventEpoch: 100,
                  commandID: 1, createdAt: 100, updatedAt: 100)
    }

    private func mirror(_ scope: SyncScope, ratingKey: String = "1142",
                        title: String = "The Crossing") -> WatchStateRow {
        WatchStateRow(scope: scope, ratingKey: ratingKey, positionMs: 250_000,
                      durationMs: 2_573_627, watched: false, playCount: 0,
                      lastViewedAt: 100, serverWatched: false, serverPlayCount: 0,
                      serverViewOffsetMs: 250_000, serverLastViewedAt: 100,
                      serverSyncedAt: 100, localUpdatedAt: 100, source: .playback,
                      pending: true, title: title)
    }

    private func history(_ event: HistoryEvent, scope: SyncScope, at: Int,
                         sessionID: UUID? = nil) -> HistoryEntry {
        HistoryEntry(sessionID: sessionID, scope: scope, ratingKey: "1142",
                     mediaType: "episode", title: "The Crossing", event: event,
                     occurredAt: at)
    }

    func testWipeScopeDeletesOnlyThatScopeAndReturnsCounts() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let sessionA1 = UUID()
        let sessionA2 = UUID()
        let sessionB = UUID()
        let sessionOtherUser = UUID()

        // Scope A: 2 sessions, 3 rows, 2 mirror rows, 3 history entries.
        _ = try await store.commit(SyncCommit(
            upsertSessions: [tracker(scopeA, sessionID: sessionA1),
                             tracker(scopeA, sessionID: sessionA2)],
            upsertRows: [row("a1", scope: scopeA), row("a2", scope: scopeA, kind: .scrobble),
                         row("a3", scope: scopeA, status: .failed)],
            upsertMirror: [mirror(scopeA, ratingKey: "1142"), mirror(scopeA, ratingKey: "20082")],
            history: [history(.started, scope: scopeA, at: 100, sessionID: sessionA1),
                      history(.stopped, scope: scopeA, at: 200, sessionID: sessionA1),
                      history(.markedWatched, scope: scopeA, at: 300)]
        ))
        // Scope B: 1 session, 1 row, 1 mirror row, 2 history entries (one tombstoned).
        _ = try await store.commit(SyncCommit(
            upsertSessions: [tracker(scopeB, sessionID: sessionB)],
            upsertRows: [row("b1", scope: scopeB)],
            upsertMirror: [mirror(scopeB, title: "Other Server")],
            history: [history(.started, scope: scopeB, at: 100, sessionID: sessionB),
                      history(.completed, scope: scopeB, at: 200, sessionID: sessionB)]
        ))
        let bVisible = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        let bCompleted = try XCTUnwrap(bVisible.first { $0.event == .completed })
        try await store.deleteHistory(scope: scopeB, id: bCompleted.id, now: 250)
        // Same server, different Plex Home user: must also survive.
        _ = try await store.commit(SyncCommit(
            upsertSessions: [tracker(scopeOtherUser, sessionID: sessionOtherUser)],
            upsertRows: [row("u1", scope: scopeOtherUser)],
            upsertMirror: [mirror(scopeOtherUser, title: "Other User")],
            history: [history(.started, scope: scopeOtherUser, at: 100,
                              sessionID: sessionOtherUser)]
        ))

        // Wipe A.
        let result = try await store.wipeScope(scopeA)
        XCTAssertEqual(result, ScopeWipeResult(scope: scopeA, sessions: 2, rows: 3,
                                               mirrorRows: 2, history: 3))

        // A is completely gone (including history tombstones would be, if any).
        let sessionsA = try await store.loadSessions(scope: scopeA)
        let rowsA = try await store.rows(scope: scopeA)
        let mirrorA = try await store.mirrorRows(scope: scopeA)
        let historyA = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        XCTAssertTrue(sessionsA.isEmpty)
        XCTAssertTrue(rowsA.isEmpty)
        XCTAssertTrue(mirrorA.isEmpty)
        XCTAssertTrue(historyA.isEmpty)

        // B and the other user on the same server are untouched.
        let sessionsB = try await store.loadSessions(scope: scopeB)
        XCTAssertEqual(sessionsB.map(\.sessionID), [sessionB])
        let rowsB = try await store.rows(scope: scopeB)
        XCTAssertEqual(rowsB.map(\.rowID), ["b1"])
        let mirrorB = try await store.mirrorRows(scope: scopeB)
        XCTAssertEqual(mirrorB.map(\.title), ["Other Server"])
        let historyB = try await store.history(scope: scopeB, includeDeleted: true, limit: nil)
        XCTAssertEqual(historyB.count, 2)
        XCTAssertEqual(historyB.filter { $0.deletedAt != nil }.count, 1,
                       "B's own tombstone survives")

        let sessionsOther = try await store.loadSessions(scope: scopeOtherUser)
        XCTAssertEqual(sessionsOther.map(\.sessionID), [sessionOtherUser])
        let rowsOther = try await store.rows(scope: scopeOtherUser)
        XCTAssertEqual(rowsOther.map(\.rowID), ["u1"])
        let mirrorOther = try await store.mirrorRows(scope: scopeOtherUser)
        XCTAssertEqual(mirrorOther.map(\.title), ["Other User"])
        let historyOther = try await store.history(scope: scopeOtherUser, includeDeleted: true,
                                                   limit: nil)
        XCTAssertEqual(historyOther.count, 1)

        // Idempotent: wiping the now-empty scope returns zeroed counts.
        let second = try await store.wipeScope(scopeA)
        XCTAssertEqual(second, ScopeWipeResult(scope: scopeA))

        // Durable across close/reopen; other scopes still intact.
        await store.close()
        let reopened = try SQLiteSyncStore(path: path)
        let sessionsAReopened = try await reopened.loadSessions(scope: scopeA)
        XCTAssertTrue(sessionsAReopened.isEmpty)
        let rowsBReopened = try await reopened.rows(scope: scopeB)
        XCTAssertEqual(rowsBReopened.map(\.rowID), ["b1"])
        let sessionsBReopened = try await reopened.loadSessions(scope: scopeB)
        XCTAssertEqual(sessionsBReopened.map(\.sessionID), [sessionB])
        await reopened.close()
    }
}
