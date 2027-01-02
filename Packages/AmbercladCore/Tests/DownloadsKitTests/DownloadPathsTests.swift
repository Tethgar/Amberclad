import XCTest
@testable import DownloadsKit

/// Phase 6 Step 2: file-name sanitisation and relative-path layout.
final class DownloadPathsTests: XCTestCase {
    func testFileNameShape() {
        XCTAssertEqual(DownloadPaths.fileName(title: "Interstellar", year: 2014, ratingKey: "1823",
                                              profileLabel: "Original", container: "mkv",
                                              partIndex: 0, partCount: 1),
                       "Interstellar (2014) [1823] - Original.mkv")
    }

    func testFileNameWithoutYearOrContainer() {
        XCTAssertEqual(DownloadPaths.fileName(title: "The Crossing", year: nil, ratingKey: "1142",
                                              profileLabel: "Original", container: nil,
                                              partIndex: 0, partCount: 1),
                       "The Crossing [1142] - Original")
    }

    func testFileNameFallsBackToRatingKey() {
        XCTAssertEqual(DownloadPaths.fileName(title: nil, year: nil, ratingKey: "42",
                                              profileLabel: "Original", container: "mp4",
                                              partIndex: 0, partCount: 1),
                       "42 [42] - Original.mp4")
        XCTAssertEqual(DownloadPaths.fileName(title: "   ", year: nil, ratingKey: "42",
                                              profileLabel: "", container: nil,
                                              partIndex: 0, partCount: 1),
                       "42 [42] - Original")
    }

    func testMultiPartSuffix() {
        XCTAssertEqual(DownloadPaths.fileName(title: "Big Show", year: nil, ratingKey: "9",
                                              profileLabel: "Original", container: "mkv",
                                              partIndex: 1, partCount: 3),
                       "Big Show [9] - Original (Part 2 of 3).mkv")
    }

    func testSanitisation() {
        XCTAssertEqual(DownloadPaths.sanitizeComponent("AC/DC: concert"), "AC DC  concert")
        XCTAssertEqual(DownloadPaths.sanitizeComponent("..hidden.."), "hidden")
        XCTAssertEqual(DownloadPaths.sanitizeComponent(" spaced "), "spaced")
        XCTAssertEqual(DownloadPaths.sanitizeComponent("line\nbreak"), "line break")
        XCTAssertEqual(DownloadPaths.sanitizeComponent(""), "")
        // The file name never contains a path separator even with a hostile
        // title (a single component may contain dots harmlessly).
        let name = DownloadPaths.fileName(title: "../../etc/passwd", year: nil, ratingKey: "1",
                                          profileLabel: "Original", container: "mkv",
                                          partIndex: 0, partCount: 1)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains("\\"))
        XCTAssertFalse(name.contains(":"))
    }

    func testRelativeLayout() {
        XCTAssertEqual(DownloadPaths.partialRelativePath(id: "abc-123"),
                       "Amberclad/.partial/abc-123.part")
        XCTAssertEqual(DownloadPaths.artworkRelativePath(id: "abc-123", kind: .poster),
                       "Amberclad/artwork/abc-123-poster.jpg")
        XCTAssertEqual(DownloadPaths.artworkRelativePath(id: "abc-123", kind: .backdrop),
                       "Amberclad/artwork/abc-123-backdrop.jpg")

        let root = URL(fileURLWithPath: "/tmp/root")
        let media = DownloadPaths.resolve(root, relativePath: "Movie (2020) [7] - Original.mkv")
        XCTAssertEqual(media.path, "/tmp/root/Movie (2020) [7] - Original.mkv")
        let partial = DownloadPaths.resolve(root, relativePath: DownloadPaths.partialRelativePath(id: "x"))
        XCTAssertEqual(partial.path, "/tmp/root/Amberclad/.partial/x.part")
        XCTAssertEqual(DownloadPaths.partialDirectory(root).path, "/tmp/root/Amberclad/.partial")
        XCTAssertEqual(DownloadPaths.artworkDirectory(root).path, "/tmp/root/Amberclad/artwork")
    }

    func testMediaRelativePathMatchesFileName() {
        XCTAssertEqual(DownloadPaths.mediaRelativePath(title: "Interstellar", year: 2014,
                                                       ratingKey: "1823", profileLabel: "Original",
                                                       container: "MKV", partIndex: 0, partCount: 1),
                       "Interstellar (2014) [1823] - Original.mkv",
                       "container extension is lowercased")
    }

    func testVersionIdentityPreventsCrossVersionFilenameCollision() {
        let first = DownloadPaths.fileName(title: "Movie", year: 2024, ratingKey: "7",
                                           profileLabel: "Original", container: "mkv",
                                           partIndex: 0, partCount: 1, versionID: "m1-p1")
        let second = DownloadPaths.fileName(title: "Movie", year: 2024, ratingKey: "7",
                                            profileLabel: "Original", container: "mkv",
                                            partIndex: 0, partCount: 1, versionID: "m2-p1")
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.contains("[vm1-p1]"))
        XCTAssertTrue(second.contains("[vm2-p1]"))
    }
}
