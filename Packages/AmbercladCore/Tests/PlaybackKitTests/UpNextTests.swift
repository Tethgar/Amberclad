import Foundation
import PlexKit
import XCTest
@testable import PlaybackKit

final class UpNextTests: XCTestCase {
    // MARK: - Fixture helpers

    private func metadata(_ object: [String: Any]) -> PlexMetadata {
        let data = try! JSONSerialization.data(withJSONObject: ["MediaContainer": ["Metadata": [object]]])
        return try! PlexJSON.decode(PlexMetadataResponse.self, from: data).container.metadata!.first!
    }

    private func episode(_ key: String, season: Int, index: Int, title: String? = nil,
                         show: String? = "Show One", showKey: String? = "show-1",
                         thumb: String? = nil, duration: Int? = nil) -> PlexMetadata {
        var object: [String: Any] = [
            "ratingKey": key, "type": "episode",
            "parentIndex": season, "index": index,
        ]
        if let title { object["title"] = title }
        if let show { object["grandparentTitle"] = show }
        if let showKey { object["grandparentRatingKey"] = showKey }
        if let thumb { object["thumb"] = thumb }
        if let duration { object["duration"] = duration }
        return metadata(object)
    }

    // MARK: - Next episode

    func testNextEpisodeWithinSeasonPicksLowestHigherIndex() {
        let e1 = episode("ep-1-1", season: 1, index: 1, title: "Pilot")
        let e2 = episode("ep-1-2", season: 1, index: 2, title: "Second",
                         thumb: "/library/metadata/ep-1-2/thumb/1", duration: 2_640_000)
        let e3 = episode("ep-1-3", season: 1, index: 3, title: "Third")
        let nextSeason = [episode("ep-2-1", season: 2, index: 1, title: "S2E1")]
        let season = [e3, e1, e2] // out of order on purpose

        let afterFirst = UpNextSelector.nextEpisode(
            after: e1, seasonChildren: season, nextSeasonChildren: nextSeason
        )
        XCTAssertEqual(afterFirst, UpNextItem(
            ratingKey: "ep-1-2",
            episodeTitle: "Second",
            showTitle: "Show One",
            episodeCode: "S1 · E2",
            thumbPath: "/library/metadata/ep-1-2/thumb/1",
            durationMs: 2_640_000,
            showRatingKey: "show-1"
        ))

        // Same-season successor beats the next season.
        let afterSecond = UpNextSelector.nextEpisode(
            after: e2, seasonChildren: season, nextSeasonChildren: nextSeason
        )
        XCTAssertEqual(afterSecond?.ratingKey, "ep-1-3")
        XCTAssertEqual(afterSecond?.episodeCode, "S1 · E3")

        // Non-episode children are skipped.
        let seasonEntry = metadata(["ratingKey": "season-1", "type": "season", "title": "Season 1"])
        let mixed = [e1, seasonEntry, e2, e3]
        XCTAssertEqual(
            UpNextSelector.nextEpisode(after: e1, seasonChildren: mixed, nextSeasonChildren: [])?.ratingKey,
            "ep-1-2"
        )
    }

    func testLastEpisodeOfSeasonRollsToNextSeasonInOrder() {
        let e3 = episode("ep-1-3", season: 1, index: 3, title: "Third")
        let season1 = [episode("ep-1-1", season: 1, index: 1, title: "Pilot"), e3]
        let special = episode("ep-0-1", season: 0, index: 1, title: "Special")
        let s2e1 = episode("ep-2-1", season: 2, index: 1, title: "Return", show: nil)
        let s2e2 = episode("ep-2-2", season: 2, index: 2, title: "Two")
        let nextSeason = [s2e2, special, s2e1]

        let next = UpNextSelector.nextEpisode(
            after: e3, seasonChildren: season1, nextSeasonChildren: nextSeason
        )
        XCTAssertEqual(next?.ratingKey, "ep-2-1")
        XCTAssertEqual(next?.episodeTitle, "Return")
        XCTAssertEqual(next?.episodeCode, "S2 · E1")
        // Missing show fields on the next episode fall back to the current episode's.
        XCTAssertEqual(next?.showTitle, "Show One")
        XCTAssertEqual(next?.showRatingKey, "show-1")

        // The next-season list really did contain a season 0 special that was skipped.
        XCTAssertTrue(nextSeason.contains { $0.parentIndex == 0 })
    }

