import XCTest
@testable import PlexKit

/// Home shelf policy tests against the sanitized promoted-hubs fixture
/// (PMS 1.43.6.11212): hub ranking and the Recently Added in TV Shows
/// series-card mapping/dedupe.
final class PlexHomeShelfTests: XCTestCase {
    private var fixtureDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
            .appendingPathComponent("docs/phase-0/fixtures", isDirectory: true)
    }

    private func promotedHubs() throws -> [PlexHubItem] {
        let url = fixtureDir.appendingPathComponent("hubs-promoted.json")
        let data = try Data(contentsOf: url)
        let response = try PlexJSON.decode(PlexHubResponse.self, from: data)
        return response.container.hubs ?? []
    }

    private func tvHub() throws -> PlexHubItem {
        try XCTUnwrap(promotedHubs().first { $0.hubIdentifier == "tv.recentlyadded.2" })
    }

    func testHomeHubRankMatchesUserOrder() throws {
        let hubs = try promotedHubs()
        let byID = Dictionary(uniqueKeysWithValues: hubs.compactMap { hub in
            hub.hubIdentifier.map { ($0, hub) }
        })
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["tv.recentlyadded.2"])), 0)
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["movie.recentlyadded.1"])), 1)
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["movie.curated.1.1"])), 2)
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["home.popular"])), 3)
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["home.ondeck"])), 4)
        XCTAssertEqual(PlexHomeShelfPolicy.homeHubRank(try XCTUnwrap(byID["home.continue"])), 4)
    }

    func testSeriesCardItemMapsEpisodeAndSeasonToCleanShow() throws {
        let items = try XCTUnwrap(tvHub().items)
        let episode = try XCTUnwrap(items.first { $0.type == "episode" })
        XCTAssertNotNil(episode.grandparentThumb, "fixture episode must decode grandparentThumb")
        let showFromEpisode = episode.seriesCardItem
        XCTAssertEqual(showFromEpisode.ratingKey, episode.grandparentRatingKey)
        XCTAssertEqual(showFromEpisode.type, "show")
        XCTAssertEqual(showFromEpisode.title, episode.grandparentTitle)
        XCTAssertEqual(showFromEpisode.thumb, episode.grandparentThumb)
        XCTAssertNil(showFromEpisode.key)
        XCTAssertNil(showFromEpisode.guid, "child episode guid must not survive on the show card")
        XCTAssertNil(showFromEpisode.media)
        XCTAssertNil(showFromEpisode.duration)
        XCTAssertNil(showFromEpisode.viewCount)
        XCTAssertNil(showFromEpisode.index)
        XCTAssertNil(showFromEpisode.parentIndex)
        XCTAssertNil(showFromEpisode.parentRatingKey)
        XCTAssertNil(showFromEpisode.grandparentRatingKey)
        XCTAssertNil(showFromEpisode.librarySectionID)

        let season = try XCTUnwrap(items.first { $0.type == "season" })
        XCTAssertNotNil(season.parentThumb, "fixture season must decode parentThumb")
        let showFromSeason = season.seriesCardItem
        XCTAssertEqual(showFromSeason.ratingKey, season.parentRatingKey)
        XCTAssertEqual(showFromSeason.type, "show")
        XCTAssertEqual(showFromSeason.title, season.parentTitle)
        XCTAssertEqual(showFromSeason.thumb, season.parentThumb)
        XCTAssertNil(showFromSeason.parentRatingKey)
        XCTAssertNil(showFromSeason.key)
        XCTAssertNil(showFromSeason.guid, "child season guid must not survive on the show card")

        let show = try XCTUnwrap(items.first { $0.type == "show" })
        XCTAssertEqual(show.seriesCardItem.ratingKey, show.ratingKey)
        XCTAssertEqual(show.seriesCardItem.type, "show")
        XCTAssertEqual(show.seriesCardItem.title, show.title)
        XCTAssertEqual(show.seriesCardItem.thumb, show.thumb)
    }

    func testSeriesCardItemFallsBackWhenParentKeyIsMissing() throws {
        let items = try XCTUnwrap(tvHub().items)
        var orphan = try XCTUnwrap(items.first { $0.type == "episode" })
        orphan.grandparentRatingKey = nil
        XCTAssertEqual(orphan.seriesCardItem.ratingKey, orphan.ratingKey)
        XCTAssertEqual(orphan.seriesCardItem.type, "episode")
    }

    func testSeriesDedupedCollapsesRepeatedSeriesAndKeepsFirst() throws {
        let items = try XCTUnwrap(tvHub().items)
        let seriesKeys = items.map { $0.seriesCardItem.ratingKey }
        XCTAssertGreaterThan(seriesKeys.count, Set(seriesKeys).count,
                             "fixture hub must repeat a series for this test to discriminate")
        let deduped = PlexHomeShelfPolicy.seriesDeduped(items)
        let dedupedKeys = deduped.map { $0.seriesCardItem.ratingKey }
        XCTAssertEqual(dedupedKeys.count, Set(dedupedKeys).count)
        XCTAssertEqual(deduped.count, Set(seriesKeys).count)

        let repeatedKey = try XCTUnwrap(seriesKeys.first { key in
            seriesKeys.filter { $0 == key }.count > 1
        })
        let firstOriginal = try XCTUnwrap(items.first { $0.seriesCardItem.ratingKey == repeatedKey })
        let kept = try XCTUnwrap(deduped.first { $0.seriesCardItem.ratingKey == repeatedKey })
        XCTAssertEqual(kept.ratingKey, firstOriginal.ratingKey)
    }
}
