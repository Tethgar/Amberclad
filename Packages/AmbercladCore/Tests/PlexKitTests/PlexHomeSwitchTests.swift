import XCTest
@testable import PlexKit

/// Plex Home switching exchange: request shape (account token header, PIN in
/// the query parameter), token parsing (JSON + XML), and the PIN/auth error
/// mappings the switcher UI relies on.
final class PlexHomeSwitchTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        StubURLProtocol.box.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    private func client() -> PlexCloudClient {
        let identity = PlexIdentity(
            clientIdentifier: "test-client",
            productName: "Amberclad",
            productVersion: "0.1.1",
            platform: "Mac",
            platformVersion: "26.4",
            deviceName: "Test Mac",
            deviceVendor: "Apple"
        )
        return PlexCloudClient(identity: identity, session: session)
    }

    func testSwitchSendsAccountTokenAndParsesJSONAuthToken() async throws {
        StubURLProtocol.box.defaultResponse = (
            201,
            Data(#"{"id":123,"uuid":"profile-uuid","title":"Test","authToken":"switched-user-token-123"}"#.utf8)
        )
        let token = try await client().switchHomeUser(id: "456", accountToken: "account-jwt", pin: nil)
        XCTAssertEqual(token, "switched-user-token-123")
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/home/users/456/switch")
        XCTAssertNil(request.url?.query, "unprotected switch must not send a pin parameter")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Token"), "account-jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Plex-Pin"))
    }

    func testSwitchSendsPinAsQueryParameterAndParsesXMLToken() async throws {
        StubURLProtocol.box.defaultResponse = (
            200,
            Data(#"<user id="123" authenticationToken="xml-switched-token-456"/>"#.utf8)
        )
        let token = try await client().switchHomeUser(id: "456", accountToken: "account-jwt", pin: "1234")
        XCTAssertEqual(token, "xml-switched-token-456")
        let request = try XCTUnwrap(StubURLProtocol.box.requests.last)
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "pin", value: "1234")])
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Plex-Pin"),
                     "PIN rides in the query parameter, never a header")
    }

    func testSwitchMissingPinMaps1041ToPinRequired() async throws {
        StubURLProtocol.box.defaultResponse = (
            403,
            Data(#"{"errors":[{"code":1041,"message":"Invalid PIN","status":403}]}"#.utf8)
        )
        do {
            _ = try await client().switchHomeUser(id: "456", accountToken: "account-jwt", pin: nil)
            XCTFail("expected pinRequired")
        } catch let error as PlexHomeSwitchError {
            XCTAssertEqual(error, .pinRequired)
        }
    }

    func testSwitchWrongPinMaps1041ToPinRejected() async throws {
        StubURLProtocol.box.defaultResponse = (
            403,
            Data(#"{"errors":[{"code":1041,"message":"Invalid PIN","status":403}]}"#.utf8)
        )
        do {
            _ = try await client().switchHomeUser(id: "456", accountToken: "account-jwt", pin: "0000")
            XCTFail("expected pinRejected")
        } catch let error as PlexHomeSwitchError {
            XCTAssertEqual(error, .pinRejected)
        }
    }

    func testSwitch401WithoutPinCodeMapsTokenRejected() async throws {
        StubURLProtocol.box.defaultResponse = (401, Data(#"{"errors":[{"code":1001}]}"#.utf8))
        do {
            _ = try await client().switchHomeUser(id: "456", accountToken: "stale-jwt", pin: nil)
            XCTFail("expected tokenRejected")
        } catch let error as PlexHomeSwitchError {
            XCTAssertEqual(error, .tokenRejected)
        }
    }

    func testHomeUsersParserCapturesProtectedAndAdminFlags() throws {
        let xml = """
        <MediaContainer size="3">
          <User id="1" title="Owner" admin="1" guest="0" restricted="0" protected="1" hasPassword="1" thumb="https://plex.tv/users/111/avatar?c=0"/>
          <User id="2" title="Kid" homeAdmin="0" guest="0" restricted="1" hasPassword="0"/>
          <User id="3" title="Guest" guest="1"/>
        </MediaContainer>
        """
        let users = PlexHomeUsersXMLParser.parse(Data(xml.utf8))
        XCTAssertEqual(users.map(\.id), ["1", "2", "3"])
        XCTAssertTrue(users[0].homeAdmin)
        XCTAssertTrue(users[0].hasPassword)
        XCTAssertFalse(users[0].guest)
        XCTAssertEqual(users[0].thumb, "https://plex.tv/users/111/avatar?c=0")
        XCTAssertNil(users[1].thumb)
        XCTAssertTrue(users[1].restricted)
        XCTAssertFalse(users[1].hasPassword)
        XCTAssertTrue(users[2].guest)
        XCTAssertFalse(users[2].homeAdmin)
    }

    func testCachedHomeUserRoundTripsFlagsAndAvatar() {
        let user = PlexHomeUser(id: "2", title: "Kid", guest: false, homeAdmin: false,
                                email: nil, username: nil, hasPassword: true, restricted: true,
                                thumb: "https://plex.tv/users/222/avatar?c=42")
        let restored = user.toCachedHomeUser().toHomeUser()
        XCTAssertEqual(restored, user)
    }

    func testRedactorStripsPinAndAuthenticationToken() {
        let redacted = PlexRedactor.redact(
            "GET https://plex.tv/switch?pin=1234 authenticationToken=abc123token X-Plex-Token=zzz999")
        XCTAssertFalse(redacted.contains("1234"))
        XCTAssertFalse(redacted.contains("abc123token"))
        XCTAssertFalse(redacted.contains("zzz999"))
        XCTAssertTrue(redacted.contains("pin=<redacted>"))
        XCTAssertTrue(redacted.contains("authenticationToken=<redacted>"))
        let xml = PlexRedactor.redact(#"<user authenticationToken="xmlsecret123" id="1"/>"#)
        XCTAssertFalse(xml.contains("xmlsecret123"))
    }

    func testAccountParserCapturesAvatarThumb() throws {
        let data = Data(#"{"id":123456787,"title":"Owner","thumb":"https://plex.tv/users/111/avatar?c=99"}"#.utf8)
        let account = try PlexCloudClient.parseAccount(data)
        XCTAssertEqual(account.id, "123456787")
        XCTAssertEqual(account.thumb, "https://plex.tv/users/111/avatar?c=99")
    }
}
