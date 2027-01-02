import XCTest
@testable import PlexKit

final class PlexServerClientURLTests: XCTestCase {
    private let identity = PlexIdentity(
        clientIdentifier: "test-client", productName: "Amberclad", productVersion: "1.0",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple")

    func testBasePathJoiningNeverDuplicatesSlashes() {
        let cases = [
            ("http://h:32400", "http://h:32400/identity"),
            ("http://h:32400/", "http://h:32400/identity"),
            ("http://h:32400/plex/", "http://h:32400/plex/identity"),
            ("http://h:32400/plex", "http://h:32400/plex/identity"),
        ]
        for (base, expected) in cases {
            let client = PlexServerClient(baseURL: URL(string: base)!, token: "test-token",
                                          identity: identity)
            XCTAssertEqual(client.components("/identity").url?.absoluteString, expected,
                           "base \(base)")
            XCTAssertEqual(client.components("identity").url?.absoluteString, expected,
                           "base \(base), path without leading slash")
        }
    }
}
