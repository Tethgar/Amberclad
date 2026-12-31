import XCTest
@testable import PlexKit

/// Step 2 increment (subtitle search, 2026-12-30): the search/apply route
/// models decode the captured wire shapes in `docs/subtitle-search/`
/// directly (missing/corrupt fixtures fail the test), plus the pure support
/// helpers (score sorting, installed-stream scan, strict candidate matching,
/// the post-apply fresh-transient poll matcher, sidecar path/extension
/// sanitization, apply-query encoding, search-language validation).
final class PlexSubtitleSearchTests: XCTestCase {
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

    // MARK: - Search fixture decode

    func testSearchFixtureDecode() throws {
        let response = try PlexJSON.decode(
            PlexSubtitleSearchResponse.self,
            from: try data("docs/subtitle-search/subtitle-search-en.json"))
        XCTAssertEqual(response.container.size, 3)
        XCTAssertEqual(response.container.identifier, "com.plexapp.plugins.library")
        let rows = try XCTUnwrap(response.container.results)
        XCTAssertEqual(rows.count, 3)

        let top = rows[0]
        XCTAssertEqual(top.id, 228033)
        XCTAssertEqual(top.key, "/library/streams/228033")
        XCTAssertEqual(top.score, 33032) // wire emits the score as a string
        XCTAssertNil(top.hearingImpaired)
        XCTAssertEqual(top.displayTitle, "English")
        XCTAssertEqual(top.providerTitle, "OpenSubtitles")
        XCTAssertEqual(top.languageCode, "eng")
        XCTAssertEqual(top.codec, "srt")

        let sdh = rows[1]
        XCTAssertEqual(sdh.score, 6732)
        XCTAssertEqual(sdh.hearingImpaired, true)
        XCTAssertEqual(sdh.displayTitle, "English SDH")
    }

    func testScoreToleranceStringIntGarbage() throws {
        let json = """
        {"MediaContainer": {"Stream": [
          {"id": 1, "key": "/library/streams/1", "score": "42"},
          {"id": 2, "key": "/library/streams/2", "score": 7},
          {"id": 3, "key": "/library/streams/3", "score": "nope"}
        ]}}
        """
        let response = try PlexJSON.decode(
            PlexSubtitleSearchResponse.self, from: Data(json.utf8))
        let rows = try XCTUnwrap(response.container.results)
        XCTAssertEqual(rows.map(\.score), [42, 7, nil])
    }

    func testRowWithoutKeyThrows() {
        let json = #"{"MediaContainer": {"Stream": [{"id": 1}]}}"#
        XCTAssertThrowsError(try PlexJSON.decode(
            PlexSubtitleSearchResponse.self, from: Data(json.utf8)))
    }

    // MARK: - Sorting

    func testSortDescendingStableNilLast() {
        func row(_ id: Int, _ score: Int?) -> PlexSubtitleSearchResult {
            PlexSubtitleSearchResult(id: id, key: "/library/streams/\(id)", score: score)
        }
        let sorted = PlexSubtitleSearchSupport.sorted(byScoreDescending: [
            row(1, 6732), row(2, 33032), row(3, nil), row(4, 7067), row(5, nil),
        ])
        XCTAssertEqual(sorted.map(\.id), [2, 4, 1, 3, 5])
    }

    // MARK: - Installed-stream scan (applied fixture)

