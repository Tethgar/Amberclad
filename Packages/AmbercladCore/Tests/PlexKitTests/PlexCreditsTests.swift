import XCTest
@testable import PlexKit

/// Cast & crew increment (2026-12-31): the people arrays decode the captured
/// wire shapes in `docs/cast-crew/` directly (a missing/corrupt fixture fails
/// the test), the merge policy (cast-first grouping, exact-name dedupe with
/// back-fill, nameless drops, complete-only `order` sort) is pinned, and the
/// sub-label rules match the official composition (research 2026-12-31).
final class PlexCreditsTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlexKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func data(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw PlexAPIError.decoding("fixture \(relative) missing")
        }
        return try Data(contentsOf: url)
    }

    /// First metadata row of a captured detail response.
    private func fixtureItem(_ relative: String) throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: try data(relative))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    /// Synthetic credit from a minimal JSON fragment (also exercises the
    /// tolerant field decode).
    private func credit(_ json: String) throws -> PlexPersonCredit {
        try PlexJSON.decode(PlexPersonCredit.self, from: Data(json.utf8))
    }

    // MARK: - Fixture decode

    func testMovieCreditsFixtureDecode() throws {
        let item = try fixtureItem("docs/cast-crew/library-metadata-movie-credits.json")
        XCTAssertEqual(item.type, "movie")
        let role = try XCTUnwrap(item.role)
        let director = try XCTUnwrap(item.director)
        let writer = try XCTUnwrap(item.writer)
        let producer = try XCTUnwrap(item.producer)
        XCTAssertEqual(role.count, 25)
        XCTAssertEqual(director.count, 1)
        XCTAssertEqual(writer.count, 2)
        XCTAssertEqual(producer.count, 7, "live PMS emits Producer[] on movies")

        // Full role entry shape: name, character, hex tagKey, absolute
        // public headshot, server-side filter handle, integer id.
        let first = try XCTUnwrap(role.first)
        XCTAssertNotNil(first.displayName)
        XCTAssertNotNil(first.character, "cast entries carry the character name")
        XCTAssertNotNil(first.tagKey?.hasPrefix("5"), "tagKey is the hex agent id")
        XCTAssertNotNil(first.thumb?.hasPrefix("https://metadata-static.plex.tv/"),
                        "headshots are absolute public URLs")
        XCTAssertNotNil(first.filter?.hasPrefix("actor="))
        XCTAssertNotNil(first.id)

        // Some entries lack a headshot (writers/producers most often) —
        // the UI fallback depends on this being optional, not absent-by-bug.
        let thumbless = [role, director, writer, producer].flatMap { $0 }.filter { $0.thumb == nil }
        XCTAssertFalse(thumbless.isEmpty, "fixture must keep thumb-less entries")

        // Local PMS omits the documented `order` field entirely.
        XCTAssertFalse([role, director, writer, producer].flatMap { $0 }.contains { $0.order != nil },
                       "local PMS emits no order field (research 2026-12-31)")

        // excludeElements=Media,Part was honored at capture time.
        XCTAssertNil(item.firstMedia, "fixture captured with excludeElements=Media,Part")
    }

    func testEpisodeCreditsFixtureDecode() throws {
        let item = try fixtureItem("docs/cast-crew/library-metadata-episode-credits.json")
        XCTAssertEqual(item.type, "episode")
        // Episodes carry their OWN people arrays — crew does not live only
        // on the parent show.
        XCTAssertEqual(try XCTUnwrap(item.role).count, 13)
        XCTAssertEqual(try XCTUnwrap(item.director).count, 1)
        XCTAssertEqual(try XCTUnwrap(item.writer).count, 2)
        XCTAssertEqual(try XCTUnwrap(item.producer).count, 2)
        XCTAssertNotNil(try XCTUnwrap(item.role?.first).character)
    }

    func testTrimmedSearchRowShapeDecodesLeniently() throws {
        // /hubs/search rows trim people entries to a bare tag (research
        // 2026-12-31) — the model must survive that shape.
        let trimmed = try credit(#"{"tag":"Only Name"}"#)
        XCTAssertEqual(trimmed.displayName, "Only Name")
        XCTAssertNil(trimmed.character)
        XCTAssertNil(trimmed.thumb)
        XCTAssertNil(trimmed.tagKey)
        XCTAssertNil(trimmed.id)

        let nameless = try credit(#"{"tag":"   "}"#)
        XCTAssertNil(nameless.displayName, "whitespace-only names are not usable")
    }

    // MARK: - Merge policy

    func testMergedGroupsCastFirstThenCrewJobOrder() throws {
        let merged = PlexCreditsSupport.merged(
            cast: [try credit(#"{"tag":"A","role":"Hero"}"#)],
            directors: [try credit(#"{"tag":"D"}"#)],
            writers: [try credit(#"{"tag":"W1"}"#), try credit(#"{"tag":"W2"}"#)],
            producers: [try credit(#"{"tag":"P"}"#)])
        XCTAssertEqual(merged.map(\.credit.displayName), ["A", "D", "W1", "W2", "P"])
        XCTAssertEqual(merged.map(\.kind), [.cast, .director, .writer, .writer, .producer])
    }

    func testMergedDedupeKeepsCastPositionAndBackfills() throws {
        // Same person in cast (no thumb) and producers (with thumb + tagKey):
        // one card at the cast position, fields back-filled from the crew
        // duplicate — Plex Web merge semantics.
        let merged = PlexCreditsSupport.merged(
            cast: [try credit(#"{"tag":"Both","role":"Hero"}"#)],
            directors: nil,
            writers: nil,
            producers: [try credit(#"{"tag":"Both","thumb":"https://metadata-static.plex.tv/x.jpg","tagKey":"abc123","id":9}"#)])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.kind, .cast, "cast position wins")
        XCTAssertEqual(merged.first?.credit.thumb, "https://metadata-static.plex.tv/x.jpg")
        XCTAssertEqual(merged.first?.credit.tagKey, "abc123")
        XCTAssertEqual(merged.first?.credit.id, 9)
        XCTAssertEqual(merged.first?.credit.character, "Hero", "cast character survives")
    }

    func testMergedDropsNamelessEntries() throws {
        let merged = PlexCreditsSupport.merged(
            cast: [try credit(#"{"tag":"Kept","role":"X"}"#), try credit(#"{"role":"No name"}"#),
                   try credit(#"{"tag":"  "}"#)],
            directors: [try credit(#"{}"#)], writers: nil, producers: nil)
        XCTAssertEqual(merged.map(\.credit.displayName), ["Kept"])
    }

    func testOrderFieldHonoredOnlyWhenEntireArrayCarriesIt() throws {
        // Complete order data → sorted by order (deterministic tie-break).
        let sorted = PlexCreditsSupport.merged(
            cast: [try credit(#"{"tag":"Late","order":9}"#), try credit(#"{"tag":"Early","order":2}"#)],
            directors: nil, writers: nil, producers: nil)
        XCTAssertEqual(sorted.map(\.credit.displayName), ["Early", "Late"])

        // Partial order data → server order preserved (no reshuffle).
        let preserved = PlexCreditsSupport.merged(
            cast: [try credit(#"{"tag":"First","order":5}"#), try credit(#"{"tag":"Second"}"#)],
            directors: nil, writers: nil, producers: nil)
        XCTAssertEqual(preserved.map(\.credit.displayName), ["First", "Second"])
    }

    // MARK: - Labels

    func testLabelPolicy() throws {
        let castWithCharacter = PlexCreditedPerson(credit: try credit(#"{"tag":"A","role":"Hero"}"#), kind: .cast)
        let castWithout = PlexCreditedPerson(credit: try credit(#"{"tag":"A"}"#), kind: .cast)
        let crewWithRole = PlexCreditedPerson(credit: try credit(#"{"tag":"D","role":"Director"}"#), kind: .director)
        let crewWithout = PlexCreditedPerson(credit: try credit(#"{"tag":"W"}"#), kind: .writer)
        let producer = PlexCreditedPerson(credit: try credit(#"{"tag":"P"}"#), kind: .producer)
        XCTAssertEqual(PlexCreditsSupport.label(for: castWithCharacter), "Hero")
        XCTAssertNil(PlexCreditsSupport.label(for: castWithout), "cast without a character gets no fabricated line")
        XCTAssertEqual(PlexCreditsSupport.label(for: crewWithRole), "Director", "entry role wins for crew")
        XCTAssertEqual(PlexCreditsSupport.label(for: crewWithout), "Writer")
        XCTAssertEqual(PlexCreditsSupport.label(for: producer), "Producer")
    }

    // MARK: - Fixture end-to-end

    func testMovieFixtureMergesToFullStrip() throws {
        let item = try fixtureItem("docs/cast-crew/library-metadata-movie-credits.json")
        let merged = PlexCreditsSupport.merged(from: item)
        // 25 cast + 1 director + 2 writers + 7 producers, minus ONE natural
        // duplicate: Matt Reeves is both director AND writer (same tagKey),
        // so the strip carries him once at the director position — the
        // dedupe is exercised by real fixture data, not just synthetics.
        XCTAssertEqual(merged.count, 34)
        XCTAssertEqual(Set(merged.map(\.credit.displayName)).count, 34, "names unique after dedupe")
        XCTAssertTrue(merged.prefix(25).allSatisfy { $0.kind == .cast })
        XCTAssertEqual(merged[25].kind, .director)
        XCTAssertEqual(merged[25].credit.displayName, "Matt Reeves")
        XCTAssertEqual(merged[26].kind, .writer, "the second writer survives; Reeves' writer duplicate dropped")
        XCTAssertEqual(Set(merged.suffix(7).map(\.kind)), [.producer])
        // Every card has a label except cast rows without a character.
        XCTAssertTrue(merged.allSatisfy { PlexCreditsSupport.label(for: $0) != nil || $0.kind == .cast })
    }
}