    func testLastEpisodeOfLastSeasonAndIncompleteMetadataReturnNil() {
        let e2 = episode("ep-2-2", season: 2, index: 2, title: "Finale")
        let season2 = [episode("ep-2-1", season: 2, index: 1, title: "Penultimate"), e2]

        XCTAssertNil(UpNextSelector.nextEpisode(
            after: e2, seasonChildren: season2, nextSeasonChildren: []
        ))
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: e2,
            seasonChildren: [episode("ep-2-1", season: 2, index: 1)],
            nextSeasonChildren: []
        ))
        // The episode is never selected as its own successor.
        XCTAssertNil(UpNextSelector.nextEpisode(after: e2, seasonChildren: [e2], nextSeasonChildren: [e2]))

        let noIndex = metadata(["ratingKey": "ep-x", "type": "episode", "parentIndex": 1, "title": "No index"])
        XCTAssertNil(UpNextSelector.nextEpisode(after: noIndex, seasonChildren: season2, nextSeasonChildren: []))
    }

    func testSpecialsSeasonZeroHandling() {
        let special1 = episode("ep-0-1", season: 0, index: 1, title: "Special One")
        let special2 = episode("ep-0-2", season: 0, index: 2, title: "Special Two")
        let s1e1 = episode("ep-1-1", season: 1, index: 1, title: "Pilot")
        let s1e2 = episode("ep-1-2", season: 1, index: 2, title: "Second")

        // Next special within season 0 wins; regular-season entries are filtered out.
        let withinSpecials = UpNextSelector.nextEpisode(
            after: special1,
            seasonChildren: [s1e1, special2, special1],
            nextSeasonChildren: [s1e1]
        )
        XCTAssertEqual(withinSpecials?.ratingKey, "ep-0-2")
        XCTAssertEqual(withinSpecials?.episodeCode, "S0 · E2")

        // Last special: the following season's first episode is returned.
        let afterLastSpecial = UpNextSelector.nextEpisode(
            after: special2,
            seasonChildren: [special1, special2],
            nextSeasonChildren: [s1e2, s1e1]
        )
        XCTAssertEqual(afterLastSpecial?.ratingKey, "ep-1-1")
        XCTAssertEqual(afterLastSpecial?.episodeCode, "S1 · E1")

        // A regular episode never picks a special as its successor.
        let regular = UpNextSelector.nextEpisode(
            after: s1e1,
            seasonChildren: [special2, s1e1, s1e2],
            nextSeasonChildren: []
        )
        XCTAssertEqual(regular?.ratingKey, "ep-1-2")

        // At the end of a regular season, a stray special in the next list is excluded.
        let straySpecial = UpNextSelector.nextEpisode(
            after: s1e2,
            seasonChildren: [special2, s1e2],
            nextSeasonChildren: [special1]
        )
        XCTAssertNil(straySpecial)
    }

    func testMoviesAndNonEpisodesReturnNil() {
        let movie = metadata(["ratingKey": "movie-1", "type": "movie", "title": "Ray Gunn"])
        let child = episode("ep-1-1", season: 1, index: 1, title: "Pilot")
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: movie, seasonChildren: [child], nextSeasonChildren: [child]
        ))

        let show = metadata(["ratingKey": "show-1", "type": "show", "title": "Show One"])
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: show, seasonChildren: [child], nextSeasonChildren: []
        ))

        let untyped = metadata(["ratingKey": "x-1", "title": "Untyped"])
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: untyped, seasonChildren: [child], nextSeasonChildren: []
        ))

        let season = metadata(["ratingKey": "season-1", "type": "season", "parentIndex": 1, "index": 1])
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: season, seasonChildren: [child], nextSeasonChildren: []
        ))

        let movieDeck = metadata(["ratingKey": "movie-2", "type": "movie", "title": "On Deck Movie"])
        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: [movieDeck]))
    }

    func testNilParentIndexCandidatesAreRejectedWhenCurrentSeasonIsKnown() {
        let current = episode("ep-1-1", season: 1, index: 1, title: "Pilot")
        // A stale candidate with no parentIndex used to bypass the season check.
        let stale = metadata([
            "ratingKey": "ep-stale", "type": "episode", "index": 9, "title": "Stale",
            "grandparentTitle": "Show One", "grandparentRatingKey": "show-1",
        ])
        let e2 = episode("ep-1-2", season: 1, index: 2, title: "Second")

        // The unseasoned candidate is skipped; the real next episode wins.
        let next = UpNextSelector.nextEpisode(
            after: current, seasonChildren: [stale, e2], nextSeasonChildren: []
        )
        XCTAssertEqual(next?.ratingKey, "ep-1-2")
        // If the unseasoned candidate is the only one, nothing is selected.
        XCTAssertNil(UpNextSelector.nextEpisode(after: current, seasonChildren: [stale], nextSeasonChildren: []))
        // The same rejection applies in the next-season list when the season is known.
        let s2 = episode("ep-2-1", season: 2, index: 1, title: "S2E1")
        let fallback = UpNextSelector.nextEpisode(
            after: current, seasonChildren: [], nextSeasonChildren: [stale, s2]
        )
        XCTAssertEqual(fallback?.ratingKey, "ep-2-1")

        // With no season on the current episode there is nothing to check against,
        // so unseasoned children are still accepted.
        let unseasoned = metadata(["ratingKey": "ep-x", "type": "episode", "index": 1, "title": "X"])
        XCTAssertEqual(
            UpNextSelector.nextEpisode(after: unseasoned, seasonChildren: [stale], nextSeasonChildren: [])?.ratingKey,
            "ep-stale"
        )
    }

    func testNextSeasonSelectionNeverGoesBackwardsAcrossSeasons() {
        let s2e2 = episode("ep-2-2", season: 2, index: 2, title: "Earlier same season")
        let s2e3 = episode("ep-2-3", season: 2, index: 3, title: "S2E3")
        let s2e4 = episode("ep-2-4", season: 2, index: 4, title: "Same season later")
        let s1e4 = episode("ep-1-4", season: 1, index: 4, title: "Earlier season")
        let s0e1 = episode("ep-0-1", season: 0, index: 1, title: "Special")
        let s3e1 = episode("ep-3-1", season: 3, index: 1, title: "Next season")
        let season2 = [s2e2, s2e3]

        // Mixed/stale next-season list: earlier seasons, specials, and earlier
        // same-season episodes are all rejected.
        XCTAssertNil(UpNextSelector.nextEpisode(
            after: s2e3, seasonChildren: season2, nextSeasonChildren: [s1e4, s0e1, s2e2]
        ))
        // A genuine later season is still found alongside stale entries.
        let nextSeason = UpNextSelector.nextEpisode(
            after: s2e3, seasonChildren: season2, nextSeasonChildren: [s1e4, s0e1, s2e2, s3e1]
        )
        XCTAssertEqual(nextSeason?.ratingKey, "ep-3-1")
        // A later episode of the same season sorts ahead of the next season.
        let sameSeasonLater = UpNextSelector.nextEpisode(
            after: s2e3, seasonChildren: season2, nextSeasonChildren: [s1e4, s2e4, s3e1]
        )
        XCTAssertEqual(sameSeasonLater?.ratingKey, "ep-2-4")

        // Season-0 episode: an earlier special in the next-season list is not
        // chosen; the following regular season is.
        let s0e2 = episode("ep-0-2", season: 0, index: 2, title: "Special Two")
        let afterSpecial = UpNextSelector.nextEpisode(
            after: s0e2, seasonChildren: [s0e1, s0e2], nextSeasonChildren: [s0e1, s1e4]
        )
        XCTAssertEqual(afterSpecial?.ratingKey, "ep-1-4")
        // A later special in the same season is allowed as the successor.
        let s0e3 = episode("ep-0-3", season: 0, index: 3, title: "Special Three")
        let laterSpecial = UpNextSelector.nextEpisode(
            after: s0e2, seasonChildren: [s0e1, s0e2], nextSeasonChildren: [s0e1, s0e3, s1e4]
        )
        XCTAssertEqual(laterSpecial?.ratingKey, "ep-0-3")
    }

    // MARK: - On Deck fallback

    func testFallbackFromOnDeckExcludesCurrentEpisode() {
        let current = episode("ep-1-2", season: 1, index: 2, title: "Current")
        let next = episode("ep-1-3", season: 1, index: 3, title: "Next")
        let otherShow = episode("ep-x-1", season: 1, index: 1, title: "Elsewhere",
                                show: "Other Show", showKey: "show-2")
        let movie = metadata(["ratingKey": "movie-4", "type": "movie", "title": "Movie"])
        let items = [current, otherShow, movie, next]

        // Excluding the in-progress episode picks the next same-show row.
        let fallback = UpNextSelector.fallbackFromOnDeck(
            showKey: "show-1", items: items, excludingRatingKey: "ep-1-2"
        )
        XCTAssertEqual(fallback?.ratingKey, "ep-1-3")
        XCTAssertEqual(fallback?.episodeTitle, "Next")

        // Without an exclusion the first same-show row (the current episode) is returned.
        XCTAssertEqual(UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: items)?.ratingKey, "ep-1-2")
        // An exclusion key not present in the hub changes nothing.
        XCTAssertEqual(
            UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: items, excludingRatingKey: "ep-9-9")?.ratingKey,
            "ep-1-2"
        )

        // Excluding the only same-show row yields nil (never falls back to the current episode).
        let onlyCurrent = [current, otherShow, movie]
        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(
            showKey: "show-1", items: onlyCurrent, excludingRatingKey: "ep-1-2"
        ))
    }

    func testFallbackFromOnDeckFiltersByShowAndKeepsServerOrder() {
        let otherShow = episode("ep-x-1", season: 1, index: 1, title: "Elsewhere",
                                show: "Other Show", showKey: "show-2")
        let showEpisodeA = episode("ep-1-2", season: 1, index: 2, title: "Second",
                                   thumb: "/thumb/ep-1-2", duration: 2_640_000)
        let movie = metadata(["ratingKey": "movie-3", "type": "movie", "title": "Movie"])
        let showEpisodeB = episode("ep-1-3", season: 1, index: 3, title: "Third")
        let items = [movie, otherShow, showEpisodeA, showEpisodeB]

        let fallback = UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: items)
        XCTAssertEqual(fallback, UpNextItem(
            ratingKey: "ep-1-2",
            episodeTitle: "Second",
            showTitle: "Show One",
            episodeCode: "S1 · E2",
            thumbPath: "/thumb/ep-1-2",
            durationMs: 2_640_000,
            showRatingKey: "show-1"
        ))

        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(showKey: "show-404", items: items))
        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: []))
        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(showKey: "", items: items))
        XCTAssertNil(UpNextSelector.fallbackFromOnDeck(showKey: "show-1", items: [otherShow, movie]))
    }

    // MARK: - Next season selection

    func testNextSeasonSelection() {
        func season(_ key: String, index: Int?, type: String = "season") -> PlexMetadata {
            var object: [String: Any] = ["ratingKey": key, "type": type, "title": key]
            if let index { object["index"] = index }
            return metadata(object)
        }

        let e2 = episode("ep-2-18", season: 2, index: 18)
        let seasons = [
            season("s5", index: 5),
            season("s0", index: 0),
            season("s1", index: 1),
            season("s3", index: 3),
            metadata(["ratingKey": "dir-all", "type": "directory", "title": "All episodes"]),
            season("s-bad", index: nil),
        ]
        // Lowest season strictly after the current one wins.
        XCTAssertEqual(UpNextSelector.nextSeason(after: e2, seasons: seasons)?.ratingKey, "s3")
        let e3 = episode("ep-3-1", season: 3, index: 1)
        XCTAssertEqual(UpNextSelector.nextSeason(after: e3, seasons: seasons)?.ratingKey, "s5")

        // Specials (season 0) roll to the first regular season.
        let special = episode("ep-0-1", season: 0, index: 1)
        XCTAssertEqual(UpNextSelector.nextSeason(after: special, seasons: seasons)?.ratingKey, "s1")

        // Last season of the show has no next season.
        let last = episode("ep-5-1", season: 5, index: 1)
        XCTAssertNil(UpNextSelector.nextSeason(after: last, seasons: seasons))

        // Movies / non-episodes never select a season.
        let movie = metadata(["ratingKey": "movie-1", "type": "movie", "title": "Movie"])
        XCTAssertNil(UpNextSelector.nextSeason(after: movie, seasons: seasons))
        XCTAssertNil(UpNextSelector.nextSeason(after: e2, seasons: []))
    }
}
