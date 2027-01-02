import XCTest
@testable import AmberProbe

@MainActor
final class AmberProbeTests: XCTestCase {
    private func profile(id: String, title: String) -> Probe.HomeUserProfile {
        Probe.HomeUserProfile(id: id, title: title, admin: nil, restricted: nil,
                              hasPassword: nil, guest: nil)
    }

    func testTargetParsingPreservesHTTPSAndRejectsMalformedTargets() throws {
        let probe = Probe()
        XCTAssertEqual(try probe.parseTarget("https://server.example:32400/").absoluteString,
                       "https://server.example:32400/")
        XCTAssertEqual(try probe.parseTarget("server.example:32400").scheme, "http")
        XCTAssertThrowsError(try probe.parseTarget("ftp://server.example"))
        XCTAssertThrowsError(try probe.parseTarget("http://"))
    }

    func testBodyPreviewRedactsAccountServerAndClientSecrets() {
        let probe = Probe()
        probe.state = ProbeState(clientIdentifier: "client-id", keyID: "key",
                                 privateKeyBase64: "", authToken: "account-secret",
                                 tokenKind: nil, obtainedAt: nil, accountUserID: nil,
                                 accountTitle: nil)
        probe.rememberSensitiveHeaders(["X-Plex-Token": "server-secret"])
        let preview = probe.redactedBodyPreview(
            Data("account-secret server-secret client-id".utf8))
        XCTAssertFalse(preview.contains("account-secret"))
        XCTAssertFalse(preview.contains("server-secret"))
        XCTAssertFalse(preview.contains("client-id"))
        XCTAssertTrue(preview.contains("<redacted-token>"))
        XCTAssertTrue(preview.contains("<redacted-client>"))
    }

    func testResponseBorneTokenShapesAreRedacted() {
        let probe = Probe()
        probe.state = ProbeState(clientIdentifier: "client-id", keyID: "key",
                                 privateKeyBase64: "", authToken: nil,
                                 tokenKind: nil, obtainedAt: nil, accountUserID: nil,
                                 accountTitle: nil)
        let json = Data("{\"authToken\":\"pin-secret\",\"accessToken\":\"resource-secret\",\"note\":\"Bearer header-secret\"}".utf8)
        let preview = probe.redactedBodyPreview(json)
        XCTAssertFalse(preview.contains("pin-secret"))
        XCTAssertFalse(preview.contains("resource-secret"))
        XCTAssertFalse(preview.contains("header-secret"))
        let xml = probe.redactedBodyPreview(Data("<Part authToken=\"xml-secret\" token=\"query-secret\" />".utf8))
        XCTAssertFalse(xml.contains("xml-secret"))
        XCTAssertFalse(xml.contains("query-secret"))
        let query = probe.redactedBodyPreview(Data("https://example.test/?X-Plex-Token=query-secret&ok=1".utf8))
        XCTAssertFalse(query.contains("query-secret"))
        XCTAssertTrue(query.contains("ok=1"))

        let additionalFields = probe.redactedBodyPreview(Data("{\"authenticationToken\":\"auth-secret\",\"deviceJWT\":\"jwt-secret\"}".utf8))
        XCTAssertFalse(additionalFields.contains("auth-secret"))
        XCTAssertFalse(additionalFields.contains("jwt-secret"))
        let spacedXML = probe.redactedBodyPreview(Data("<Part authenticationToken='auth secret' />".utf8))
        XCTAssertFalse(spacedXML.contains("auth secret"))
        let xmlElement = probe.redactedBodyPreview(Data("<authToken>element-secret</authToken>".utf8))
        XCTAssertFalse(xmlElement.contains("element-secret"))
        let malformed = probe.redactedBodyPreview(Data("authToken=secret with space".utf8))
        XCTAssertEqual(malformed, "<redacted token-bearing response>")
    }

    func testHomeProfileDeduplicationAndAmbiguousSelection() throws {
        let first = profile(id: "1", title: "Same")
        let duplicate = profile(id: "1", title: "Same")
        let other = profile(id: "2", title: "Same")
        XCTAssertEqual(Probe.deduplicateHomeProfiles([first, duplicate, other]).count, 2)
        XCTAssertEqual(try Probe.selectHomeProfile([first, other], query: "1").id, "1")
        XCTAssertThrowsError(try Probe.selectHomeProfile([first, other], query: "same"))
    }

    func testSanitizationRedactsSecretsButKeepsArtworkPaths() {
        let value = Probe.sanitize([
            "accessToken": "secret",
            "thumb": "/library/metadata/1/thumb",
            "note": "https://example.test/?X-Plex-Token=secret&ok=1",
        ]) as? [String: Any]
        XCTAssertEqual(value?["accessToken"] as? String, "<redacted>")
        XCTAssertEqual(value?["thumb"] as? String, "/library/metadata/1/thumb")
        XCTAssertFalse((value?["note"] as? String ?? "").contains("secret"))
    }
}
