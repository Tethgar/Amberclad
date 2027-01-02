import XCTest
@testable import SyncKit
import PlexKit

/// Phase 4 Step 2: read-path precedence between server state, the local
/// mirror, pending intents and the active playhead.
final class WatchStateMergeTests: XCTestCase {
    private let scope = SyncScope(serverID: "server-1", userID: "123456787")

    private func server(viewCount: Int? = nil, viewOffsetMs: Int? = nil, lastViewedAt: Int? = nil,
                        durationMs: Int? = 2_573_627) -> PlexWatchState {
        PlexWatchState(viewCount: viewCount, viewOffsetMs: viewOffsetMs, lastViewedAt: lastViewedAt,
                       durationMs: durationMs, mediaType: "episode")
    }

    private func local(positionMs: Int = 0, watched: Bool = false, playCount: Int = 0,
                       lastViewedAt: Int? = nil, pending: Bool = false,
                       source: WatchStateSource = .playback,
                       serverWatched: Bool? = nil, serverPlayCount: Int? = nil,
                       serverViewOffsetMs: Int? = nil,
                       serverLastViewedAt: Int? = nil) -> WatchStateRow {
        WatchStateRow(scope: scope, ratingKey: "1142", positionMs: positionMs, durationMs: 2_573_627,
                      watched: watched, playCount: playCount, lastViewedAt: lastViewedAt,
                      serverWatched: serverWatched, serverPlayCount: serverPlayCount,
                      serverViewOffsetMs: serverViewOffsetMs,
                      serverLastViewedAt: serverLastViewedAt, localUpdatedAt: 1_700_000_000,
                      source: source, pending: pending, title: "The Crossing")
    }