    func testAppliedFixtureScan() throws {
        let response = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/subtitle-search/subtitle-applied-part.json"))
        let item = try XCTUnwrap(response.container.metadata?.first)
        XCTAssertEqual(item.ratingKey, "6972")

        let installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: item)
        XCTAssertEqual(installed.count, 1) // the embedded SRT (no title/transient) is excluded
        let stream = try XCTUnwrap(installed.first)
        XCTAssertEqual(stream.id, 228036)
        XCTAssertEqual(stream.transient, "1")
        XCTAssertEqual(stream.selected, true)
        XCTAssertEqual(stream.codec, "srt")
        XCTAssertEqual(stream.languageCode, "eng")
        XCTAssertNotNil(stream.title)
        XCTAssertNotNil(stream.key)
    }

    func testMatchCandidateInstalled() throws {
        let search = try PlexJSON.decode(
            PlexSubtitleSearchResponse.self,
            from: try data("docs/subtitle-search/subtitle-search-en.json"))
        let applied = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/subtitle-search/subtitle-applied-part.json"))
        let item = try XCTUnwrap(applied.container.metadata?.first)
        let installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: item)
        let candidate = try XCTUnwrap(search.container.results?.first)

        // Exact title + language match (the fixture keeps the same sanitized
        // release name on both sides).
        let match = PlexSubtitleSearchSupport.match(candidate: candidate, in: installed)
        XCTAssertEqual(match?.id, 228036)

        // A drifted title must NOT stand in for the unique transient on the
        // strict match (verifier Major 1: it would skip the PUT and register
        // the wrong subtitle under the candidate's name).
        let drifted = PlexSubtitleSearchResult(
            id: 999, key: "/library/streams/999",
            languageCode: "eng", title: "Totally.Different.Release")
        XCTAssertNil(PlexSubtitleSearchSupport.match(candidate: drifted, in: installed))

        // No installed streams → no match.
        XCTAssertNil(PlexSubtitleSearchSupport.match(candidate: candidate, in: []))
    }

    func testMatchAfterApplySemantics() throws {
        let search = try PlexJSON.decode(
            PlexSubtitleSearchResponse.self,
            from: try data("docs/subtitle-search/subtitle-search-en.json"))
        let applied = try PlexJSON.decode(
            PlexMetadataResponse.self,
            from: try data("docs/subtitle-search/subtitle-applied-part.json"))
        let item = try XCTUnwrap(applied.container.metadata?.first)
        let installed = PlexSubtitleSearchSupport.installedSubtitleStreams(from: item)
        let candidate = try XCTUnwrap(search.container.results?.first)

        // Strict match wins regardless of the before-set.
        let match = PlexSubtitleSearchSupport.matchAfterApply(
            candidate: candidate, in: installed, streamIDsInstalledBefore: [])
        XCTAssertEqual(match?.id, 228036)

        // A drifted title only matches via a stream that appeared AFTER the
        // apply PUT — a pre-existing transient is somebody else's install.
        let drifted = PlexSubtitleSearchResult(
            id: 999, key: "/library/streams/999",
            languageCode: "eng", title: "Totally.Different.Release")
        XCTAssertNil(PlexSubtitleSearchSupport.matchAfterApply(
            candidate: drifted, in: installed, streamIDsInstalledBefore: [228036]))
        XCTAssertEqual(PlexSubtitleSearchSupport.matchAfterApply(
            candidate: drifted, in: installed, streamIDsInstalledBefore: [111])?.id, 228036)
    }

    func testMatchAfterApplyAmbiguousFreshReturnsNil() {
        func stream(_ id: Int, _ title: String) -> PlexStream {
            var s = PlexStream()
            s.id = id
            s.streamType = 3
            s.transient = "1"
            s.title = title
            s.languageCode = "eng"
            return s
        }
        let candidate = PlexSubtitleSearchResult(id: 1, key: "/library/streams/1",
                                                 languageCode: "eng", title: "Unmatched.Release")
        let twoFresh = [stream(10, "A"), stream(11, "B")]
        XCTAssertNil(PlexSubtitleSearchSupport.matchAfterApply(
            candidate: candidate, in: twoFresh, streamIDsInstalledBefore: []))
        XCTAssertNil(PlexSubtitleSearchSupport.matchAfterApply(
            candidate: candidate, in: twoFresh, streamIDsInstalledBefore: [10, 11]))
    }

    func testMatchAmbiguousTransientsReturnsNil() {
        func stream(_ id: Int, _ title: String) -> PlexStream {
            var s = PlexStream()
            s.id = id
            s.streamType = 3
            s.transient = "1"
            s.title = title
            s.languageCode = "eng"
            return s
        }
        let candidate = PlexSubtitleSearchResult(id: 1, key: "/library/streams/1",
                                                 languageCode: "eng", title: "Unmatched.Release")
        XCTAssertNil(PlexSubtitleSearchSupport.match(
            candidate: candidate, in: [stream(10, "A"), stream(11, "B")]))
    }

    // MARK: - Sidecar path

    func testSidecarPath() {
        var withKey = PlexStream()
        withKey.key = "/library/streams/228036"
        withKey.format = "srt"
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarPath(for: withKey),
                       "/library/streams/228036.srt")

        var idOnly = PlexStream()
        idOnly.id = 555
        idOnly.codec = "ass"
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarPath(for: idOnly),
                       "/library/streams/555.ass")

        // Neither key nor id → nil (nothing to fetch).
        XCTAssertNil(PlexSubtitleSearchSupport.sidecarPath(for: PlexStream()))
    }

    func testSidecarExtensionSanitized() {
        func stream(format: String?, codec: String?) -> PlexStream {
            var s = PlexStream()
            s.format = format
            s.codec = codec
            return s
        }
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarExtension(
            for: stream(format: "srt", codec: nil)), "srt")
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarExtension(
            for: stream(format: nil, codec: "vtt")), "vtt")
        // A server-provided string must never add path segments (verifier
        // Minor 6): alphanumerics only.
        let junk = PlexSubtitleSearchSupport.sidecarExtension(
            for: stream(format: "srt/../../x", codec: nil))
        XCTAssertEqual(junk, "srtx")
        XCTAssertTrue(junk.allSatisfy { $0.isLetter || $0.isNumber })
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarExtension(
            for: stream(format: "", codec: "")), "srt")
        // 6-character codec names survive the cap (`webvtt`/`subrip`).
        XCTAssertEqual(PlexSubtitleSearchSupport.sidecarExtension(
            for: stream(format: nil, codec: "webvtt")), "webvtt")
    }

    // MARK: - Apply query encoding

    func testApplyKeyValueEncoding() {
        // Byte-identical to the probe-verified request: `/` percent-encoded
        // (verifier Minor 10 — URLQueryItem leaves it literal).
        XCTAssertEqual(
            PlexSubtitleSearchSupport.applyKeyValue(key: "/library/streams/228033"),
            "key=%2Flibrary%2Fstreams%2F228033")
        // RFC 3986 unreserved characters pass through untouched.
        XCTAssertEqual(
            PlexSubtitleSearchSupport.applyKeyValue(key: "abc-._~123"),
            "key=abc-._~123")
    }

    // MARK: - Search language

    func testSearchLanguageValidation() {
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: nil), "en")
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: ""), "en")
        // The route demands a 2-letter code: 3-letter → HTTP 500 (probe),
        // anything else falls back to "en" (verifier Minor 5).
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: "eng"), "en")
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: "e"), "en")
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: "e1"), "en")
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: "FR"), "fr")
        XCTAssertEqual(PlexSubtitleSearchSupport.searchLanguage(preferred: " de "), "de")
    }
}
