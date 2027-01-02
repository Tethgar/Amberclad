import XCTest
@testable import PlexKit

/// Phase 6 Step 5: the per-server token vault — set/get/delete isolation,
/// the Keychain account naming scheme, and the guarantee that one server's
/// token is never returned for another (PLAN §7 Step 5). The production
/// Keychain backend is not exercised here (it could prompt on CI); the
/// injectable closures cover the logic.
final class ServerTokenVaultTests: XCTestCase {
    /// In-memory stand-in for the Keychain backend.
    private final class MemoryBackend: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        var failingDeleteAccount: String?

        var vault: ServerTokenVault {
            ServerTokenVault(
                read: { account in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    return self.items[account]
                },
                write: { account, data in
                    self.lock.lock()
                    self.items[account] = data
                    self.lock.unlock()
                },
                delete: { account in
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    if account == self.failingDeleteAccount {
                        throw NSError(domain: "ServerTokenVaultTests", code: 1)
                    }
                    self.items.removeValue(forKey: account)
                },
                listAccounts: {
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    return Array(self.items.keys)
                })
        }

        /// Raw stored keys — proves the account naming scheme.
        func storedKeys() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return items.keys.sorted()
        }

        func seedRaw(account: String, value: String) {
            lock.lock()
            defer { lock.unlock() }
            items[account] = Data(value.utf8)
        }

        func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return items.count
        }
    }

    private var backend: MemoryBackend!
    private var vault: ServerTokenVault!

    override func setUp() {
        super.setUp()
        backend = MemoryBackend()
        vault = backend.vault
    }

    func testSetGetDeletePerServer() throws {
        try vault.setToken("token-a", forServer: "server-a")
        try vault.setToken("token-b", forServer: "server-b")
        XCTAssertEqual(try vault.token(forServer: "server-a"), "token-a")
        XCTAssertEqual(try vault.token(forServer: "server-b"), "token-b")
        try vault.removeToken(forServer: "server-a")
        XCTAssertNil(try vault.token(forServer: "server-a"))
        XCTAssertEqual(try vault.token(forServer: "server-b"), "token-b",
                       "removing one server's token leaves the other intact")
    }

    func testRemoveAllTokensClearsEveryServerToken() throws {
        try vault.setToken("token-a", forServer: "server-a")
        try vault.setToken("token-b", forServer: "server-b")
        backend.seedRaw(account: "accountJWT", value: "not-a-server-token")
        try vault.removeAllTokens()
        XCTAssertEqual(backend.storedKeys(), ["accountJWT"],
                       "sign-out clears every serverToken.* entry but leaves non-vault Keychain items")
    }

    func testMissingServerReturnsNil() throws {
        XCTAssertNil(try vault.token(forServer: "never-stored"))
        try vault.removeToken(forServer: "never-stored") // not an error
    }

    func testTokensAreIsolatedPerServer() throws {
        // The core guarantee: one server's token is never handed to another.
        try vault.setToken("alpha-secret", forServer: "111")
        try vault.setToken("beta-secret", forServer: "222")
        try vault.setToken("gamma-secret", forServer: "333")
        XCTAssertEqual(try vault.token(forServer: "111"), "alpha-secret")
        XCTAssertEqual(try vault.token(forServer: "222"), "beta-secret")
        XCTAssertEqual(try vault.token(forServer: "333"), "gamma-secret")
        XCTAssertNil(try vault.token(forServer: "11")) // prefix-collision server id
        XCTAssertNil(try vault.token(forServer: "1112")) // suffix-collision server id
    }

    func testAccountNamingScheme() throws {
        try vault.setToken("t", forServer: "Living Room")
        XCTAssertEqual(vault.accountName(forServer: "Living Room"), "serverToken.Living Room")
        XCTAssertEqual(backend.storedKeys(), ["serverToken.Living Room"],
                       "tokens are stored under serverToken.<serverID>")
    }

    func testOverwriteReplacesToken() throws {
        try vault.setToken("old", forServer: "srv")
        try vault.setToken("new", forServer: "srv")
        XCTAssertEqual(try vault.token(forServer: "srv"), "new")
        XCTAssertEqual(backend.count(), 1, "overwrite replaces, never duplicates")
    }

    func testEmptyTokenRemovesEntry() throws {
        try vault.setToken("t", forServer: "srv")
        try vault.setToken("", forServer: "srv") // empty == removal
        XCTAssertNil(try vault.token(forServer: "srv"))
        XCTAssertEqual(backend.count(), 0)
    }

    func testRemoveAllTokensAttemptsRemainingEntriesAfterDeleteFailure() throws {
        try vault.setToken("token-a", forServer: "server-a")
        try vault.setToken("token-b", forServer: "server-b")
        backend.failingDeleteAccount = "serverToken.server-a"

        XCTAssertThrowsError(try vault.removeAllTokens())
        XCTAssertEqual(backend.storedKeys(), ["serverToken.server-a"],
                       "the other entry is still attempted and removed")
    }

    func testRemoveAllTokensSurfacesListingFailure() {
        let vault = ServerTokenVault(
            read: { _ in nil },
            write: { _, _ in },
            delete: { _ in },
            listAccounts: { throw NSError(domain: "ServerTokenVaultTests", code: 2) })
        XCTAssertThrowsError(try vault.removeAllTokens())
    }

    func testKeychainBackedVaultConstructs() {
        // Construction only — unit tests never touch the real Keychain
        // (it can prompt after signature changes).
        let vault = ServerTokenVault.keychainBacked
        XCTAssertEqual(vault.accountName(forServer: "x"), "serverToken.x")
    }
}