    func testServerWinsWithoutPendingLocalMutation() {
        let state = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 600_000, lastViewedAt: 1_700_000_000),
            local: local(positionMs: 30_000, watched: true, playCount: 2,
                         lastViewedAt: 1_600_000_000, pending: false),
            hasPendingLocal: false,
            activePlayheadMs: nil
        )
        XCTAssertFalse(state.watched, "server says unwatched; local mirror is stale")
        XCTAssertEqual(state.playCount, 0)
        XCTAssertEqual(state.positionMs, 600_000, "server resume position wins without pending work")
        XCTAssertEqual(state.lastViewedAt, 1_700_000_000)
        XCTAssertFalse(state.isLocalOnlyPosition)
        XCTAssertEqual(state.positionSource, .server)
    }

    func testPendingExplicitWinsForWatched() {
        let pendingWatched = WatchStateRow(
            scope: scope, ratingKey: "1142", positionMs: 0, watched: true, playCount: 1,
            lastViewedAt: 1_700_000_500, localUpdatedAt: 1_700_000_500, source: .explicit,
            pending: true
        )
        let pending = WatchStateMerge.effective(
            server: server(viewCount: 0, lastViewedAt: 1_699_000_000),
            local: pendingWatched, hasPendingLocal: true, activePlayheadMs: nil
        )
        XCTAssertTrue(pending.watched, "pending mark-watched wins over the server's unwatched state")
        XCTAssertEqual(pending.playCount, 1)
        XCTAssertEqual(pending.lastViewedAt, 1_700_000_500)

        // Once the intent is settled the server wins (here: it confirmed).
        let settled = WatchStateMerge.effective(
            server: server(viewCount: 1, lastViewedAt: 1_700_000_500),
            local: pendingWatched, hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertTrue(settled.watched)
        XCTAssertEqual(settled.playCount, 1)

        // A local row whose mutation is no longer pending never overrides the server.
        let staleExplicit = WatchStateMerge.effective(
            server: server(viewCount: 0),
            local: local(watched: true, playCount: 1, pending: true, source: .explicit),
            hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertFalse(staleExplicit.watched)
        XCTAssertEqual(staleExplicit.playCount, 0)
    }

    func testPendingExplicitZeroPositionSuppressesStaleServerOffset() {
        let pendingWatched = local(positionMs: 0, watched: true, playCount: 1,
                                   pending: true, source: .explicit)
        let watched = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: pendingWatched, hasPendingLocal: true, activePlayheadMs: nil
        )
        XCTAssertEqual(watched.positionMs, 0, "pending mark-watched means start at zero, not the stale server offset")
        XCTAssertEqual(watched.positionSource, .pendingLocal)

        let pendingUnwatched = local(positionMs: 0, watched: false, playCount: 0,
                                     pending: true, source: .explicit)
        let unwatched = WatchStateMerge.effective(
            server: server(viewCount: 1, viewOffsetMs: 60_000),
            local: pendingUnwatched, hasPendingLocal: true, activePlayheadMs: nil
        )
        XCTAssertEqual(unwatched.positionMs, 0, "pending unwatch also suppresses the stale resume offset")
        XCTAssertEqual(unwatched.positionSource, .pendingLocal)
    }

    func testPendingPositionWinsForResume() {
        let pending = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: local(positionMs: 300_000, pending: true, source: .playback),
            hasPendingLocal: true, activePlayheadMs: nil
        )
        XCTAssertEqual(pending.positionMs, 300_000, "pending local progress wins for resume")
        XCTAssertEqual(pending.positionSource, .pendingLocal)
        XCTAssertFalse(pending.isLocalOnlyPosition)
        XCTAssertFalse(pending.watched)
        XCTAssertEqual(pending.playCount, 0)

        // Without pending work the server position is authoritative again.
        let confirmed = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: local(positionMs: 300_000, source: .playback),
            hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertEqual(confirmed.positionMs, 60_000)
        XCTAssertEqual(confirmed.positionSource, .server)
        XCTAssertFalse(confirmed.isLocalOnlyPosition)
    }

    func testActivePlayheadNeverOverwritten() {
        let active = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: local(positionMs: 300_000, pending: true, source: .playback),
            hasPendingLocal: true, activePlayheadMs: 123_456
        )
        XCTAssertEqual(active.positionMs, 123_456, "active engine playhead is never overwritten")
        XCTAssertEqual(active.positionSource, .activeSession)
        XCTAssertFalse(active.isLocalOnlyPosition)

        let activeBehindServer = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: local(positionMs: 30_000),
            hasPendingLocal: false, activePlayheadMs: 90_000
        )
        XCTAssertEqual(activeBehindServer.positionMs, 90_000)
        XCTAssertEqual(activeBehindServer.positionSource, .activeSession)

        // A zero playhead never masks a real resume position.
        let zero = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: 60_000),
            local: nil, hasPendingLocal: false, activePlayheadMs: 0
        )
        XCTAssertEqual(zero.positionMs, 60_000)
        XCTAssertEqual(zero.positionSource, .server)
    }

    func testLocalOnlyShortStopFlagged() {
        let shortStop = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil),
            local: local(positionMs: 45_000, watched: false, playCount: 0, pending: false,
                         source: .playback),
            hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertEqual(shortStop.positionMs, 45_000, "short stop below the server floor stays local")
        XCTAssertTrue(shortStop.isLocalOnlyPosition, "must be labeled as local-only")
        XCTAssertEqual(shortStop.positionSource, .localOnly)
        XCTAssertFalse(shortStop.watched)

        // A watched item never resumes from a stale local position.
        let watched = WatchStateMerge.effective(
            server: server(viewCount: 1, viewOffsetMs: nil),
            local: local(positionMs: 45_000, watched: false, pending: false),
            hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertTrue(watched.watched)
        XCTAssertEqual(watched.positionMs, 0)
        XCTAssertFalse(watched.isLocalOnlyPosition)
        XCTAssertEqual(watched.positionSource, .server)

        // No local position at all: nothing to resume.
        let empty = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: nil),
            local: nil, hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertEqual(empty.positionMs, 0)
        XCTAssertFalse(empty.isLocalOnlyPosition)
        XCTAssertEqual(empty.positionSource, .server)
    }

    func testWatchedClearedByPendingUnscrobble() {
        let pendingUnscrobble = WatchStateRow(
            scope: scope, ratingKey: "1142", positionMs: 0, watched: false, playCount: 0,
            lastViewedAt: nil, serverWatched: true, serverPlayCount: 1, serverViewOffsetMs: nil,
            serverLastViewedAt: 1_700_000_000, localUpdatedAt: 1_700_000_600, source: .explicit,
            pending: true
        )
        let pending = WatchStateMerge.effective(
            server: server(viewCount: 3, viewOffsetMs: nil, lastViewedAt: 1_700_000_000),
            local: pendingUnscrobble, hasPendingLocal: true, activePlayheadMs: nil
        )
        XCTAssertFalse(pending.watched, "pending unscrobble clears watched")
        XCTAssertEqual(pending.playCount, 0)
        XCTAssertNil(pending.lastViewedAt, "unscrobble clears lastViewedAt locally until confirmed")
        XCTAssertEqual(pending.positionMs, 0)

        // After confirmation the server reports the cleared state too.
        let confirmed = WatchStateMerge.effective(
            server: server(viewCount: 0, viewOffsetMs: nil, lastViewedAt: nil),
            local: pendingUnscrobble, hasPendingLocal: false, activePlayheadMs: nil
        )
        XCTAssertFalse(confirmed.watched)
        XCTAssertEqual(confirmed.playCount, 0)
        XCTAssertNil(confirmed.lastViewedAt)
    }

    func testMissingServerReadFallsBackToMirrorServerCache() {
        let row = local(positionMs: 10_000, watched: true, playCount: 1, lastViewedAt: 100,
                        pending: false, serverWatched: true, serverPlayCount: 1,
                        serverViewOffsetMs: 200_000, serverLastViewedAt: 150)
        let state = WatchStateMerge.effective(server: nil, local: row, hasPendingLocal: false,
                                              activePlayheadMs: nil)
        XCTAssertTrue(state.watched)
        XCTAssertEqual(state.playCount, 1)
        XCTAssertEqual(state.positionMs, 200_000, "cached server offset is the baseline")
        XCTAssertEqual(state.lastViewedAt, 150)
        XCTAssertEqual(state.positionSource, .server)
        XCTAssertFalse(state.isLocalOnlyPosition)
    }
}
