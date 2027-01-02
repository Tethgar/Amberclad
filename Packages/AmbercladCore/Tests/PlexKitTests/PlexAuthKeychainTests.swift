import XCTest
import Security
import CryptoKit
@testable import PlexKit

private final class FakeKeychain: @unchecked Sendable {
    enum TestError: Error { case denied }
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var denied = false
    private var writes = 0

    func read(_ account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if denied { throw TestError.denied }
        return items[account]
    }

    func write(_ account: String, _ data: Data) {
        lock.lock()
        items[account] = data
        writes += 1
        lock.unlock()
    }

    func delete(_ account: String) {
        lock.lock()
        items.removeValue(forKey: account)
        lock.unlock()
    }

    func seed(_ account: String, _ data: Data) {
        lock.lock()
        items[account] = data
        lock.unlock()
    }

    func setDenied(_ value: Bool) {
        lock.lock()
        denied = value
        lock.unlock()
    }

    func writeCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }
}

final class PlexAuthKeychainTests: XCTestCase {
    func testReadStatusDistinguishesMissingItemsFromDeniedReads() {
        XCTAssertEqual(PlexAuth.keychainReadStatus(errSecSuccess), .found)
        XCTAssertEqual(PlexAuth.keychainReadStatus(errSecItemNotFound), .missing)
        for status in [errSecUserCanceled, errSecInteractionNotAllowed, errSecAuthFailed] {
            XCTAssertEqual(PlexAuth.keychainReadStatus(status), .denied,
                           "denial must abort rather than be treated as a missing key")
        }
        XCTAssertEqual(PlexAuth.keychainReadStatus(errSecUnimplemented), .failed)
    }

    private func makeAuth(backend: FakeKeychain, session: URLSession,
                          defaultsSuite: String) -> PlexAuth? {
        PlexAuth(identity: .current(clientIdentifier: "test-client", productVersion: "1"),
                 session: session, defaultsSuite: defaultsSuite,
                 readKeychain: { try backend.read($0) },
                 writeKeychain: { backend.write($0, $1) },
                 deleteKeychain: { backend.delete($0) })
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeDefaultsSuite() -> String {
        "PlexAuthKeychainTests-\(UUID().uuidString)"
    }

    func testChallengeCreationReadDenialDoesNotRotateOrRequest() async throws {
        let backend = FakeKeychain()
        backend.seed("deviceKey", Curve25519.Signing.PrivateKey().rawRepresentation)
        backend.seed("deviceKeyID", Data("key-id".utf8))
        let suite = makeDefaultsSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (200, Data("{\"id\":1,\"code\":\"1234\"}".utf8))
        let auth = try XCTUnwrap(makeAuth(backend: backend, session: makeSession(), defaultsSuite: suite))
        backend.setDenied(true)

        do {
            _ = try await auth.createPinChallenge()
            XCTFail("a denied device-key read must abort challenge creation")
        } catch {}
        XCTAssertEqual(backend.writeCount(), 2,
                       "only the initial fresh-identity writes may occur; denial must not rotate again")
        XCTAssertEqual(StubURLProtocol.box.requests.count, 0,
                       "challenge creation must not issue a request after the read denial")
    }

    func testPollReadDenialDoesNotRotateOrRequest() async throws {
        let backend = FakeKeychain()
        backend.seed("deviceKey", Curve25519.Signing.PrivateKey().rawRepresentation)
        backend.seed("deviceKeyID", Data("key-id".utf8))
        let suite = makeDefaultsSuite()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        StubURLProtocol.box.reset()
        StubURLProtocol.box.defaultResponse = (200, Data("{\"id\":1,\"code\":\"1234\"}".utf8))
        let auth = try XCTUnwrap(makeAuth(backend: backend, session: makeSession(), defaultsSuite: suite))
        let challenge = try await auth.createPinChallenge()
        let pinID = try XCTUnwrap(challenge).pinID
        backend.setDenied(true)
        let writesBefore = backend.writeCount()
        let requestsBefore = StubURLProtocol.box.requests.count

        do {
            _ = try await auth.pollPin(pinID: pinID)
            XCTFail("a denied device-key read must abort PIN polling")
        } catch {}
        XCTAssertEqual(backend.writeCount(), writesBefore,
                       "polling denial must not rotate the device key or key id")
        XCTAssertEqual(StubURLProtocol.box.requests.count, requestsBefore,
                       "polling denial must happen before any network request")
    }
}
