import XCTest
@testable import SyncKit

/// Phase 4 Step 2: local history merge, clear-as-tombstone, and the
/// in-memory store's scoping/seq/atomicity semantics.
final class HistoryLogTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")
    private let otherScope = SyncScope(serverID: "server-2", userID: "123456787")

    private func entry(_ event: HistoryEvent, at occurredAt: Int, ratingKey: String = "1142",
                       sessionID: UUID? = nil, scope: SyncScope? = nil, id: Int64 = 0,
                       deletedAt: Int? = nil) -> HistoryEntry {
        HistoryEntry(id: id, sessionID: sessionID, scope: scope ?? self.scope, ratingKey: ratingKey,
                     mediaType: "episode", title: "The Crossing",
                     seriesTitle: "Star Trek: Enterprise", episodeCode: "S2 · E18",
                     artworkKey: "/library/metadata/1425/thumb", positionMs: 250_000,
                     durationMs: 2_573_627, event: event, occurredAt: occurredAt,
                     deletedAt: deletedAt)
    }

    func testMergeOrdersServerAndLocalWithoutDuplicates() {
        let local = [
            entry(.stopped, at: 50, ratingKey: "1142", id: 1),
            entry(.completed, at: 100, ratingKey: "1142", id: 2),
        ]
        let server = [
            // Duplicate of the local completion (same key/event/time).
            entry(.completed, at: 100, ratingKey: "1142"),
            // Server-only entry synthesized from the mirror's last_viewed_at.
            entry(.markedWatched, at: 200, ratingKey: "20082"),
            // Another duplicate of the same local completion.
            entry(.completed, at: 100, ratingKey: "1142", id: 99),
            // Duplicate among server entries themselves.
            entry(.markedWatched, at: 200, ratingKey: "20082"),
        ]
        let merged = HistoryMerger.merge(local: local, server: server)
        XCTAssertEqual(merged.count, 3, "duplicates collapse; order is preserved")
        XCTAssertEqual(merged.map(\.occurredAt), [200, 100, 50], "newest first")
        XCTAssertEqual(merged.map(\.ratingKey), ["20082", "1142", "1142"])
        XCTAssertEqual(merged.map(\.event), [.markedWatched, .completed, .stopped])
        XCTAssertEqual(merged[1].id, 2, "local entry wins the duplicate tie")
        XCTAssertEqual(merged[1].title, "The Crossing")
        XCTAssertEqual(merged[1].seriesTitle, "Star Trek: Enterprise")
        XCTAssertEqual(merged[1].episodeCode, "S2 · E18")

        // Local tombstones hide matching entries from both sides.
        let cleared = [
            entry(.completed, at: 100, ratingKey: "1142", deletedAt: 900),
            entry(.stopped, at: 50, ratingKey: "1142", id: 1),
        ]
        let mergedCleared = HistoryMerger.merge(local: cleared, server: server)
        XCTAssertEqual(mergedCleared.map(\.occurredAt), [200, 50])
        XCTAssertFalse(mergedCleared.contains { $0.event == .completed })
    }

    func testClearWritesTombstones() async throws {
        let store = SyncInMemoryStore()
        let session = UUID()
        _ = try await store.commit(SyncCommit(history: [
            entry(.started, at: 10, sessionID: session),
            entry(.completed, at: 100, sessionID: session),
            entry(.markedWatched, at: 150, ratingKey: "20082"),
            entry(.completed, at: 200, ratingKey: "20082", scope: otherScope),
        ]))
        let visibleBefore = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        let allBefore = try await store.history(scope: scope, includeDeleted: true, limit: nil)
        XCTAssertEqual(visibleBefore.count, 3)
        XCTAssertEqual(allBefore.count, 3)

        try await store.clearHistory(scope: scope, now: 5000)
        let visible = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertTrue(visible.isEmpty, "cleared history is hidden from the visible list")
        let all = try await store.history(scope: scope, includeDeleted: true, limit: nil)
        XCTAssertEqual(all.count, 3, "rows are tombstoned, not deleted")
        XCTAssertTrue(all.allSatisfy { $0.deletedAt == 5000 })
        XCTAssertTrue(all.allSatisfy { ["1142", "20082"].contains($0.ratingKey) })

        // Other scopes are untouched.
        let other = try await store.history(scope: otherScope, includeDeleted: true, limit: nil)
        XCTAssertEqual(other.count, 1)
        XCTAssertNil(other[0].deletedAt)

        // Clearing again is idempotent (original tombstone time kept).
        try await store.clearHistory(scope: scope, now: 9000)
        let again = try await store.history(scope: scope, includeDeleted: true, limit: nil)
        XCTAssertTrue(again.allSatisfy { $0.deletedAt == 5000 })

        // Clearing history never creates outbox rows or touches the mirror.
        let scopedRows = try await store.rows(scope: scope)
        let otherRows = try await store.rows(scope: otherScope)
        let mirrorRows = try await store.mirrorRows(scope: scope)
        XCTAssertTrue(scopedRows.isEmpty)
        XCTAssertTrue(otherRows.isEmpty)
        XCTAssertTrue(mirrorRows.isEmpty)
    }

    func testDeleteTombstonesSingleEntryAndLimitApplies() async throws {
        let store = SyncInMemoryStore()
        _ = try await store.commit(SyncCommit(history: [
            entry(.started, at: 10),
            entry(.completed, at: 100),
            entry(.markedWatched, at: 150, ratingKey: "20082"),
        ]))
        let all = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(all.map(\.occurredAt), [150, 100, 10])
        XCTAssertTrue(all.allSatisfy { $0.id != 0 }, "store assigns ids")

        // Limit returns the newest entries.
        let limited = try await store.history(scope: scope, includeDeleted: false, limit: 2)
        XCTAssertEqual(limited.map(\.occurredAt), [150, 100])
        let zeroLimit = try await store.history(scope: scope, includeDeleted: false, limit: 0)
        XCTAssertTrue(zeroLimit.isEmpty)

        let completed = try XCTUnwrap(all.first { $0.event == .completed })
        try await store.deleteHistory(scope: scope, id: completed.id, now: 700)
        let remaining = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(remaining.map(\.occurredAt), [150, 10])
        let tombstones = try await store.history(scope: scope, includeDeleted: true, limit: nil)
        XCTAssertEqual(tombstones.first { $0.id == completed.id }?.deletedAt, 700)

        // Deleting with the wrong scope does nothing.
        let marked = try XCTUnwrap(remaining.first { $0.event == .markedWatched })
        try await store.deleteHistory(scope: otherScope, id: marked.id, now: 701)
        let stillVisible = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertNotNil(stillVisible.first { $0.id == marked.id })
        let otherHistory = try await store.history(scope: otherScope, includeDeleted: true, limit: nil)
        XCTAssertTrue(otherHistory.isEmpty, "history is scope-isolated")
    }

    func testCompletedRecordedAtMostOncePerSessionInStore() async throws {
        let store = SyncInMemoryStore()
        let session = UUID()
        _ = try await store.commit(SyncCommit(history: [entry(.completed, at: 100, sessionID: session)]))
        _ = try await store.commit(SyncCommit(history: [entry(.completed, at: 101, sessionID: session)]))
        let entries = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        let completed = entries.filter { $0.event == .completed }
        XCTAssertEqual(completed.count, 1, "the unique index allows one completed event per session")
        XCTAssertEqual(completed[0].occurredAt, 100)

        // Sessionless explicit marks are not constrained by the unique index.
        _ = try await store.commit(SyncCommit(history: [
            entry(.markedWatched, at: 200),
            entry(.markedWatched, at: 300),
        ]))
        let after = try await store.history(scope: scope, includeDeleted: false, limit: nil)
        XCTAssertEqual(after.count, 3)
    }

    func testInMemoryStoreAssignsPerScopeSeqIsolatesScopesAndCopiesForRestart() async throws {
        let store = SyncInMemoryStore()
        let rowA = OutboxRow(scope: scope, ratingKey: "1142", kind: .timeline, payload: .explicit,
                             eventEpoch: 1, commandID: 1, createdAt: 1, updatedAt: 1)
        let rowB = OutboxRow(scope: scope, ratingKey: "20082", kind: .scrobble, payload: .explicit,
                             explicit: true, eventEpoch: 2, commandID: 2, createdAt: 2, updatedAt: 2)
        let rowOther = OutboxRow(scope: otherScope, ratingKey: "1142", kind: .timeline,
                                 payload: .refetch, eventEpoch: 3, commandID: 3, createdAt: 3,
                                 updatedAt: 3)
        let result = try await store.commit(SyncCommit(upsertRows: [rowA, rowB, rowOther]))
        XCTAssertEqual(result.insertedRows.map(\.seq), [1, 2, 1], "seq is monotonic per scope")
        let scoped = try await store.rows(scope: scope)
        XCTAssertEqual(scoped.map(\.rowID), [rowA.rowID, rowB.rowID])
        let scopedOther = try await store.rows(scope: otherScope)
        XCTAssertEqual(scopedOther.map(\.rowID), [rowOther.rowID])

        // Updating an existing row keeps its store-assigned seq.
        var updated = rowA
        updated.status = .sending
        let updateResult = try await store.commit(SyncCommit(upsertRows: [updated]))
        XCTAssertTrue(updateResult.insertedRows.isEmpty)
        let afterUpdate = try await store.rows(scope: scope)
        XCTAssertEqual(afterUpdate.first?.seq, 1)
        XCTAssertEqual(afterUpdate.first?.status, .sending)

        // Mirror + pending clear in one commit; scoped reads.
        var mirrorRow = WatchStateRow(scope: scope, ratingKey: "1142", positionMs: 1_000,
                                      pending: true, title: "The Crossing")
        _ = try await store.commit(SyncCommit(upsertMirror: [mirrorRow]))
        let pendingMirror = try await store.mirror(scope: scope, ratingKey: "1142")
        XCTAssertEqual(pendingMirror?.pending, true)
        let otherMirror = try await store.mirror(scope: otherScope, ratingKey: "1142")
        XCTAssertNil(otherMirror)
        mirrorRow.pending = false
        _ = try await store.commit(SyncCommit(
            clearMirrorPending: [WatchStateKey(scope: scope, ratingKey: "1142")]
        ))
        let clearedMirror = try await store.mirror(scope: scope, ratingKey: "1142")
        XCTAssertEqual(clearedMirror?.pending, false)
        XCTAssertEqual(clearedMirror?.positionMs, 1_000)

        // Sessions are scope-filtered.
        let snapshot = PlaybackSyncTracker(scope: scope, ratingKey: "1142", durationMs: 1_000,
                                           startTimeMs: 0, viewCountAtStart: 0,
                                           policy: WatchPolicy(), now: 0).snapshot()
        let sessionA = SyncSessionRecord(sessionID: UUID(), scope: scope, ratingKey: "1142",
                                         state: .active, snapshot: snapshot, updatedAt: 10)
        let sessionOther = SyncSessionRecord(sessionID: UUID(), scope: otherScope,
                                             ratingKey: "1142", state: .active, snapshot: snapshot,
                                             updatedAt: 20)
        _ = try await store.commit(SyncCommit(upsertSessions: [sessionA, sessionOther]))
        let sessions = try await store.loadSessions(scope: scope)
        XCTAssertEqual(sessions.map(\.sessionID), [sessionA.sessionID])

        // A restarted copy sees committed state and diverges independently.
        let restarted = await store.copyForRestart()
        _ = try await store.commit(SyncCommit(deleteRowIDs: [rowA.rowID]))
        let originalAfterDelete = try await store.rows(scope: scope)
        let copyRows = try await restarted.rows(scope: scope)
        XCTAssertEqual(originalAfterDelete.count, 1)
        XCTAssertEqual(copyRows.count, 2)
        let copyMirror = try await restarted.mirror(scope: scope, ratingKey: "1142")
        XCTAssertEqual(copyMirror?.positionMs, 1_000)
        let copySessions = try await restarted.loadSessions(scope: scope)
        XCTAssertEqual(copySessions.count, 1)

        // The restarted store's seq continues monotonically per scope.
        let rowC = OutboxRow(scope: scope, ratingKey: "1142", kind: .timeline, payload: .explicit,
                             eventEpoch: 4, commandID: 4, createdAt: 4, updatedAt: 4)
        let next = try await restarted.commit(SyncCommit(upsertRows: [rowC]))
        XCTAssertEqual(next.insertedRows.map(\.seq), [3])
    }
}
