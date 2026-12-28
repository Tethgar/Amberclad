import XCTest
@testable import SyncKit
import PlexKit

/// Phase 4 Step 3: transport error classification feeds the engine's
/// retry / drop / park decisions.
final class SyncFailureClassifierTests: XCTestCase {
    func testClassifyPlexErrors() {
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.transport("timed out")), .transport)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.tokenExpired), .auth)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 401, snippet: "")), .auth)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 403, snippet: "")), .auth)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 498, snippet: "")), .auth)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 404, snippet: "")), .notFound)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 410, snippet: "")), .notFound)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 429, snippet: "")), .rateLimited)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 500, snippet: "")), .server(500))
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 503, snippet: "")), .server(503))
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 400, snippet: "")), .client(400))
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.http(status: 418, snippet: "")), .client(418))
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.decoding("bad json")), .decoding)
        XCTAssertEqual(SyncFailureClassifier.classify(PlexAPIError.invalidResponse("server")), .decoding)
    }

    func testClassifyPassesThroughSyncFailureAndDefaultsUnknownToTransport() {
        XCTAssertEqual(SyncFailureClassifier.classify(SyncFailure.rateLimited), .rateLimited)
        XCTAssertEqual(SyncFailureClassifier.classify(SyncFailure.server(502)), .server(502))
        struct RawNetworkError: Error {}
        XCTAssertEqual(SyncFailureClassifier.classify(RawNetworkError()), .transport,
                       "unknown errors are retryable connectivity failures, never drops")
    }
}
