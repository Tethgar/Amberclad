import XCTest
@testable import SyncKit
@testable import PlexKit

/// Phase 4 Step 4: explicit-intent no-op / dedupe rules, base capture,
/// optimistic mirror, leaf expansion and history snapshot projection.
final class ExplicitIntentPlannerTests: XCTestCase {
    private typealias D = EngineTestDefaults
    private let scope = EngineTestDefaults.scope

    // MARK: - No-op / dedupe rules

    func testMarkWatchedOnServerWatchedIsNoOp() {
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true,
                                                  context: ExplicitIntentContext(serverViewCount: 1)), .noOp)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true,
                                                  context: ExplicitIntentContext(serverViewCount: 3)), .noOp)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true,
                                                  context: ExplicitIntentContext(serverViewCount: 0)), .enqueue)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true,
                                                  context: ExplicitIntentContext(serverViewCount: nil)), .enqueue)
    }

    func testMarkUnwatchedOnServerUnwatchedIsNoOp() {
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false,
                                                  context: ExplicitIntentContext(serverViewCount: 0)), .noOp)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false,
                                                  context: ExplicitIntentContext(serverViewCount: nil)), .noOp)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false,
                                                  context: ExplicitIntentContext(serverViewCount: 1)), .enqueue)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false,
                                                  context: ExplicitIntentContext(serverViewCount: 2)), .enqueue)
    }

    func testPendingOppositeIntentAlwaysEnqueues() {
        // Mark watched while an unscrobble is pending reverses it (even though the server says watched).
        let reverseToWatched = ExplicitIntentContext(serverViewCount: 1, pendingKind: .unscrobble,
                                                     pendingBaseViewCount: 1)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true, context: reverseToWatched), .enqueue)
        // Mark unwatched while a scrobble is pending reverses it.
        let reverseToUnwatched = ExplicitIntentContext(serverViewCount: 0, pendingKind: .scrobble,
                                                       pendingBaseViewCount: 0)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false, context: reverseToUnwatched), .enqueue)
    }

    func testPendingBaseOverridesServerCache() {
        // "Mark Watched on server-watched is a no-op unless base says unwatched."
        let staleWatched = ExplicitIntentContext(serverViewCount: 1, pendingKind: .scrobble,
                                                 pendingBaseViewCount: 0)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true, context: staleWatched), .enqueue)
        let staleUnwatched = ExplicitIntentContext(serverViewCount: 0, pendingKind: .unscrobble,
                                                   pendingBaseViewCount: 1)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: false, context: staleUnwatched), .enqueue)
        // Same pending intent is folded by the coalescer (still enqueue, never a second row).
        let sameIntent = ExplicitIntentContext(serverViewCount: 0, pendingKind: .scrobble,
                                               pendingBaseViewCount: 0)
        XCTAssertEqual(ExplicitIntentRules.decide(watched: true, context: sameIntent), .enqueue)
    }

    // MARK: - Base capture + optimistic mirror

    func testCaptureBaseAndOptimisticMirror() {
        let emptyBase = ExplicitIntentRules.captureBase(from: nil)
        XCTAssertEqual(emptyBase, ServerWatchBase(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil))

        let mirror = WatchStateRow(scope: scope, ratingKey: D.key, positionMs: 400_000, durationMs: D.duration,
                                   watched: false, playCount: 0, lastViewedAt: 900,
                                   serverWatched: false, serverPlayCount: 0,
                                   serverViewOffsetMs: 400_000, serverLastViewedAt: 900,
                                   serverSyncedAt: 950, localUpdatedAt: 950, source: .server,
                                   pending: false, title: "The Crossing")
        let base = ExplicitIntentRules.captureBase(from: mirror)
        XCTAssertEqual(base, ServerWatchBase(viewCount: 0, viewOffsetMs: 400_000, lastViewedAt: 900))

        let watched = ExplicitIntentRules.optimisticMirror(watched: true, base: base, now: 1000,
                                                           existing: mirror, snapshot: D.historyItem,
                                                           scope: scope, ratingKey: D.key)
        XCTAssertTrue(watched.watched)
        XCTAssertEqual(watched.playCount, 1)
        XCTAssertEqual(watched.lastViewedAt, 1000)
        XCTAssertEqual(watched.positionMs, 0)
        XCTAssertEqual(watched.source, .explicit)
        XCTAssertTrue(watched.pending)
        XCTAssertEqual(watched.localUpdatedAt, 1000)
        XCTAssertEqual(watched.title, "The Crossing")
        XCTAssertEqual(watched.episodeCode, "S2 · E18")

        let watchedBase = ServerWatchBase(viewCount: 2, viewOffsetMs: nil, lastViewedAt: 1500)
        let unwatched = ExplicitIntentRules.optimisticMirror(watched: false, base: watchedBase, now: 2000,
                                                             existing: watched, snapshot: nil,
                                                             scope: scope, ratingKey: D.key)
        XCTAssertFalse(unwatched.watched)
        XCTAssertEqual(unwatched.playCount, 0)
        XCTAssertNil(unwatched.lastViewedAt, "pending unscrobble clears lastViewedAt locally")
        XCTAssertEqual(unwatched.positionMs, 0)
        XCTAssertEqual(unwatched.source, .explicit)
        XCTAssertTrue(unwatched.pending)

        // With no existing mirror row and a snapshot, the optimistic row carries item metadata.
        let fresh = ExplicitIntentRules.optimisticMirror(watched: true, base: emptyBase, now: 1000,
                                                         existing: nil, snapshot: D.historyItem,
                                                         scope: scope, ratingKey: D.key)
        XCTAssertEqual(fresh.title, "The Crossing")
        XCTAssertEqual(fresh.mediaType, "episode")
        XCTAssertEqual(fresh.durationMs, D.duration)
        XCTAssertEqual(fresh.source, .explicit)
        XCTAssertEqual(fresh.playCount, 1)
    }

    // MARK: - Leaf expansion

    func testLeavesFiltersEpisodesFromChildren() throws {
        let json = """
        {"MediaContainer":{"Metadata":[
          {"ratingKey":"469","type":"show","title":"Star Trek: Enterprise"},
          {"ratingKey":"1124","type":"season","title":"Season 2"},
          {"ratingKey":"1142","type":"episode","title":"The Crossing"},
          {"ratingKey":"1143","type":"episode","title":"Judgment"},
          {"ratingKey":"20082","type":"movie","title":"Ray Gunn"},
          {"ratingKey":"1142","type":"episode","title":"The Crossing"}
        ],"Directory":[{"key":"/library/metadata/469/children","title":"All episodes","type":"directory"}]}}
        """
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8))
        let children = response.container.metadata ?? []
        let leaves = WatchIntentPlanner.leaves(from: children)
        XCTAssertEqual(leaves.map(\.ratingKey), ["1142", "1143", "1142"],
                       "only episodes are watchable leaves; order is preserved")
        XCTAssertTrue(leaves.allSatisfy { $0.type == "episode" })

        // Bulk intents expand to leaves, and the episode snapshot feeds history.
        let batch = leaves.map { WatchIntent.markWatched($0.ratingKey, snapshot: HistoryItemSnapshot($0)) }
        XCTAssertEqual(batch.map(\.ratingKey), ["1142", "1143", "1142"])
        XCTAssertTrue(batch.allSatisfy { $0.watched })
        let snapshot = try XCTUnwrap(batch.first?.snapshot)
        XCTAssertEqual(snapshot.ratingKey, "1142")
        XCTAssertEqual(snapshot.title, "The Crossing")
        XCTAssertEqual(snapshot.mediaType, "episode")
        XCTAssertNil(snapshot.durationMs, "the synthetic child carries no duration")
    }

    func testWatchIntentAccessorsAndHistorySnapshotFromMetadata() throws {
        let watched = WatchIntent.watched(ratingKey: "1142", snapshot: nil)
        XCTAssertTrue(watched.watched)
        XCTAssertEqual(watched.ratingKey, "1142")
        XCTAssertNil(watched.snapshot)
        let unwatched = WatchIntent.markUnwatched("20082")
        XCTAssertFalse(unwatched.watched)
        XCTAssertEqual(unwatched.ratingKey, "20082")
        XCTAssertEqual(WatchIntent.markWatched("1", snapshot: D.historyItem).snapshot, D.historyItem)

        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"1142","type":"episode","title":"The Crossing",
          "grandparentTitle":"Star Trek: Enterprise","parentIndex":2,"index":18,
          "thumb":"/library/metadata/1425/thumb","duration":2573627}]}}
        """
        let metadata = try XCTUnwrap(PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8))
            .container.metadata?.first)
        let snapshot = HistoryItemSnapshot(metadata)
        XCTAssertEqual(snapshot.ratingKey, "1142")
        XCTAssertEqual(snapshot.mediaType, "episode")
        XCTAssertEqual(snapshot.title, "The Crossing")
        XCTAssertEqual(snapshot.seriesTitle, "Star Trek: Enterprise")
        XCTAssertEqual(snapshot.episodeCode, "S2 · E18")
        XCTAssertEqual(snapshot.artworkKey, "/library/metadata/1425/thumb")
        XCTAssertEqual(snapshot.durationMs, 2_573_627)
    }
}
