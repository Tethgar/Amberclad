import XCTest
@testable import DownloadsKit

/// Phase 6 Step 2: the pure range/resume decision table (PLAN §5/§9).
final class DownloadRangePolicyTests: XCTestCase {
    private let expectedTotal: Int64 = 10_000

    private func facts(status: Int, range: String? = nil, length: Int64? = nil,
                       etag: String? = nil, unsatisfiedTotal: Int64? = nil) -> RangeResponseFacts {
        RangeResponseFacts(statusCode: status,
                           contentRange: range.flatMap(ContentRange.parse),
                           unsatisfiedTotal: unsatisfiedTotal,
                           contentLength: length, etag: etag)
    }

    // MARK: - ContentRange parsing

    func testContentRangeParsing() {
        let full = ContentRange.parse("bytes 0-9999/10000")
        XCTAssertEqual(full, ContentRange(firstByte: 0, lastByte: 9999, total: 10_000))
        let resumed = ContentRange.parse("bytes 5000-9999/10000")
        XCTAssertEqual(resumed?.firstByte, 5000)
        let unknownTotal = ContentRange.parse("bytes 5000-9999/*")
        XCTAssertEqual(unknownTotal?.total, nil)
        XCTAssertNil(ContentRange.parse("bytes nonsense"))
        XCTAssertNil(ContentRange.parse("0-10/20"))
        XCTAssertNil(ContentRange.parse(""))
        XCTAssertEqual(ContentRange.unsatisfiedTotal("bytes */10000"), 10_000)
        XCTAssertNil(ContentRange.unsatisfiedTotal("bytes */*"))
        XCTAssertNil(ContentRange.unsatisfiedTotal("bytes 0-10/20"))
        // Case/space tolerance.
        XCTAssertEqual(ContentRange.parse("BYTES 0-10/20 ")?.firstByte, 0)
    }

    // MARK: - Fresh requests

    func testFreshRequestAppendsFromZero() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 200, length: expectedTotal),
                                                  resumeOffset: 0, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .append(offset: 0))
        let partial = DownloadRangePolicy.decide(facts: facts(status: 206, range: "bytes 0-9999/10000"),
                                                 resumeOffset: 0, expectedTotal: expectedTotal)
        XCTAssertEqual(partial, .append(offset: 0))
    }

    func testFreshRequestWithUnknownTotalStillAppends() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 200),
                                                  resumeOffset: 0, expectedTotal: nil)
        XCTAssertEqual(decision, .append(offset: 0))
    }

    func testFreshRequestSizeMismatch() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 200, length: 9_000),
                                                  resumeOffset: 0, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .sizeMismatch(expected: expectedTotal, observed: 9_000))
    }

    func testFreshRequestZeroLengthIsAlreadyComplete() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 200, length: 0),
                                                  resumeOffset: 0, expectedTotal: 0)
        XCTAssertEqual(decision, .alreadyComplete)
    }

    // MARK: - Resume

    func testResumeWithExactOffsetAppends() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 206, range: "bytes 5000-9999/10000"),
            resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .append(offset: 5_000))
    }

    func testResumeWithDifferentOffsetRestarts() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 206, range: "bytes 4000-9999/10000"),
            resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .restartFromZero)
    }

    func testResume206WithoutContentRangeRestarts() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 206, etag: "x"),
                                                  resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .restartFromZero)
    }

    func testResumeAnsweredWith200Restarts() {
        // Server ignored Range (or If-Range entity mismatch): body starts at 0.
        let decision = DownloadRangePolicy.decide(facts: facts(status: 200, length: expectedTotal),
                                                  resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .restartFromZero)
    }

    func testResumeOffsetAtOrPastTotalIsAlreadyComplete() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 206, range: "bytes 10000-10000/10000"),
            resumeOffset: 10_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .alreadyComplete)
    }

    func testResumeTotalMismatchFails() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 206, range: "bytes 5000-8999/9000"),
            resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .sizeMismatch(expected: expectedTotal, observed: 9_000))
        let on200 = DownloadRangePolicy.decide(facts: facts(status: 200, length: 9_000),
                                               resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(on200, .sizeMismatch(expected: expectedTotal, observed: 9_000))
    }

    // MARK: - 416

    func test416PastEndIsAlreadyComplete() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 416, range: "bytes 10000-10000/10000"),
            resumeOffset: 10_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .alreadyComplete)
        let unsatisfied = DownloadRangePolicy.decide(
            facts: facts(status: 416, unsatisfiedTotal: 10_000),
            resumeOffset: 10_000, expectedTotal: nil)
        XCTAssertEqual(unsatisfied, .alreadyComplete)
        let errorBodyLengthIsNotTotal = DownloadRangePolicy.decide(
            facts: facts(status: 416, length: 10_000),
            resumeOffset: 10_000, expectedTotal: nil)
        XCTAssertEqual(errorBodyLengthIsNotTotal, .fail(kind: .serverError))
    }

    func test416BeforeEndRestarts() {
        let decision = DownloadRangePolicy.decide(
            facts: facts(status: 416, unsatisfiedTotal: 10_000),
            resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .restartFromZero)
        let missingTotal = DownloadRangePolicy.decide(
            facts: facts(status: 416), resumeOffset: 5_000, expectedTotal: expectedTotal)
        XCTAssertEqual(missingTotal, .fail(kind: .serverError),
                       "an unknown resource total fails safely instead of guessing from the error body")
    }

    func test416OnFreshRequestFails() {
        let decision = DownloadRangePolicy.decide(facts: facts(status: 416),
                                                  resumeOffset: 0, expectedTotal: expectedTotal)
        XCTAssertEqual(decision, .fail(kind: .serverError))
    }

    // MARK: - Error statuses

    func testErrorStatusMapping() {
        XCTAssertEqual(DownloadRangePolicy.decide(facts: facts(status: 401), resumeOffset: 0, expectedTotal: nil),
                       .fail(kind: .auth))
        XCTAssertEqual(DownloadRangePolicy.decide(facts: facts(status: 403), resumeOffset: 0, expectedTotal: nil),
                       .fail(kind: .restricted))
        XCTAssertEqual(DownloadRangePolicy.decide(facts: facts(status: 404), resumeOffset: 5_000, expectedTotal: nil),
                       .fail(kind: .remoteRemoved))
        XCTAssertEqual(DownloadRangePolicy.decide(facts: facts(status: 500), resumeOffset: 0, expectedTotal: nil),
                       .fail(kind: .serverError))
        XCTAssertEqual(DownloadRangePolicy.decide(facts: facts(status: 503), resumeOffset: 5_000, expectedTotal: nil),
                       .fail(kind: .serverError))
        XCTAssertEqual(DownloadRangePolicy.failureKind(forStatus: 418), .serverError)
    }
}
