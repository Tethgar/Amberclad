import XCTest
@testable import PlaybackProbe

final class PlaybackProbeTests: XCTestCase {
    private func resource(id: String, name: String, token: String? = "token") -> ResourcesResponseItem {
        ResourcesResponseItem(clientIdentifier: id, machineIdentifier: id, name: name,
                              accessToken: token, provides: "server", connections: [])
    }

    func testServerSelectorIsParsed() {
        let options = ProbeOptions.parse(["PlaybackProbe", "42", "--server", "server-two"])
        XCTAssertEqual(options.ratingKey, "42")
        XCTAssertEqual(options.serverSelector, "server-two")
    }

    func testServerSelectionRejectsAmbiguityAndHonorsExplicitSelector() throws {
        let first = resource(id: "one", name: "First")
        let second = resource(id: "two", name: "Second")
        XCTAssertThrowsError(try selectPlaybackServer(resources: [first, second], selector: nil))
        XCTAssertEqual(try selectPlaybackServer(resources: [first, second], selector: "two").clientIdentifier,
                       "two")
        XCTAssertThrowsError(try selectPlaybackServer(resources: [first, second], selector: "missing"))
        XCTAssertThrowsError(try selectPlaybackServer(resources: [first, first], selector: "one"))
    }

    func testServerSelectionIgnoresResourcesWithoutTokens() throws {
        let withoutToken = resource(id: "one", name: "First", token: nil)
        let withToken = resource(id: "two", name: "Second")
        XCTAssertEqual(try selectPlaybackServer(resources: [withoutToken, withToken], selector: nil).clientIdentifier,
                       "two")
    }
}
