import XCTest
@testable import PlexKit

/// Phase 6 Step 1 coverage: the metadata models gained `Encodable` for the
/// downloads snapshot — fixture round-trips, symmetric custom CodingKeys,
/// absent optional keys staying absent, and the tolerant library-section
/// fields decoding.
final class PlexMetadataCodableTests: XCTestCase {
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

    func testFixturesRoundTripThroughJSON() throws {
        for fixture in ["item-interstellar.json", "episode-crossing.json", "show-enterprise.json"] {
            let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                               from: try data("docs/phase-0/fixtures/\(fixture)"))
            let item = try XCTUnwrap(response.container.metadata?.first)
            let encoded = try JSONEncoder().encode(item)
            let decoded = try JSONDecoder().decode(PlexMetadata.self, from: encoded)
            XCTAssertEqual(decoded, item, "\(fixture) metadata does not survive encode → decode")
        }
    }

    func testEpisodeFixtureKeepsMarkersChaptersAndStreams() throws {
        let response = try PlexJSON.decode(PlexMetadataResponse.self,
                                           from: try data("docs/phase-0/fixtures/episode-crossing.json"))
        let episode = try XCTUnwrap(response.container.metadata?.first)
        let decoded = try JSONDecoder().decode(PlexMetadata.self,
                                               from: try JSONEncoder().encode(episode))
        XCTAssertEqual(try XCTUnwrap(decoded.marker)?.count, 2)
        XCTAssertEqual(try XCTUnwrap(decoded.chapter)?.count, 7)
        let intro = try XCTUnwrap(decoded.marker?.first { $0.type == "intro" })
        XCTAssertEqual(intro.startMs, 60414)
        XCTAssertEqual(intro.finalFlag, nil, "intro is not final")
        let video = try XCTUnwrap(decoded.firstMedia?.firstPart?.streams?.first { $0.streamType == 1 })
        XCTAssertEqual(video.codec, "av1")
        XCTAssertEqual(video.bitDepth, 10)
        XCTAssertNil(video.dolbyVisionProfile)
        XCTAssertFalse(video.isDolbyVision)
        // The part key/size survive for the downloads snapshot.
        let part = try XCTUnwrap(decoded.firstMedia?.firstPart)
        XCTAssertNotNil(part.key)
        XCTAssertNotNil(part.size)
    }

    func testAbsentOptionalKeysStayAbsentOnEncode() throws {
        let minimal = """
        {"ratingKey":"1","type":"movie","Media":[{"container":"mkv","duration":1000,
        "Part":[{"key":"/library/parts/1/file.mkv","size":2048}]}]}
        """
        let item = try JSONDecoder().decode(PlexMetadata.self, from: Data(minimal.utf8))
        let encoded = try JSONEncoder().encode(item)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        // Absent optionals are not re-encoded as nulls or empty values.
        for absentKey in ["summary", "year", "Genre", "Country", "Director", "Writer", "Role",
                          "Marker", "Chapter", "thumb", "art",
                          "librarySectionID", "librarySectionTitle"] {
            XCTAssertNil(object[absentKey], "\(absentKey) must stay absent")
        }
        let media = try XCTUnwrap(object["Media"] as? [[String: Any]])
        let part = try XCTUnwrap(media.first?["Part"] as? [[String: Any]])
        XCTAssertNil(part.first?["Stream"], "absent Stream array stays absent")
        XCTAssertNil(part.first?["duration"])
        XCTAssertNil(part.first?["file"])
        XCTAssertEqual(part.first?["size"] as? Int64, 2048)
        XCTAssertEqual(media.first?["container"] as? String, "mkv")
    }

    func testLibrarySectionFieldsDecodeAndRoundTrip() throws {
        let json = """
        {"ratingKey":"1823","type":"movie","title":"Interstellar","librarySectionID":1,
         "librarySectionTitle":"Movies"}
        """
        let item = try JSONDecoder().decode(PlexMetadata.self, from: Data(json.utf8))
        XCTAssertEqual(item.librarySectionID, 1)
        XCTAssertEqual(item.librarySectionTitle, "Movies")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(item)) as? [String: Any])
        XCTAssertEqual(object["librarySectionID"] as? Int, 1)
        XCTAssertEqual(object["librarySectionTitle"] as? String, "Movies")

        // The live fixtures carry the fields too.
        let fixture = try PlexJSON.decode(PlexMetadataResponse.self,
                                          from: try data("docs/phase-0/fixtures/item-interstellar.json"))
        let movie = try XCTUnwrap(fixture.container.metadata?.first)
        XCTAssertEqual(movie.librarySectionID, 1)
        XCTAssertEqual(movie.librarySectionTitle, "Movies")
    }

    func testCustomCodingKeysStaySymmetric() throws {
        // Marker `final` and stream `default` use non-matching wire keys.
        let markerJSON = #"{"id":7,"type":"intro","startTimeOffset":100,"endTimeOffset":200,"final":true}"#
        let marker = try JSONDecoder().decode(PlexMarker.self, from: Data(markerJSON.utf8))
        XCTAssertEqual(marker.finalFlag, true)
        let markerObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(marker)) as? [String: Any])
        XCTAssertEqual(markerObject["final"] as? Bool, true)
        XCTAssertNil(markerObject["finalFlag"], "wire key stays `final`")

        let streamJSON = #"{"streamType":3,"codec":"srt","language":"English","default":true,"forced":false}"#
        let stream = try JSONDecoder().decode(PlexStream.self, from: Data(streamJSON.utf8))
        XCTAssertEqual(stream.defaultStream, true)
        let streamObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(stream)) as? [String: Any])
        XCTAssertEqual(streamObject["default"] as? Bool, true)
        XCTAssertNil(streamObject["defaultStream"])
        XCTAssertEqual(streamObject["language"] as? String, "English")

        // The part wire key `Stream` survives the round trip.
        let partJSON = #"{"key":"/library/parts/9/file.mkv","size":4096,"Stream":[{"streamType":1}]}"#
        let part = try JSONDecoder().decode(PlexPart.self, from: Data(partJSON.utf8))
        XCTAssertEqual(part.streams?.count, 1)
        let partObject = try XCTUnwrap(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(part)) as? [String: Any])
        XCTAssertNotNil(partObject["Stream"])
        XCTAssertNil(partObject["streams"])
    }
}
