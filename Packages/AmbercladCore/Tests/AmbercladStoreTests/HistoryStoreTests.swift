import XCTest
@testable import AmbercladStore
import SyncKit
import PlexKit

/// Phase 4 Step 5: local history in SQLite — completed-once-per-session,
/// scope-only tombstones, and no outbox rows from clearing history.
final class HistoryStoreTests: XCTestCase {
    private let scopeA = SyncScope(serverID: "server-1", userID: "123456787")
    private let scopeB = SyncScope(serverID: "server-2", userID: "123456787")

    private func makeTempDatabasePath() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amberclad-history-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory.appendingPathComponent("amberclad.sqlite").path
    }

    private func entry(_ event: HistoryEvent, at occurredAt: Int, scope: SyncScope? = nil,
                       ratingKey: String = "1142", sessionID: UUID? = nil,
                       title: String = "The Crossing") -> HistoryEntry {
        HistoryEntry(sessionID: sessionID, scope: scope ?? scopeA, ratingKey: ratingKey,
                     mediaType: "episode", title: title, seriesTitle: "Star Trek: Enterprise",
                     episodeCode: "S2 · E18", positionMs: 250_000, durationMs: 2_573_627,
                     event: event, occurredAt: occurredAt)
    }

    func testCompletedUniquePerSession() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let session = UUID()
        let otherSession = UUID()

        // The same session's completion is recorded at most once, even across commits.
        _ = try await store.commit(SyncCommit(history: [entry(.completed, at: 100, sessionID: session)]))
        _ = try await store.commit(SyncCommit(history: [entry(.completed, at: 101, sessionID: session)]))
        var completed = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
            .filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1, "unique partial index: one completed event per session")
        XCTAssertEqual(completed.first?.occurredAt, 100)

        // A different session gets its own completed row.
        _ = try await store.commit(SyncCommit(history: [entry(.completed, at: 200, sessionID: otherSession)]))
        completed = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
            .filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 2)
        XCTAssertEqual(Set(completed.compactMap(\.sessionID)), [session, otherSession])

        // Session-less events (explicit marks) are not constrained by the index.
        _ = try await store.commit(SyncCommit(history: [
            entry(.markedWatched, at: 300, ratingKey: "20082"),
            entry(.markedWatched, at: 301, ratingKey: "20082"),
        ]))
        let marks = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
            .filter { $0.event == .markedWatched }
        XCTAssertEqual(marks.count, 2)
        let all = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(all.map(\.occurredAt), [301, 300, 200, 100], "newest first")
        await store.close()
    }

    func testClearWritesTombstonesOnlyForScope() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        let session = UUID()
        _ = try await store.commit(SyncCommit(history: [
            entry(.started, at: 10, sessionID: session),
            entry(.completed, at: 100, sessionID: session),
            entry(.markedWatched, at: 150, ratingKey: "20082", title: "Ray Gunn"),
            entry(.completed, at: 200, scope: scopeB, ratingKey: "20082", title: "B"),
            entry(.started, at: 210, scope: scopeB, ratingKey: "30001", title: "B2"),
        ]))

        try await store.clearHistory(scope: scopeA, now: 5_000)

        let visibleA = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertTrue(visibleA.isEmpty, "cleared history is hidden")
        let allA = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        XCTAssertEqual(allA.count, 3, "rows are tombstoned, not deleted")
        XCTAssertTrue(allA.allSatisfy { $0.deletedAt == 5_000 })
        XCTAssertTrue(allA.allSatisfy { $0.scope == scopeA })

        // Scope B is completely untouched.
        let visibleB = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(visibleB.count, 2)
        XCTAssertTrue(visibleB.allSatisfy { $0.deletedAt == nil })
        let allB = try await store.history(scope: scopeB, includeDeleted: true, limit: nil)
        XCTAssertTrue(allB.allSatisfy { $0.deletedAt == nil })

        // Clearing again is idempotent: original tombstone time is kept.
        try await store.clearHistory(scope: scopeA, now: 9_000)
        let againA = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        XCTAssertTrue(againA.allSatisfy { $0.deletedAt == 5_000 })

        // Single-entry delete writes a tombstone for just that entry and scope.
        let target = try XCTUnwrap(visibleB.first { $0.event == .completed })
        try await store.deleteHistory(scope: scopeA, id: target.id, now: 9_100)
        let visibleBAfterWrongScope = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(visibleBAfterWrongScope.count, 2, "other scope cannot delete this entry")
        try await store.deleteHistory(scope: scopeB, id: target.id, now: 9_200)
        let visibleBAfter = try await store.history(scope: scopeB, includeDeleted: false, limit: nil)
        XCTAssertEqual(visibleBAfter.map(\.ratingKey), ["30001"])
        let allBAfter = try await store.history(scope: scopeB, includeDeleted: true, limit: nil)
        let tombstoned = try XCTUnwrap(allBAfter.first { $0.id == target.id })
        XCTAssertEqual(tombstoned.deletedAt, 9_200)
        XCTAssertEqual(allBAfter.filter { $0.deletedAt == nil }.count, 1)
        await store.close()
    }

    func testClearEmitsNoOutboxRow() async throws {
        let path = makeTempDatabasePath()
        let store = try SQLiteSyncStore(path: path)
        _ = try await store.commit(SyncCommit(history: [
            entry(.markedWatched, at: 100, ratingKey: "20082"),
            entry(.completed, at: 200, sessionID: UUID()),
        ]))
        let rowsBefore = try await store.rows(scope: scopeA)
        XCTAssertTrue(rowsBefore.isEmpty)

        try await store.clearHistory(scope: scopeA, now: 1_000)
        let rowsAfterClear = try await store.rows(scope: scopeA)
        XCTAssertEqual(rowsAfterClear, rowsBefore, "clearing history creates no outbox row")

        // With unrelated pending work present, clearing leaves the outbox exactly as it was.
        let pending = OutboxRow(scope: scopeA, ratingKey: "1142", kind: .scrobble,
                                status: .pending, payload: .explicit, explicit: true,
                                eventEpoch: 100, commandID: 1, createdAt: 100, updatedAt: 100)
        _ = try await store.commit(SyncCommit(upsertRows: [pending]))
        let rowsBeforeDelete = try await store.rows(scope: scopeA)
        let visible = try await store.history(scope: scopeA, includeDeleted: false, limit: nil)
        XCTAssertTrue(visible.isEmpty)
        let all = try await store.history(scope: scopeA, includeDeleted: true, limit: nil)
        let id = try XCTUnwrap(all.first?.id)
        try await store.deleteHistory(scope: scopeA, id: id, now: 2_000)
        let rowsAfterDelete = try await store.rows(scope: scopeA)
        XCTAssertEqual(rowsAfterDelete, rowsBeforeDelete, "deleting a history entry creates no outbox row")
        XCTAssertEqual(rowsAfterDelete.map(\.rowID), [pending.rowID])
        await store.close()
    }
}
