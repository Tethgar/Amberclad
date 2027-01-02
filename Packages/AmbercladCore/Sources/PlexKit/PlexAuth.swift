import Foundation
import CryptoKit
import Security

/// Owns the device identity credentials: the client identifier
/// (UserDefaults), the Ed25519 device signing key and the Plex account JWT
/// (Keychain, `kSecAttrAccessibleAfterFirstUnlock`). Tokens never leave this
/// actor and are never logged (PLAN.md §3.3).
///
/// The client identifier is stable for a signed-in session (restored from
/// UserDefaults), but each sign-in rotates the whole identity — identifier,
/// key and key id — because Plex refuses to re-enroll a client identifier
/// that has signed in before (`PUT /api/v2/pins/link` answers 401 for it).
public actor PlexAuth {
    public static let keychainService = "com.amberclad.app.credentials"
    private static let clientIdentifierDefaultsKey = "amberclad.clientIdentifier"
    private static let tokenObtainedAtDefaultsKey = "amberclad.accountTokenObtainedAt"

    /// Thread-safe snapshot of the current identity so `currentIdentity` stays
    /// synchronous (`nonisolated`) while sign-in can replace the identity.
    private final class IdentityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: PlexIdentity
        init(_ value: PlexIdentity) { self.value = value }
        var identity: PlexIdentity {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set(_ newValue: PlexIdentity) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private let identityBox: IdentityBox
    private let productVersion: String
    private let defaults: UserDefaults
    /// Injectable Keychain operations; production uses the Security-backed
    /// static helpers, while tests can deny reads without prompting.
    private let readKeychain: @Sendable (String) throws -> Data?
    private let writeKeychain: @Sendable (String, Data) throws -> Void
    private let deleteKeychain: @Sendable (String) throws -> Void

    public init(productVersion: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.readKeychain = { account in try PlexAuth.keychainCopy(account: account) }
        self.writeKeychain = { account, data in try PlexAuth.keychainSet(account: account, data: data) }
        self.deleteKeychain = { account in try PlexAuth.keychainDelete(account: account) }
        self.productVersion = productVersion
        let identifier: String
        if let existing = defaults.string(forKey: Self.clientIdentifierDefaultsKey), !existing.isEmpty {
            identifier = existing
        } else {
            identifier = UUID().uuidString.lowercased()
            defaults.set(identifier, forKey: Self.clientIdentifierDefaultsKey)
        }
        identityBox = IdentityBox(PlexIdentity.current(clientIdentifier: identifier,
                                                      productVersion: productVersion))
        session = PlexURLSession.ephemeral
    }

    public nonisolated var currentIdentity: PlexIdentity { identityBox.identity }

    // MARK: - Device key (Ed25519)

    private func deviceKey() throws -> Curve25519.Signing.PrivateKey {
        if let data = try readKeychain("deviceKey"),
           let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
            return key
        }
        return try rotateDeviceKey()
    }

    /// Generates and stores a brand-new Ed25519 device signing key and key id.
    /// Both are written before any JWK is built; a partial write throws out of
    /// the sign-in attempt, and the next rotation re-creates both.
    @discardableResult
    private func rotateDeviceKey() throws -> Curve25519.Signing.PrivateKey {
        let key = Curve25519.Signing.PrivateKey()
        try writeKeychain("deviceKey", key.rawRepresentation)
        try writeKeychain("deviceKeyID", Data(Self.randomBase64URL(bytes: 12).utf8))
        return key
    }

    private func keyID() throws -> String {
        if let data = try readKeychain("deviceKeyID"),
           let value = String(data: data, encoding: .utf8), !value.isEmpty {
            return value
        }
        let value = Self.randomBase64URL(bytes: 12)
        try writeKeychain("deviceKeyID", Data(value.utf8))
        return value
    }

    private static func randomBase64URL(bytes: Int) -> String {
        Base64URL.encode(Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }))
    }

    func jwk() throws -> [String: Any] {
        let key = try deviceKey()
        return [
            "kty": "OKP",
            "crv": "Ed25519",
            "x": Base64URL.encode(key.publicKey.rawRepresentation),
            "kid": try keyID(),
            "alg": "EdDSA",
        ]
    }

    /// Signed short-lived device JWT used to poll a PIN (payload verified
    /// against the live Phase 0a flow).
    public func signedDeviceJWT(now: Date = Date()) throws -> String {
        let key = try deviceKey()
        let timestamp = Int(now.timeIntervalSince1970)
        let header: [String: Any] = ["alg": "EdDSA", "kid": try keyID()]
        let payload: [String: Any] = [
            "aud": "plex.tv",
            "iss": currentIdentity.clientIdentifier,
            "iat": timestamp - 5,
            "exp": timestamp + 600,
        ]
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let signingInput = "\(Base64URL.encode(headerData)).\(Base64URL.encode(payloadData))"
        let signature = try key.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(Base64URL.encode(signature))"
    }

    // MARK: - Account JWT

    public var accountToken: String? {
        get throws {
            guard let data = try readKeychain("accountJWT") else { return nil }
            let value = String(data: data, encoding: .utf8)
            return (value?.isEmpty == false) ? value : nil
        }
    }

    public func setAccountToken(_ token: String?) throws {
        if let token, !token.isEmpty {
            try writeKeychain("accountJWT", Data(token.utf8))
            defaults.set(Date().timeIntervalSince1970, forKey: Self.tokenObtainedAtDefaultsKey)
        } else {
            try deleteKeychain("accountJWT")
            defaults.removeObject(forKey: Self.tokenObtainedAtDefaultsKey)
        }
    }

    public var tokenObtainedAt: Date? {
        let timestamp = defaults.double(forKey: Self.tokenObtainedAtDefaultsKey)
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }

    /// Removes only the account token; the device identity (client ID + key)
    /// survives sign-out and is replaced at the next sign-in (Plex cannot
    /// re-enroll an already-used identity in the browser PIN flow).
    public func signOut() throws {
        try setAccountToken(nil)
    }

    // MARK: - PIN (JWT) sign-in flow

    public struct PinChallenge: Sendable, Hashable {
        public var pinID: Int
        public var code: String
        public var authURL: URL
    }

    private let session: URLSession

    init?(identity: PlexIdentity, session: URLSession = PlexURLSession.ephemeral, defaultsSuite: String,
         readKeychain: @escaping @Sendable (String) throws -> Data? = { account in
             try PlexAuth.keychainCopy(account: account)
         },
         writeKeychain: @escaping @Sendable (String, Data) throws -> Void = { account, data in
             try PlexAuth.keychainSet(account: account, data: data)
         },
         deleteKeychain: @escaping @Sendable (String) throws -> Void = { account in
             try PlexAuth.keychainDelete(account: account)
         }) {
        // Resolve the non-Sendable Foundation object inside the actor rather
        // than passing it across the test caller's isolation boundary. An
        // invalid suite fails construction instead of silently using standard.
        guard let defaults = UserDefaults(suiteName: defaultsSuite) else { return nil }
        self.identityBox = IdentityBox(identity)
        self.productVersion = identity.productVersion
        self.session = session
        self.defaults = defaults
        self.readKeychain = readKeychain
        self.writeKeychain = writeKeychain
        self.deleteKeychain = deleteKeychain
    }

    /// Replaces the full device identity — client identifier, Ed25519 key and
    /// key id — for a new sign-in. The three stores (UserDefaults + two
    /// Keychain items) cannot be written atomically; if any write throws the
    /// in-memory identity is not updated and the next sign-in rotates again,
    /// so a partial state is never used for a PIN.
    ///
    /// Plex's browser PIN-link flow (`PUT /api/v2/pins/link` from the
    /// app.plex.tv auth page) rejects a client identifier that has already
    /// signed in, with HTTP 401 error 1001 "User could not be authenticated"
    /// (observed live 2026-12-25: four previously-enrolled identifiers all
    /// failed, every fresh identifier linked cleanly). Plex also binds each
    /// strong PIN's JWK `kid` to the device and answers HTTP 422 error 1096
    /// ("...its kid belongs to another device. Sign in again with a new key")
    /// when a stored key is in that state. Both remedies point the same way:
    /// a sign-in must use an identity Plex has never seen, so each sign-in
    /// starts from a fresh identifier + keypair + kid.
    private func rotateDeviceIdentity() throws {
        let identifier = UUID().uuidString.lowercased()
        defaults.set(identifier, forKey: Self.clientIdentifierDefaultsKey)
        try rotateDeviceKey()
        identityBox.set(PlexIdentity.current(clientIdentifier: identifier, productVersion: productVersion))
    }

    /// Creates a strong PIN bound to this device key. Returns `nil` when Plex
    /// immediately handed back an auth token (reused PIN); otherwise the
    /// challenge the UI shows while the user authorizes in the browser.
    public func createPinChallenge() async throws -> PinChallenge? {
        try rotateDeviceIdentity()
        PlexDiagnostics.note("sign-in: fresh device identity generated")
        var headers = currentIdentity.headers()
        headers["Content-Type"] = "application/json"
        let body = try JSONSerialization.data(withJSONObject: ["jwk": try jwk(), "strong": true])
        let (data, _) = try await cloudRequest(url: URL(string: "https://clients.plex.tv/api/v2/pins")!,
                                               method: "POST", headers: headers, body: body, label: "Create PIN")
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pinID = object["id"] as? Int,
              let code = object["code"] as? String else {
            throw PlexAPIError.decoding("PIN response missing id/code")
        }
        if let existing = object["authToken"] as? String, !existing.isEmpty {
            try setAccountToken(existing)
            PlexDiagnostics.note("PIN \(pinID) already authorized — token returned immediately")
            return nil
        }
        // Strong (JWK-bound) PINs return a long machine code that human code
        // entry pages (plex.tv/link, 4 chars) cannot accept — the proven entry
        // point (Phase 0a live verification) is the deep link with the code
        // prefilled. The code is still shown in the UI for reference.
        let authURLString = "https://app.plex.tv/auth#?clientID=\(currentIdentity.clientIdentifier)&code=\(code)&context%5Bdevice%5D%5Bproduct%5D=Amberclad"
        guard let authURL = URL(string: authURLString) else {
            throw PlexAPIError.invalidResponse("Could not build Plex auth URL")
        }
        return PinChallenge(pinID: pinID, code: code, authURL: authURL)
    }

    /// One poll of the PIN endpoint with a fresh device JWT. Returns the
    /// account token once authorized; `nil` means "not yet" (keep polling).
    /// Throws on hard failures (498/422/429 per the Phase 0a findings).
    public func pollPin(pinID: Int) async throws -> String? {
        var components = URLComponents(string: "https://clients.plex.tv/api/v2/pins/\(pinID)")!
        components.queryItems = [URLQueryItem(name: "deviceJWT", value: try signedDeviceJWT())]
        let headers = currentIdentity.headers()
        let (data, http) = try await cloudRequest(url: components.url!, method: "GET",
                                                  headers: headers, body: nil, label: "Poll PIN")
        _ = http
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = object["authToken"] as? String, !token.isEmpty else {
            return nil
        }
        try setAccountToken(token)
        PlexDiagnostics.note("PIN \(pinID) authorized — account token stored")
        return token
    }

    // MARK: - Shared cloud request helper (also used by PlexCloudClient)

    func cloudRequest(url: URL, method: String, headers: [String: String],
                      body: Data?, label: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        request.httpBody = body
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse(label)
        }
        if !(200..<300).contains(http.statusCode) {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return (data, http)
    }

    // MARK: - Keychain

    private static func keychainQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
    }

    static func keychainSet(account: String, data: Data) throws {
        try? keychainDelete(account: account)
        var query = keychainQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // Delete was denied or raced; overwrite in place instead.
            status = SecItemUpdate(keychainQuery(account: account) as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else {
            logKeychainFailure("add", account: account, status: status)
            throw PlexAPIError.transport(keychainErrorMessage(operation: "store", account: account, status: status))
        }
    }

    enum KeychainReadStatus: Equatable {
        case found
        case missing
        case denied
        case failed
    }

    /// Security statuses are not all “missing”: an ACL/user denial must abort
    /// the active PIN flow rather than rotating the device identity.
    static func keychainReadStatus(_ status: OSStatus) -> KeychainReadStatus {
        switch status {
        case errSecSuccess: return .found
        case errSecItemNotFound: return .missing
        case errSecUserCanceled, errSecInteractionNotAllowed, errSecAuthFailed: return .denied
        default: return .failed
        }
    }

    static func keychainCopy(account: String) throws -> Data? {
        var query = keychainQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch Self.keychainReadStatus(status) {
        case .found:
            return result as? Data
        case .missing:
            return nil
        case .denied:
            // A denied read is not a missing item. In particular, rotating a
            // device key after an ACL denial would bind an active PIN to a new
            // identity and make the next poll fail with Plex 422.
            logKeychainFailure("read (denied/not allowed)", account: account, status: status)
            throw PlexAPIError.transport(keychainErrorMessage(operation: "read", account: account, status: status))
        case .failed:
            logKeychainFailure("read", account: account, status: status)
            throw PlexAPIError.transport(keychainErrorMessage(operation: "read", account: account, status: status))
        }
    }

    /// All generic-password account names stored under this app's keychain
    /// service (used to remove every per-server token on sign-out, including
    /// tokens cached for other Plex Home profiles). Reads attributes only —
    /// secret data is never requested or returned.
    static func keychainAccountNames() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else {
            PlexDiagnostics.note("keychain account listing failed: \(status)")
            throw PlexAPIError.transport(keychainErrorMessage(operation: "list", account: keychainService, status: status))
        }
        guard let items = result as? [[String: Any]] else {
            throw PlexAPIError.decoding("Keychain account listing returned an unexpected shape")
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    static func keychainDelete(account: String) throws {
        let status = SecItemDelete(keychainQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            logKeychainFailure("delete", account: account, status: status)
            throw PlexAPIError.transport(keychainErrorMessage(operation: "delete", account: account, status: status))
        }
    }

    private static func logKeychainFailure(_ operation: String, account: String, status: OSStatus) {
        PlexDiagnostics.note("keychain \(operation) failed for \(account): \(status)")
    }

    private static func keychainErrorMessage(operation: String, account: String, status: OSStatus) -> String {
        var message = "Keychain \(operation) failed (\(status)) for \(account)."
        if status == errSecUserCanceled || status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            message += " Access was denied — click \"Always Allow\" on the keychain dialog, or remove the "
                + "\"\(keychainService)\" items in Keychain Access and try again."
        }
        return message
    }
}
