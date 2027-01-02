import AppKit
import CryptoKit
import Foundation
import PlexKit
import Security

// Phase 0 diagnostic probe for Amberclad. Not shipping app code.
// State is kept outside the repository with owner-only permissions.

struct ProbeConfiguration {
    let product = "Amberclad"
    let version = "0.1.0-phase0"
    let platform = "macOS"
    let platformVersion = "27.3"

    var stateDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["AMBERPROBE_STATE_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/amberclad-probe", isDirectory: true)
    }

    var stateFile: URL { stateDirectory.appendingPathComponent("state.json") }
}

struct ProbeState: Codable {
    var clientIdentifier: String
    var keyID: String
    var privateKeyBase64: String
    var authToken: String?
    var tokenKind: String?
    var obtainedAt: Date?
    var accountUserID: Int?
    var accountTitle: String?
}

struct CommandError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

enum JSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func array(_ data: Data) -> [Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [Any]
    }
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func randomBase64URL(bytes count: Int = 18) -> String {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
    return base64URL(Data(bytes))
}

func iso8601(_ date: Date) -> String {
    ISO8601DateFormatter().string(from: date)
}

@MainActor
final class Probe {
    let config = ProbeConfiguration()
    var state: ProbeState!
    /// Header values used by the current request are retained only in memory
    /// so response previews cannot echo a bearer token into logs or fixtures.
    private var sensitiveHeaderValues: Set<String> = []

    // MARK: - State

    func loadOrCreateState() throws {
        let fm = FileManager.default
        let dir = config.stateDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        if fm.fileExists(atPath: config.stateFile.path) {
            let data = try Data(contentsOf: config.stateFile)
            state = try JSONDecoder().decode(ProbeState.self, from: data)
            return
        }

        let privateKey = Curve25519.Signing.PrivateKey()
        let newState = ProbeState(
            clientIdentifier: UUID().uuidString.lowercased(),
            keyID: randomBase64URL(bytes: 12),
            privateKeyBase64: privateKey.rawRepresentation.base64EncodedString(),
            authToken: nil,
            tokenKind: nil,
            obtainedAt: nil,
            accountUserID: nil,
            accountTitle: nil
        )
        state = newState
        try saveState()
    }

    func saveState() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: config.stateDirectory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: config.stateFile, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.stateFile.path)
    }

    /// Plex's browser PIN-link flow rejects a client identifier that has
    /// already signed in (HTTP 401 error 1001, observed live 2026-12-25 —
    /// the same finding `PlexAuth.rotateDeviceIdentity()` encodes for the
    /// app), and Plex binds each strong PIN's JWK `kid` to the device
    /// (422 error 1096 on a stale key). Every sign-in therefore starts from
    /// an identity Plex has never seen: fresh identifier + keypair + kid.
    func rotateIdentity() throws {
        state.clientIdentifier = UUID().uuidString.lowercased()
        state.keyID = randomBase64URL(bytes: 12)
        state.privateKeyBase64 = Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString()
        try saveState()
    }

    func signingKey() throws -> Curve25519.Signing.PrivateKey {
        guard let raw = Data(base64Encoded: state.privateKeyBase64) else {
            throw CommandError("Stored signing key is corrupt")
        }
        return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }

    func jwk() throws -> [String: Any] {
        let key = try signingKey()
        return [
            "kty": "OKP",
            "crv": "Ed25519",
            "x": base64URL(key.publicKey.rawRepresentation),
            "kid": state.keyID,
            "alg": "EdDSA",
        ]
    }

    func signedJWT(payload: [String: Any]) throws -> String {
        let key = try signingKey()
        let header: [String: Any] = ["alg": "EdDSA", "kid": state.keyID]
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let signingInput = "\(base64URL(headerData)).\(base64URL(payloadData))"
        let signature = try key.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(base64URL(signature))"
    }

    // MARK: - HTTP

    func identityHeaders(acceptJSON: Bool = true) -> [String: String] {
        var headers = [
            "X-Plex-Client-Identifier": state.clientIdentifier,
            "X-Plex-Product": config.product,
            "X-Plex-Version": config.version,
            "X-Plex-Platform": config.platform,
            "X-Plex-Platform-Version": config.platformVersion,
            "X-Plex-Device": "Mac",
            "X-Plex-Device-Name": ProcessInfo.processInfo.hostName,
            "X-Plex-Device-Vendor": "Apple",
            "X-Plex-Language": "en",
        ]
        if acceptJSON { headers["Accept"] = "application/json" }
        return headers
    }

    func rememberSensitiveHeaders(_ headers: [String: String]) {
        for (key, value) in headers where !value.isEmpty {
            let lower = key.lowercased()
            if lower.contains("token") || lower.contains("authorization")
                || lower.contains("client-identifier") || value == state.authToken {
                sensitiveHeaderValues.insert(value)
            }
        }
    }

    @discardableResult
    func request(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        label: String
    ) async throws -> (Data, HTTPURLResponse) {
        rememberSensitiveHeaders(headers)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CommandError("\(label): non-HTTP response")
        }
        if !(200..<300).contains(http.statusCode) {
            let snippet = redactedBodyPreview(data, limit: 600)
            throw CommandError("\(label) failed: HTTP \(http.statusCode)\n\(snippet)")
        }
        return (data, http)
    }

    // MARK: - Commands

    func login() async throws {
        try await pinLoginJWT()
        try await printAccount()
        try await resources()
    }

    func pinLoginJWT() async throws {
        try rotateIdentity()
        let pinURL = URL(string: "https://clients.plex.tv/api/v2/pins")!
        var headers = identityHeaders()
        headers["Content-Type"] = "application/json"
        let body: [String: Any] = ["jwk": try jwk(), "strong": true]
        let bodyData = try JSONSerialization.data(withJSONObject: body)

        print("Creating strong Plex PIN (JWT flow)…")
        let (data, _) = try await request(pinURL, method: "POST", headers: headers, body: bodyData, label: "Create PIN")
        guard let object = JSON.object(data),
              let pinID = object["id"] as? Int,
              let code = object["code"] as? String else {
            // PIN responses can contain authToken. Withhold the body rather
            // than risking a token-bearing error preview.
            throw CommandError("PIN response missing id/code (body withheld)")
        }
        print("PIN id=\(pinID), code=\(code), strong=\(object["strong"] ?? "n/a")")
        if let existing = object["authToken"] as? String, !existing.isEmpty {
            state.authToken = existing
            state.tokenKind = "jwt"
            state.obtainedAt = Date()
            try saveState()
            print("PIN response already contained an auth token (reused).")
            return
        }

        let authURLString = "https://app.plex.tv/auth#?clientID=\(state.clientIdentifier)&code=\(code)&context%5Bdevice%5D%5Bproduct%5D=Amberclad"
        guard let authURL = URL(string: authURLString) else {
            throw CommandError("Could not build Plex auth URL")
        }
        print("\nOpen this URL in your browser and sign in with your Plex account:")
        print(authURLString)
        print("\nCode: \(code)")
        let opened = NSWorkspace.shared.open(authURL)
        print(opened ? "Opened the authorization page in the default browser." : "Could not open browser automatically; open the URL manually.")
        print("Waiting for authorization (Ctrl+C to cancel)…")

        let started = Date()
        var polls = 0
        while Date().timeIntervalSince(started) < 300 {
            polls += 1
            let now = Int(Date().timeIntervalSince1970)
            let jwt = try signedJWT(payload: [
                "aud": "plex.tv",
                "iss": state.clientIdentifier,
                "iat": now - 5,
                "exp": now + 600,
            ])
            var components = URLComponents(string: "https://clients.plex.tv/api/v2/pins/\(pinID)")!
            components.queryItems = [URLQueryItem(name: "deviceJWT", value: jwt)]
            var pollHeaders = identityHeaders()
            pollHeaders["X-Plex-Token"] = nil

            do {
                let (pollData, _) = try await request(components.url!, headers: pollHeaders, label: "Poll PIN")
                if let pollObject = JSON.object(pollData),
                   let token = pollObject["authToken"] as? String,
                   !token.isEmpty {
                    state.authToken = token
                    state.tokenKind = "jwt"
                    state.obtainedAt = Date()
                    try saveState()
                    print("\nPlex authorization succeeded after \(polls) poll(s). Token stored in owner-only probe state (not printed).")
                    return
                }
            } catch {
                // Transient poll failures are retried; 4xx are surfaced immediately by request().
                let message = String(describing: error)
                if message.contains("HTTP 498") || message.contains("HTTP 422") || message.contains("HTTP 429") {
                    throw error
                }
                print("Poll warning: \(message.prefix(200))")
            }

            if polls % 10 == 0 {
                print("Still waiting for authorization… (\(Int(Date().timeIntervalSince(started)))s)")
            }
            try await Task.sleep(for: .milliseconds(3000))
        }
        throw CommandError("PIN authorization timed out after 5 minutes. Run `login` again for a fresh PIN.")
    }

    func printAccount() async throws {
        guard let token = state.authToken, !token.isEmpty else { throw CommandError("Not signed in. Run `login` first.") }
        var headers = identityHeaders()
        headers["X-Plex-Token"] = token
        let candidates = [
            "https://clients.plex.tv/api/v2/user",
            "https://plex.tv/api/v2/user",
        ]
        for candidate in candidates {
            do {
                let (data, _) = try await request(URL(string: candidate)!, headers: headers, label: "Account profile")
                if let object = JSON.object(data) {
                    let id = object["id"] as? Int
                    let title = (object["title"] as? String) ?? (object["username"] as? String) ?? ""
                    let username = object["username"] as? String ?? ""
                    let uuid = object["uuid"] as? String ?? ""
                    state.accountUserID = id
                    state.accountTitle = title
                    try saveState()
                    print("Account: id=\(id.map(String.init) ?? "?"), title=\(title), username=\(username), uuid=\(uuid.prefix(8))…")
                    return
                }
            } catch {
                print("Profile endpoint \(candidate) failed: \(String(describing: error).prefix(160))")
            }
        }
        throw CommandError("Could not validate account token")
    }

    struct ServerResource {
        let name: String
        let machineIdentifier: String
        let owned: Bool
        let provides: String
        let accessToken: String?
        let connections: [[String: Any]]
    }

    func fetchResources() async throws -> [ServerResource] {
        guard let token = state.authToken, !token.isEmpty else { throw CommandError("Not signed in. Run `login` first.") }
        var headers = identityHeaders()
        headers["X-Plex-Token"] = token
        let url = URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1")!
        let (data, _) = try await request(url, headers: headers, label: "Fetch resources")
        let items: [Any]
        if let array = JSON.array(data) {
            items = array
        } else if let object = JSON.object(data), let array = object["resources"] as? [Any] {
            items = array
        } else {
            // Resource responses can contain per-server accessToken values.
            throw CommandError("Unexpected resources response (body withheld)")
        }
        var servers: [ServerResource] = []
        for item in items {
            guard let obj = item as? [String: Any] else { continue }
            let provides = (obj["provides"] as? String) ?? ""
            guard provides.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("server") else { continue }
            servers.append(ServerResource(
                name: (obj["name"] as? String) ?? "(unnamed)",
                machineIdentifier: (obj["clientIdentifier"] as? String) ?? "",
                owned: (obj["owned"] as? Bool) ?? false,
                provides: provides,
                accessToken: obj["accessToken"] as? String,
                connections: (obj["connections"] as? [[String: Any]]) ?? []
            ))
        }
        return servers
    }

    func resources() async throws {
        let servers = try await fetchResources()
        print("\nServer resources visible to this account: \(servers.count)")
        for server in servers {
            print("- \(server.name) | machine=\(server.machineIdentifier.prefix(12))… | owned=\(server.owned) | per-server token=\(server.accessToken?.isEmpty == false ? "yes" : "no")")
            for connection in server.connections {
                let uri = connection["uri"] as? String ?? "?"
                let local = connection["local"] as? Bool ?? false
                let relay = connection["relay"] as? Bool ?? false
                let protocolName = connection["protocol"] as? String ?? "?"
                let ipv6 = connection["IPv6"] as? Bool ?? false
                // URIs from resources do not contain credentials/tokens.
                print("    [\(protocolName) local=\(local) relay=\(relay) ipv6=\(ipv6)] \(uri)")
            }
        }
    }

    func probeTestServer(_ target: String) async throws {
        let servers = try await fetchResources()
        let base = try parseTarget(target)
        let baseURLString = base.absoluteString
        let hostPort = base.host.map { "\($0):\(base.port ?? (base.scheme == "https" ? 443 : 80))" } ?? baseURLString

        // First identify the server unauthenticated.
        let identityURL = base.appendingPathComponent("identity")
        let (idData, _) = try await request(identityURL, headers: ["Accept": "application/json"], label: "Server identity")
        guard let rawIdentity = JSON.object(idData) else {
            throw CommandError("Identity response was not a JSON object")
        }
        let identity = (rawIdentity["MediaContainer"] as? [String: Any]) ?? rawIdentity
        guard let machineID = identity["machineIdentifier"] as? String else {
            throw CommandError("Identity response missing machineIdentifier")
        }
        print("Identity at \(baseURLString): machine=\(machineID), version=\(identity["version"] ?? "?"), api=\(identity["apiVersion"] ?? "?"), claimed=\(identity["claimed"] ?? "?")")

        guard let server = servers.first(where: { $0.machineIdentifier == machineID }) else {
            throw CommandError("This server is not in the account's resources. Is the PIN account authorized for it?")
        }
        guard let serverToken = server.accessToken, !serverToken.isEmpty else {
            throw CommandError("Resource for \(server.name) returned no per-server accessToken")
        }
        var headers = identityHeaders()
        headers["X-Plex-Token"] = serverToken
        do {
            let (providersData, _) = try await request(base.appendingPathComponent("media/providers"), headers: headers, label: "Server /media/providers")
            let root = JSON.object(providersData) ?? [:]
            let container = (root["MediaContainer"] as? [String: Any]) ?? root
            let providerList = (container["MediaProvider"] as? [Any]) ?? (root["MediaProvider"] as? [Any]) ?? (root["Directory"] as? [Any]) ?? []
            print("Authenticated PMS request succeeded with per-server token. media/providers entries=\(providerList.count), bytes=\(providersData.count), host=\(hostPort)")
            print("  top-level keys: \(root.keys.sorted().joined(separator: ", "))")
            if let container = root["MediaContainer"] as? [String: Any] {
                print("  MediaContainer keys: \(container.keys.sorted().joined(separator: ", "))")
                if let identifiers = container["identifier"] as? String { print("  provider identifier: \(identifiers)") }
            }
        } catch {
            print("Authenticated PMS request failed with per-server token: \(String(describing: error).prefix(600))")
            throw error
        }
    }

    // MARK: - Snapshot helpers

    struct ServerContext {
        let server: ServerResource
        let token: String
        let baseURL: URL
    }

    func parseTarget(_ target: String) throws -> URL {
        let normalized = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: normalized), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", url.host != nil {
            return url
        }
        // A bare host:port is a diagnostic convenience; an explicitly supplied
        // HTTP(S) URL is never rewritten or downgraded.
        let candidate = normalized.contains("://") ? normalized : "http://\(normalized)"
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            throw CommandError("Invalid server target")
        }
        return url
    }

    func findServer(matching base: URL) async throws -> ServerResource {
        let (idData, _) = try await request(base.appendingPathComponent("identity"), headers: ["Accept": "application/json"], label: "Server identity")
        guard let raw = JSON.object(idData) else { throw CommandError("Identity response was not JSON") }
        let identity = (raw["MediaContainer"] as? [String: Any]) ?? raw
        guard let machineID = identity["machineIdentifier"] as? String else { throw CommandError("Identity response missing machineIdentifier") }
        let servers = try await fetchResources()
        guard let server = servers.first(where: { $0.machineIdentifier == machineID }) else {
            throw CommandError("Server \(machineID) not found in account resources")
        }
        guard let token = server.accessToken, !token.isEmpty else {
            throw CommandError("No per-server accessToken in resource for \(server.name)")
        }
        return server
    }

    func serverAuthHeaders(_ token: String) -> [String: String] {
        var headers = identityHeaders()
        headers["X-Plex-Token"] = token
        return headers
    }

    func authenticatedJSON(_ path: String, context: ServerContext) async throws -> Any {
        let url: URL
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            url = URL(string: path)!
        } else {
            let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let rawPath = String(parts[0]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            var components = URLComponents(url: context.baseURL, resolvingAgainstBaseURL: false)!
            let basePath = components.path == "/" ? "" : components.path
            components.path = basePath + "/" + rawPath
            if parts.count > 1, !parts[1].isEmpty {
                components.percentEncodedQuery = String(parts[1])
            }
            guard let built = components.url else { throw CommandError("Invalid PMS path: \(path)") }
            url = built
        }
        let (data, _) = try await request(url, headers: serverAuthHeaders(context.token), label: "GET \(path)")
        return try JSONSerialization.jsonObject(with: data)
    }

    static func isSecretKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        let needles = ["token", "email", "password", "certificate", "username", "authorization", "cookie", "jwt", "accesskey", "thumb", "art"]
        if lower == "thumb" || lower == "art" { return false } // image paths are not secrets; tokens stripped below
        if lower == "haspassword" { return false } // boolean capability flag, not a credential (D14 home-users fixture)
        return needles.filter { $0 != "thumb" && $0 != "art" }.contains { lower.contains($0) }
    }

    static func sanitize(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, nested) in dict {
                if isSecretKey(key) {
                    out[key] = "<redacted>"
                } else {
                    out[key] = sanitize(nested)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map(sanitize)
        }
        if let string = value as? String {
            return redactTokenShapes(in: string)
        }
        if let number = value as? NSNumber { return number }
        return value
    }

    static func writeFixture(_ value: Any, name: String, directory: URL) throws {
        let safe = sanitize(value)
        let data = try JSONSerialization.data(withJSONObject: safe, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: [.atomic])
        print("  wrote \(name) (\(data.count) bytes)")
    }

    func snapshot(outDirectory: URL, target: String) async throws {
        guard let accountToken = state.authToken, !accountToken.isEmpty else { throw CommandError("Not signed in. Run `login` first.") }
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let serverToken = server.accessToken, !serverToken.isEmpty else { throw CommandError("No per-server token") }

        // Prefer the validated plex.direct local HTTPS connection if one exists; fall back to the supplied target.
        var effectiveBase = base
        if base.scheme == "http", let localHTTPS = server.connections.first(where: { ($0["local"] as? Bool) == true && ($0["protocol"] as? String)?.uppercased() == "HTTPS" && ($0["address"] as? String) == base.host }),
           let uri = localHTTPS["uri"] as? String, let httpsURL = URL(string: uri) {
            effectiveBase = httpsURL
        }
        let context = ServerContext(server: server, token: serverToken, baseURL: effectiveBase)
        print("Snapshot context: host=\(effectiveBase.absoluteString) machine=\(server.machineIdentifier.prefix(12))…")

        var rawResources: Any = []
        var accountHeaders = identityHeaders()
        accountHeaders["X-Plex-Token"] = accountToken
        do {
            let (data, _) = try await request(URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1")!, headers: accountHeaders, label: "Resources")
            rawResources = try JSONSerialization.jsonObject(with: data)
            try Self.writeFixture(rawResources, name: "resources.json", directory: outDirectory)
        } catch { print("  resources raw capture failed: \(error)") }

        let endpoints: [(String, String)] = [
            ("account.json", "https://clients.plex.tv/api/v2/user"),
            ("features.json", "https://clients.plex.tv/api/v2/features"),
            ("server-root.json", ""),
            ("media-providers.json", "media/providers"),
            ("library-sections.json", "library/sections"),
            ("hubs-promoted.json", "hubs/promoted?count=12"),
            ("continue-watching.json", "hubs/continueWatching/items"),
            ("item-ray-gunn.json", "library/metadata/20082?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1"),
            ("item-interstellar.json", "library/metadata/1823?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1"),
            ("item-clone-wars.json", "library/metadata/20117?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1"),
            ("episode-crossing.json", "library/metadata/1142?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1"),
            ("show-enterprise.json", "library/metadata/469?includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1"),
            ("show-enterprise-children.json", "library/metadata/469/children"),
            ("section-movies-sample.json", "library/sections/1/all?X-Plex-Container-Start=0&X-Plex-Container-Size=5&includeMeta=1"),
        ]
        for (name, path) in endpoints {
            do {
                var value: Any
                if path.hasPrefix("https://") {
                    var headers = identityHeaders()
                    headers["X-Plex-Token"] = accountToken
                    let (data, _) = try await request(URL(string: path)!, headers: headers, label: path)
                    value = try JSONSerialization.jsonObject(with: data)
                } else {
                    value = try await authenticatedJSON(path, context: context)
                }
                try Self.writeFixture(value, name: name, directory: outDirectory)
                summarize(name: name, value: value)
            } catch {
                print("  !! \(name) failed: \(String(describing: error).prefix(300))")
            }
        }
    }

    func summarize(name: String, value: Any) {
        let root: [String: Any]
        if let dict = value as? [String: Any] {
            root = (dict["MediaContainer"] as? [String: Any]) ?? dict
        } else {
            print("  summary \(name): top-level array")
            return
        }
        switch name {
        case "features.json":
            if let array = value as? [Any] {
                let strings = array.compactMap { $0 as? String }
                print("  account features (\(strings.count)): \(strings.sorted().joined(separator: ", "))")
            } else if let features = root["features"] as? [Any] {
                print("  account features: \(features.count)")
            }
        case "server-root.json":
            let ownerFeatures = (root["ownerFeatures"] as? String) ?? ""
            let featureNames = ownerFeatures.split(separator: ",").map(String.init)
            let flags = ["pass", "sync", "download_certificates", "hardware_transcoding", "dvr", "webhooks", "home"].filter { featureNames.contains($0) }
            print("  server: friendlyName=\(root["friendlyName"] ?? "?") version=\(root["version"] ?? "?") myPlexSubscription=\(root["myPlexSubscription"] ?? "?") ownerFeatures=\(featureNames.count) [\(flags.joined(separator: ", "))] transcoderVideo=\((root["transcoderVideo"] as? Bool) ?? false)")
        case "library-sections.json":
            let dirs = (root["Directory"] as? [[String: Any]]) ?? []
            print("  libraries (\(dirs.count)):")
            for dir in dirs {
                print("    key=\(dir["key"] ?? "?") type=\(dir["type"] ?? "?") title=\(dir["title"] ?? "?") uuid=\(String(describing: dir["uuid"] ?? "?").prefix(8))")
            }
        case "hubs-promoted.json":
            let hubs = (root["Hub"] as? [[String: Any]]) ?? []
            print("  promoted hubs (\(hubs.count)): \(hubs.compactMap { $0["title"] as? String }.joined(separator: " | "))")
        default:
            break
        }
    }

    func rangeTest(_ path: String, target: String, byteCount: Int = 1024) async throws {
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken else { throw CommandError("No per-server token") }
        let context = ServerContext(server: server, token: token, baseURL: base)
        var components = URLComponents(url: context.baseURL, resolvingAgainstBaseURL: false)!
        let basePath = components.path == "/" ? "" : components.path
        components.path = basePath + "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var headers = serverAuthHeaders(token)
        headers["Range"] = "bytes=0-\(byteCount - 1)"
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CommandError("Non-HTTP response") }
        print("GET \(path) Range bytes=0-\(byteCount - 1)")
        print("HTTP \(http.statusCode)")
        for (key, value) in http.allHeaderFields.sorted(by: { String(describing: $0.key) < String(describing: $1.key) }) {
            let name = String(describing: key)
            if name.lowercased().hasPrefix("x-plex") { continue }
            print("  \(name): \(value)")
        }
        print("received bytes: \(data.count)")
    }

    func getPath(_ path: String, target: String, maxBytes: Int = 4000) async throws {
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken else { throw CommandError("No per-server token") }
        let context = ServerContext(server: server, token: token, baseURL: base)
        let value = try await authenticatedJSON(path, context: context)
        let safe = Self.sanitize(value)
        let data = try JSONSerialization.data(withJSONObject: safe, options: [.prettyPrinted, .sortedKeys])
        if data.count <= maxBytes {
            print(redactedBodyPreview(data, limit: maxBytes))
        } else {
            print(redactedBodyPreview(data, limit: maxBytes))
            print("… [truncated, \(data.count) bytes total]")
        }
    }

    // MARK: - Phase 6 live-probe helpers (Step 16, env-gated)

    /// The four Step 16 commands are live probes: they refuse to run unless
    /// `AMBERCLAD_LIVE_PROBE=1` is set explicitly, so a bare invocation never
    /// makes server calls.
    func requireLiveProbe(command: String) throws {
        let flag = ProcessInfo.processInfo.environment["AMBERCLAD_LIVE_PROBE"]
        guard flag == "1" else {
            throw CommandError("\(command): live probe — refusing to make server calls without AMBERCLAD_LIVE_PROBE=1")
        }
    }

    /// Resolve a PMS path against the server base (metadata reads and the like).
    func pmsURL(_ base: URL, path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw CommandError("Invalid server base URL")
        }
        var fullPath = components.path
        if !fullPath.hasSuffix("/") { fullPath += "/" }
        fullPath += path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = fullPath
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw CommandError("Invalid PMS path: \(path)") }
        return url
    }

    /// An HTTP call that returns the response for ANY status code — the live
    /// probe must observe 503 / 401 / 404, which `request` would throw on.
    @discardableResult
    func rawRequest(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 30,
        label: String
    ) async throws -> (Data, HTTPURLResponse) {
        rememberSensitiveHeaders(headers)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = timeout
        urlRequest.httpBody = body
        for (key, value) in headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw CommandError("\(label): non-HTTP response")
        }
        return (data, http)
    }

    /// Response headers that are safe to capture/print: never `X-Plex-*`
    /// values, never anything token-ish (fixture convention).
    func capturedHeaders(_ http: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            let name = String(describing: key)
            let lower = name.lowercased()
            if lower.hasPrefix("x-plex") || lower.contains("token") || lower.contains("authorization") || lower.contains("cookie") {
                continue
            }
            out[name] = String(describing: value)
        }
        return out
    }

    /// The (url, headers) discipline for an original-part / queue-media GET:
    /// identity headers + `X-Plex-Token` + `Accept: */*`; the bearer never
    /// enters the URL (mirrors `PlexServerClient.playbackRequest`).
    func mediaAuthHeaders(_ token: String) -> [String: String] {
        var headers = identityHeaders(acceptJSON: false)
        headers["Accept"] = "*/*"
        headers["X-Plex-Token"] = token
        return headers
    }

    func hexSHA256(_ digest: CryptoKit.SHA256.Digest) -> String {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    /// "bytes 0-0/1533410819" → 1533410819 (nil when absent/unparsable).
    func contentRangeTotal(of header: String?) -> Int? {
        guard let header else { return nil }
        guard let slash = header.firstIndex(of: "/") else { return nil }
        let tail = header[header.index(after: slash)...]
        return Int(tail.trimmingCharacters(in: .whitespaces))
    }

    /// Default staging directory for captures — outside the repo. The agent
    /// token-scans the staged output and copies only sanitized fixtures into
    /// `docs/phase-6/fixtures/` afterwards.
    var defaultCaptureDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("amberclad-phase6-capture", isDirectory: true)
    }

    // MARK: - Step 16: part-range (original media endpoint Range/ETag evidence)

    func partRange(ratingKey: String, target: String, outDirectory: URL,
                   mediaIndex: Int = 0, partIndex: Int = 0,
                   byteRange: String? = nil, resumeAt: Int? = nil, ifRange: String? = nil) async throws {
        try requireLiveProbe(command: "part-range")
        guard mediaIndex >= 0, partIndex >= 0 else {
            throw CommandError("media and part indices must be non-negative")
        }
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken, !token.isEmpty else { throw CommandError("No per-server token") }

        let jsonHeaders = serverAuthHeaders(token)  // identity + bearer + Accept: json

        print("part-range rk=\(ratingKey) media=\(mediaIndex) part=\(partIndex)")

        // 1. Resolve the part — mirrors the app's `fullItem` (includeMarkers + includeChapters).
        let metaURL = try pmsURL(base, path: "library/metadata/\(ratingKey)",
                                 query: [URLQueryItem(name: "includeMarkers", value: "1"),
                                         URLQueryItem(name: "includeChapters", value: "1")])
        let (metaData, metaHTTP) = try await rawRequest(metaURL, headers: jsonHeaders, label: "metadata \(ratingKey)")
        guard metaHTTP.statusCode == 200 else {
            throw CommandError("metadata for rk=\(ratingKey) returned HTTP \(metaHTTP.statusCode)")
        }
        guard let root = JSON.object(metaData) else {
            throw CommandError("metadata for rk=\(ratingKey) was not a JSON object")
        }
        let container = (root["MediaContainer"] as? [String: Any]) ?? root
        guard let metadataList = container["Metadata"] as? [Any],
              let firstMeta = metadataList.first as? [String: Any],
              let mediaList = firstMeta["Media"] as? [Any],
              mediaIndex < mediaList.count,
              let media = mediaList[mediaIndex] as? [String: Any],
              let partList = media["Part"] as? [Any],
              partIndex < partList.count,
              let part = partList[partIndex] as? [String: Any] else {
            throw CommandError("Could not resolve Media[\(mediaIndex)].Part[\(partIndex)] for rk=\(ratingKey)")
        }
        let partKey = (part["key"] as? String) ?? ""
        let partSize = (part["size"] as? Int) ?? -1
        let containerType = (part["container"] as? String) ?? ""
        guard !partKey.isEmpty else { throw CommandError("Part for rk=\(ratingKey) has no key") }

        // 2. Resolve the media URL (part key against the server base — playbackRequest discipline).
        let mediaURL: URL
        if let absolute = URL(string: partKey), absolute.scheme != nil {
            mediaURL = absolute
        } else {
            mediaURL = try pmsURL(base, path: partKey)
        }

        print("  part key   = \(partKey)")
        print("  part size  = \(partSize) bytes (\(containerType))")
        print("  media url  = \(mediaURL.path)")

        // 3. Primary capture: a bounded Range probe → expect 206 + Content-Range / Accept-Ranges / ETag.
        let probeRange = byteRange ?? "bytes=0-0"
        var rangeHeaders = mediaAuthHeaders(token)
        rangeHeaders["Range"] = probeRange
        let (probeData, probeHTTP) = try await rawRequest(mediaURL, headers: rangeHeaders, label: "media \(probeRange)")
        let contentRange = probeHTTP.value(forHTTPHeaderField: "Content-Range")
        let acceptRanges = probeHTTP.value(forHTTPHeaderField: "Accept-Ranges")
        let etag = probeHTTP.value(forHTTPHeaderField: "ETag")
        print("  probe \(probeRange) -> HTTP \(probeHTTP.statusCode)")
        print("    Content-Range: \(contentRange ?? "<none>")")
        print("    Accept-Ranges: \(acceptRanges ?? "<none>")")
        print("    ETag:          \(etag ?? "<none>")")
        print("    received:      \(probeData.count) bytes")

        // 4. Two-range concat vs single-range SHA-256 (ranges must map to contiguous file bytes).
        var concatSHA = ""
        var wholeSHA = ""
        var rangesConsistent: Bool?
        do {
            var lo = rangeHeaders; lo["Range"] = "bytes=0-1023"
            var hi = rangeHeaders; hi["Range"] = "bytes=1024-2047"
            var all = rangeHeaders; all["Range"] = "bytes=0-2047"
            let (d1, h1) = try await rawRequest(mediaURL, headers: lo, label: "media 0-1023")
            let (d2, h2) = try await rawRequest(mediaURL, headers: hi, label: "media 1024-2047")
            let (d3, h3) = try await rawRequest(mediaURL, headers: all, label: "media 0-2047")
            let contiguous = h1.statusCode == 206 && h2.statusCode == 206 && h3.statusCode == 206
                && d1.count == 1024 && d2.count == 1024 && d3.count == 2048
            concatSHA = hexSHA256(SHA256.hash(data: d1 + d2))
            wholeSHA = hexSHA256(SHA256.hash(data: d3))
            rangesConsistent = contiguous && concatSHA == wholeSHA
            print("  two-range concat SHA-256 == single-range SHA-256: \(rangesConsistent == true ? "yes" : (rangesConsistent == false ? "NO — MISMATCH" : "n/a"))")
        } catch {
            print("  (two-range SHA check skipped: \(String(describing: error).prefix(120)))")
        }

        // 5. Optional resume / If-Range probe (bounded — never pulls the whole file).
        var resume: [String: Any]?
        if let resumeAt {
            var resumeHeaders = rangeHeaders
            resumeHeaders["Range"] = "bytes=\(resumeAt)-\(resumeAt + 1023)"
            if let ifRange { resumeHeaders["If-Range"] = ifRange }
            do {
                let (_, rh) = try await rawRequest(mediaURL, headers: resumeHeaders, label: "media resume \(resumeAt)")
                print("  resume @\(resumeAt) -> HTTP \(rh.statusCode), Content-Range: \(rh.value(forHTTPHeaderField: "Content-Range") ?? "<none>")")
                resume = ["offset": resumeAt, "status": rh.statusCode,
                          "contentRange": rh.value(forHTTPHeaderField: "Content-Range") ?? ""]
            } catch {
                print("  (resume probe skipped: \(String(describing: error).prefix(120)))")
            }
        }

        // 6. Sanitized fixture.
        var fixture: [String: Any] = [
            "ratingKey": ratingKey,
            "mediaIndex": mediaIndex,
            "partIndex": partIndex,
            "partKey": partKey,
            "partSize": partSize,
            "container": containerType,
            "probeRange": probeRange,
            "probeStatus": probeHTTP.statusCode,
            "statusIs206": probeHTTP.statusCode == 206,
            "headerOnlyBearerAccepted": (200..<300).contains(probeHTTP.statusCode),
            "contentRange": contentRange ?? "",
            "contentRangeTotalMatchesPartSize": contentRangeTotal(of: contentRange) == partSize,
            "acceptRanges": acceptRanges ?? "",
            "etag": etag ?? "",
            "receivedBytes": probeData.count,
        ]
        if let rangesConsistent {
            fixture["twoRangeSHAConsistent"] = rangesConsistent
            fixture["concatSHA256"] = concatSHA
            fixture["singleRangeSHA256"] = wholeSHA
        }
        if let resume { fixture["resume"] = resume }
        try Self.writeFixture(fixture, name: "part-range.json", directory: outDirectory)
        print("  wrote part-range.json")
    }

    // MARK: - Step 16: part-key-refresh (re-resolution behavior of part keys)

    /// Fetches the item's part key twice (fresh analysis stamp between reads) and
    /// records whether the re-resolved key is stable or rotates — the evidence
    /// behind the engine's resolve-by-`ratingKey`-before-every-start discipline.
    func partKeyRefresh(ratingKey: String, target: String, outDirectory: URL) async throws {
        try requireLiveProbe(command: "part-key-refresh")
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken, !token.isEmpty else { throw CommandError("No per-server token") }
        let headers = serverAuthHeaders(token)

        print("part-key-refresh rk=\(ratingKey)")

        var keys: [String] = []
        var updatedAtValues: [String] = []
        var sizes: [Int] = []
        for attempt in 0..<2 {
            let url = try pmsURL(base, path: "library/metadata/\(ratingKey)",
                                 query: [URLQueryItem(name: "includeMarkers", value: "1"),
                                         URLQueryItem(name: "includeChapters", value: "1")])
            let (data, http) = try await rawRequest(url, headers: headers, label: "metadata \(ratingKey) #\(attempt + 1)")
            guard http.statusCode == 200 else {
                throw CommandError("metadata #\(attempt + 1) for rk=\(ratingKey) returned HTTP \(http.statusCode)")
            }
            guard let root = JSON.object(data) else {
                throw CommandError("metadata #\(attempt + 1) for rk=\(ratingKey) was not a JSON object")
            }
            let container = (root["MediaContainer"] as? [String: Any]) ?? root
            guard let metadataList = container["Metadata"] as? [Any],
                  let firstMeta = metadataList.first as? [String: Any],
                  let mediaList = firstMeta["Media"] as? [Any],
                  let media = mediaList.first as? [String: Any],
                  let partList = media["Part"] as? [Any],
                  let part = partList.first as? [String: Any] else {
                throw CommandError("Could not resolve a part for rk=\(ratingKey) on fetch #\(attempt + 1)")
            }
            keys.append((part["key"] as? String) ?? "")
            updatedAtValues.append(firstMeta["updatedAt"].map { "\($0)" } ?? "")
            sizes.append((part["size"] as? Int) ?? -1)
            print("  fetch #\(attempt + 1): part key = \(keys[attempt]), updatedAt = \(updatedAtValues[attempt])")
            if attempt == 0 {
                // Brief pause so the second read carries a fresh analysis stamp.
                try await Task.sleep(for: .milliseconds(750))
            }
        }

        let stable = keys.count == 2 && keys[0] == keys[1]
        print("  keys identical across re-resolution: \(stable ? "yes (stable for this item/server)" : "NO (rotated — re-resolution matters)")")

        let fixture: [String: Any] = [
            "ratingKey": ratingKey,
            "firstKey": keys.count > 0 ? keys[0] : "",
            "secondKey": keys.count > 1 ? keys[1] : "",
            "keysStable": stable,
            "firstUpdatedAt": updatedAtValues.count > 0 ? updatedAtValues[0] : "",
            "secondUpdatedAt": updatedAtValues.count > 1 ? updatedAtValues[1] : "",
            "partSize": sizes.first ?? -1,
        ]
        try Self.writeFixture(fixture, name: "part-key-refresh.json", directory: outDirectory)
        print("  wrote part-key-refresh.json")
    }

    // MARK: - Step 16: download-queue (Compatible /downloadQueue wire shapes)

    /// Unwrap `MediaContainer`, or fall back to the top-level object.
    static func queueContainer(_ data: Data) -> [String: Any] {
        guard let obj = JSON.object(data) else { return [:] }
        if let mc = obj["MediaContainer"] as? [String: Any] { return mc }
        return obj
    }

    /// Resolve a queue id from a container. The captured PMS 1.43.6 shape nests
    /// the queue under `MediaContainer.DownloadQueue[]` (each entry carries an
    /// `id`); the provisional guess put it directly under `ID`/`id`, which is
    /// still tried first so either shape resolves.
    static func resolveQueueID(in container: [String: Any]) -> String? {
        for key in ["ID", "id", "queueID", "queueId"] {
            if let s = container[key] as? String, !s.isEmpty { return s }
            if let n = container[key] as? Int { return String(n) }
        }
        if let queues = container["DownloadQueue"] as? [Any],
           let first = queues.first as? [String: Any] {
            for key in ["id", "ID", "queueID", "queueId"] {
                if let s = first[key] as? String, !s.isEmpty { return s }
                if let n = first[key] as? Int { return String(n) }
            }
        }
        return nil
    }

    /// Recursively redact sensitive values from a captured body: the probe's
    /// client identifier (the server echoes it back in the queue response —
    /// `state.json` content and an `X-Plex-Client-Identifier` value) and
    /// UUID path components inside `key` fields (e.g. `TranscodeSession.key`
    /// = `/transcode/sessions/<uuid>`, a transient session id with zero
    /// fixture value). Keys stay, values are redacted, so the wire shape is
    /// still documented; library key paths contain no UUID components and
    /// pass through untouched.
    func redactClientIdentifier(_ value: Any) -> Any {
        let id = state.clientIdentifier
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, nested) in dict {
                if key.lowercased().contains("clientidentifier") {
                    out[key] = "<redacted>"
                } else if key == "key", let s = nested as? String,
                          let redacted = Self.redactUUIDComponent(in: s) {
                    out[key] = redacted
                } else {
                    out[key] = redactClientIdentifier(nested)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map(redactClientIdentifier)
        }
        if let string = value as? String {
            if !id.isEmpty && string.contains(id) {
                return string.replacingOccurrences(of: id, with: "<redacted-client>")
            }
            return string
        }
        return value
    }

    /// Redact any dashed-UUID path component inside a captured `key` value,
    /// preserving the rest of the path. PMS returns `TranscodeSession.key` as
    /// `/transcode/sessions/<uuid>` (path-shaped, not a bare UUID), so a
    /// whole-string `UUID(uuidString:)` check would miss it; this splits on
    /// `/` and replaces only the component(s) that parse as UUIDs. Returns
    /// nil when no component is a UUID (e.g. library key paths), leaving the
    /// value untouched. Verified standalone: `/transcode/sessions/<uuid>` →
    /// `/transcode/sessions/<redacted-session-id>`; `/library/parts/…` → nil.
    static func redactUUIDComponent(in text: String) -> String? {
        var components = text.components(separatedBy: "/")
        var hit = false
        for i in components.indices {
            if UUID(uuidString: components[i]) != nil {
                components[i] = "<redacted-session-id>"
                hit = true
            }
        }
        return hit ? components.joined(separator: "/") : nil
    }

    /// Redact token-shaped values even when they were returned by the server
    /// rather than supplied in a request header. Covers JSON/XML assignments,
    /// bearer credentials, and token query parameters. If a sensitive
    /// assignment has an unfamiliar shape, withhold the whole preview instead
    /// of risking a partial token disclosure.
    static func redactTokenShapes(in text: String) -> String {
        let tokenKey = #"(?:authToken|accessToken|authenticationToken|refreshToken|deviceJWT|X-Plex-Token|token|jwt|authorization|access_token|auth_token|refresh_token)"#
        let patterns: [(String, String)] = [
            ("<(" + tokenKey + ")>[^<]*(</" + tokenKey + ")>?", "<redacted-token>"),
            (#"([?&]"# + tokenKey + #"=[^&\"' ]+"#, "$1<redacted-token>"),
            (#"([\"']?"# + tokenKey + #"[\"']?\s*[:=]\s*)([\"'])([^\"']*)\2"#, "$1$2<redacted-token>$2"),
            (#"Bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted-token>"),
            (#"([\"']?"# + tokenKey + #"[\"']?\s*[:=]\s*[\"']?)[^,\s}\"'&]+"#, "$1<redacted-token>"),
        ]
        var result = text
        for (pattern, template) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }

        // A quoted value may contain spaces, and an unquoted value may contain
        // punctuation not handled by the replacement above. Detect any value
        // left other than the exact placeholder and fail closed.
        let checkPattern = tokenKey + #"\s*[:=]\s*(?:\"([^\"]*)\"|'([^']*)'|([^,}&]+))"#
        if let check = try? NSRegularExpression(pattern: checkPattern, options: [.caseInsensitive]) {
            let range = NSRange(result.startIndex..., in: result)
            for match in check.matches(in: result, range: range) {
                for group in 1...3 {
                    guard match.range(at: group).location != NSNotFound,
                          let valueRange = Range(match.range(at: group), in: result) else { continue }
                    if String(result[valueRange]) != "<redacted-token>" {
                        return "<redacted token-bearing response>"
                    }
                }
            }
        }
        return result
    }

    /// Body preview for logs with known credentials, the client identifier,
    /// and token-shaped response fields redacted. Valid JSON is sanitized as a
    /// tree before serialization, so quoted values and nested token fields are
    /// covered even when they contain whitespace or escapes.
    func redactedBodyPreview(_ data: Data, limit: Int = 500) -> String {
        var text: String
        if let json = try? JSONSerialization.jsonObject(with: data) {
            guard let safeData = try? JSONSerialization.data(withJSONObject: Self.sanitize(json),
                                                              options: [.sortedKeys]),
                  let decoded = String(data: safeData, encoding: .utf8) else {
                return "<redacted token-bearing response>"
            }
            text = decoded
        } else {
            text = String(data: data, encoding: .utf8) ?? "<non-UTF8: \(data.count) bytes>"
        }
        for secret in sensitiveHeaderValues {
            if !secret.isEmpty { text = text.replacingOccurrences(of: secret, with: "<redacted-token>") }
        }
        if let token = state.authToken, !token.isEmpty {
            text = text.replacingOccurrences(of: token, with: "<redacted-token>")
        }
        text = Self.redactTokenShapes(in: text)
        if !state.clientIdentifier.isEmpty && text.contains(state.clientIdentifier) {
            text = text.replacingOccurrences(of: state.clientIdentifier, with: "<redacted-client>")
        }
        return String(text.prefix(max(0, limit)))
    }

    /// Resolve the first item's id. The captured PMS 1.43.6 shape uses
    /// `DownloadQueueItem` for the items listing and `AddedQueueItems` for the
    /// add response; the provisional guess used `Metadata`. All three are tried
    /// so whichever shape the server returns resolves.
    static func firstItemID(in container: [String: Any]) -> String? {
        for listKey in ["DownloadQueueItem", "AddedQueueItems", "Metadata"] {
            guard let items = container[listKey] as? [Any],
                  let dict = items.first as? [String: Any] else { continue }
            for key in ["ID", "id", "itemId"] {
                if let s = dict[key] as? String, !s.isEmpty { return s }
                if let n = dict[key] as? Int { return String(n) }
            }
        }
        return nil
    }

    /// JSON object for fixture writing. Non-JSON error bodies are withheld:
    /// they may echo a bearer token and are not needed for shape diagnostics.
    static func objOrRaw(_ data: Data) -> Any {
        if let obj = JSON.object(data) { return obj }
        return "<non-JSON response withheld>"
    }

    /// Best-effort cleanup: remove the queue itself so nothing can keep running.
    func cleanupQueue(root: String, queueID: String, headers: [String: String]) async {
        guard let url = URL(string: "\(root)/downloadQueue/\(queueID)") else { return }
        do {
            let (_, http) = try await rawRequest(url, method: "DELETE", headers: headers, label: "DELETE queue")
            print("  cleanup: DELETE queue -> HTTP \(http.statusCode)")
        } catch {
            print("  (cleanup: DELETE queue failed: \(String(describing: error).prefix(120)))")
        }
    }

    /// The full Compatible-variant flow, recon-first and cleanup-guaranteed:
    /// create/get the queue, add one item, poll for every observable status and
    /// the transcode block, probe the media endpoint for 503 + Retry-After, then
    /// DELETE the item. A non-200 create/add stops cleanly (nothing enqueued);
    /// any mid-flow failure still attempts cleanup before rethrowing.
    func downloadQueueFlow(ratingKey: String, target: String, outDirectory: URL,
                           platform: String? = nil,
                           pollRounds: Int = 8, pollIntervalSeconds: Double = 2.0) async throws {
        try requireLiveProbe(command: "download-queue")
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken, !token.isEmpty else { throw CommandError("No per-server token") }
        var headers = serverAuthHeaders(token)
        // PMS 1.43.6's download-queue decision builder rejects Mac-like/Linux
        // X-Plex-Platform values — the same server-side whitelist as the
        // transcode decision endpoint (Phase 0b). With the default macOS
        // identity the added item lands at status "error" with
        // generalDecisionCode 2004 "Could not construct decision request" and
        // never starts a transcode. Claiming a whitelisted platform
        // (Windows/iOS/Android/tvOS) lets the decision succeed so the item can
        // actually be enqueued. Default stays the real macOS identity; pass
        // --platform <name> to observe the enqueued path.
        let claimedPlatform = platform ?? config.platform
        if claimedPlatform != config.platform {
            headers["X-Plex-Platform"] = claimedPlatform
            switch claimedPlatform.lowercased() {
            case "windows": headers["X-Plex-Platform-Version"] = "10"
            case "ios", "iphone": headers["X-Plex-Platform-Version"] = "18.0"
            case "android": headers["X-Plex-Platform-Version"] = "14"
            case "tvos", "appletv": headers["X-Plex-Platform-Version"] = "17.0"
            default: break
            }
        }
        let root = base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString
        let itemKey = "/library/metadata/\(ratingKey)"

        print("download-queue flow rk=\(ratingKey) itemKey=\(itemKey) platform=\(claimedPlatform)")

        // Everything we create, so cleanup always runs (never leave a transcode running).
        var queueID: String?
        var itemID: String?

        do {
            // ---- Step 1: POST /downloadQueue (get-or-create). Recon first: a non-200
            // ---- means the endpoint isn't present/usable on this PMS build — record
            // ---- it and stop cleanly (nothing enqueued, so nothing to clean up).
            guard let createURL = URL(string: "\(root)/downloadQueue") else { throw CommandError("Bad create URL") }
            let (createData, createHTTP) = try await rawRequest(createURL, method: "POST", headers: headers, label: "POST /downloadQueue")
            print("  POST /downloadQueue -> HTTP \(createHTTP.statusCode), \(createData.count) bytes")
            print("    body: \(redactedBodyPreview(createData))")
            try Self.writeFixture(redactClientIdentifier(Self.objOrRaw(createData)), name: "download-queue-create.json", directory: outDirectory)

            guard createHTTP.statusCode == 200 else {
                print("  !! create did not return 200 — recorded the response, stopping (no item enqueued).")
                return
            }
            queueID = Self.resolveQueueID(in: Self.queueContainer(createData))
            print("    resolved queue id = \(queueID ?? "<none>")")
            guard let createdQueueID = queueID else {
                print("  !! create response carried no queue id — stopping.")
                return
            }

            // ---- Queue-id stability: a second POST with the same client identifier.
            let (createData2, createHTTP2) = try await rawRequest(createURL, method: "POST", headers: headers, label: "POST /downloadQueue (stability)")
            let queueID2 = Self.resolveQueueID(in: Self.queueContainer(createData2))
            print("    stability re-POST -> HTTP \(createHTTP2.statusCode), queue id = \(queueID2 ?? "<none>") | stable: \(queueID == queueID2)")

            // ---- Step 2: add the item. Manual URL so `keys` keeps its raw slashes
            // ---- (PMS 400s on %2F in path-shaped query values — Phase 0b finding).
            guard let addURL = URL(string: "\(root)/downloadQueue/\(createdQueueID)/add?keys=\(itemKey)") else { throw CommandError("Bad add URL") }
            let (addData, addHTTP) = try await rawRequest(addURL, method: "POST", headers: headers, label: "POST add")
            print("  POST add -> HTTP \(addHTTP.statusCode), \(addData.count) bytes")
            print("    body: \(redactedBodyPreview(addData))")
            try Self.writeFixture(redactClientIdentifier(Self.objOrRaw(addData)), name: "download-queue-add.json", directory: outDirectory)

            guard addHTTP.statusCode == 200 else {
                print("  !! add did not return 200 — stopping (queue exists, no item confirmed).")
                await cleanupQueue(root: root, queueID: createdQueueID, headers: headers)
                return
            }
            itemID = Self.firstItemID(in: Self.queueContainer(addData))
            print("    resolved item id = \(itemID ?? "<none yet — will resolve from items listing>")")

            // ---- Step 3: poll items; observe every status + the transcode block; probe
            // ---- the media endpoint for 503 + Retry-After backpressure (bounded).
            let itemsURL = URL(string: "\(root)/downloadQueue/\(createdQueueID)/items")!
            var statusesSeen = Set<String>()
            var allItemIDs = Set<String>()  // every item id seen, for guaranteed cleanup
            var lastItemsData: Data?
            var mediaObserved: [String: Any]?  // shape of the last media-probe response (any status)
            for round in 0..<pollRounds {
                let (itemsData, itemsHTTP) = try await rawRequest(itemsURL, headers: headers, label: "GET items")
                lastItemsData = itemsData
                let container = Self.queueContainer(itemsData)
                // The captured PMS 1.43.6 items listing nests items under
                // `DownloadQueueItem`; `Metadata` was the provisional guess.
                let items = container["DownloadQueueItem"] as? [Any]
                    ?? container["Metadata"] as? [Any] ?? []
                for item in items {
                    guard let dict = item as? [String: Any] else { continue }
                    let status = (dict["status"] as? String) ?? (dict["Status"] as? String) ?? ""
                    statusesSeen.insert(status.isEmpty ? "<missing>" : status)
                    // Collect every item id (tolerant key order) so cleanup can
                    // remove all of them, not just the first.
                    for key in ["id", "ID", "itemId"] {
                        if let s = dict[key] as? String, !s.isEmpty { allItemIDs.insert(s) }
                        if let n = dict[key] as? Int { allItemIDs.insert(String(n)) }
                    }
                    if itemID == nil { itemID = Self.firstItemID(in: container) }
                }
                print("  poll \(round): items HTTP \(itemsHTTP.statusCode), \(items.count) item(s) | statuses: \(statusesSeen.sorted().joined(separator: ", "))")
                // Media probe (bounded Range) — record the response shape for any
                // status. PMS 1.43.6 returns 404 while the item is still being
                // prepared (transcode in progress), NOT the 503+Retry-After the
                // provisional guess expected; 2xx means the bytes are ready.
                if let iid = itemID {
                    guard let mediaURL = URL(string: "\(root)/downloadQueue/\(createdQueueID)/items/\(iid)/media") else { break }
                    // Media probe rides the SAME queue-flow identity (so the
                    // --platform override applies here too) with the media GET
                    // discipline: Accept */* + header-only bearer + Range.
                    var probeHeaders = headers
                    probeHeaders["Accept"] = "*/*"
                    probeHeaders["Range"] = "bytes=0-0"
                    do {
                        let (mData, mHTTP) = try await rawRequest(mediaURL, headers: probeHeaders, timeout: 15, label: "media probe")
                        let retryAfter = mHTTP.value(forHTTPHeaderField: "Retry-After")
                        mediaObserved = [
                            "status": mHTTP.statusCode,
                            "retryAfterHeader": retryAfter ?? "",
                            "retryAfterIsInteger": Int(retryAfter ?? "") != nil,
                            "contentRange": mHTTP.value(forHTTPHeaderField: "Content-Range") ?? "",
                            "etag": mHTTP.value(forHTTPHeaderField: "ETag") ?? "",
                            "bytes": mData.count,
                            "headers": capturedHeaders(mHTTP),
                            "bodyPreview": redactedBodyPreview(mData, limit: 200),
                        ]
                        if mHTTP.statusCode == 503 {
                            print("    media probe -> 503, Retry-After: \(retryAfter ?? "<none>") (backpressure)")
                        } else if (200..<300).contains(mHTTP.statusCode) {
                            print("    media probe -> \(mHTTP.statusCode), \(mData.count) bytes (header-only bearer accepted)")
                            break  // ready — we have what we need
                        } else {
                            print("    media probe -> HTTP \(mHTTP.statusCode)")
                        }
                    } catch {
                        print("    (media probe error: \(String(describing: error).prefix(120)))")
                    }
                }
                // A ready (2xx) media response breaks out of the poll loop above,
                // so reaching here always means "not ready yet" — keep polling.
                if round < pollRounds - 1 {
                    try await Task.sleep(for: .seconds(pollIntervalSeconds))
                }
            }

            // Capture the items listing + the observed media-probe response.
            if let lastItemsData {
                try Self.writeFixture(redactClientIdentifier(Self.objOrRaw(lastItemsData)), name: "download-queue-items.json", directory: outDirectory)
            }
            if let mObs = mediaObserved {
                try Self.writeFixture(mObs, name: "download-queue-media-probe.json", directory: outDirectory)
            }

            // ---- Step 4: DELETE every queue item (cleanup + capture the delete
            // ---- shape). Deleting all collected ids guarantees no item — and no
            // ---- transcode it may have started — is left running server-side.
            let idsToDelete = allItemIDs.isEmpty && itemID != nil
                ? [itemID!] : Array(allItemIDs).sorted()
            var anyDeleted = false
            if idsToDelete.isEmpty {
                // No item ids were resolvable — remove the queue as cleanup.
                print("  (no item ids were resolvable — removing the queue as cleanup)")
                await cleanupQueue(root: root, queueID: createdQueueID, headers: headers)
            } else {
                for (idx, iid) in idsToDelete.enumerated() {
                    guard let deleteURL = URL(string: "\(root)/downloadQueue/\(createdQueueID)/items/\(iid)") else { continue }
                    let (deleteData, deleteHTTP) = try await rawRequest(deleteURL, method: "DELETE", headers: headers, label: "DELETE item \(iid)")
                    print("  DELETE item \(iid) -> HTTP \(deleteHTTP.statusCode)")
                    print("    body: \(deleteData.isEmpty ? "<empty — \(deleteHTTP.statusCode) No Content>" : redactedBodyPreview(deleteData, limit: 300))")
                    // Capture the first item's delete response as the fixture.
                    // A 204 No Content delete carries an empty body; record the
                    // status + empty-body shape rather than JSON-serializing "".
                    if idx == 0 {
                        if deleteData.isEmpty {
                            try Self.writeFixture([
                                "status": deleteHTTP.statusCode,
                                "bodyIsEmpty": true,
                            ], name: "download-queue-delete.json", directory: outDirectory)
                        } else {
                            try Self.writeFixture(redactClientIdentifier(Self.objOrRaw(deleteData)), name: "download-queue-delete.json", directory: outDirectory)
                        }
                    }
                    if (200..<300).contains(deleteHTTP.statusCode) {
                        anyDeleted = true
                    } else {
                        print("  !! item DELETE \(iid) returned \(deleteHTTP.statusCode)")
                    }
                }
                if !anyDeleted {
                    print("  (no item DELETE succeeded — falling back to queue DELETE for cleanup)")
                    await cleanupQueue(root: root, queueID: createdQueueID, headers: headers)
                }
            }
        } catch {
            // Failure mid-flow: clean up anything we created, then rethrow.
            if let queueID { await cleanupQueue(root: root, queueID: queueID, headers: headers) }
            throw error
        }
    }

    // MARK: - Step 16: entitlement (401 / 404 / restricted-text evidence)

    /// Bad token → 401 and removed/invalid key → 404 are both fully controllable
    /// and captured. A true exists-but-restricted item needs a restricted test
    /// profile (the D14 gap) and is recorded as fixture-blocked, not fabricated.
    func entitlement(ratingKey: String, target: String, outDirectory: URL) async throws {
        try requireLiveProbe(command: "entitlement")
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken, !token.isEmpty else { throw CommandError("No per-server token") }
        let headers = serverAuthHeaders(token)
        let metaURL = try pmsURL(base, path: "library/metadata/\(ratingKey)")

        print("entitlement probe rk=\(ratingKey)")

        // Baseline: valid token + valid key → confirms the item is entitled (expect 200).
        let (baseData, baseHTTP) = try await rawRequest(metaURL, headers: headers, label: "metadata (valid token+key)")
        print("  valid token+key -> HTTP \(baseHTTP.statusCode) (\(baseData.count) bytes)")

        // Bad token → expect 401. Deliberately invalid bearer; the fake value is
        // never printed or captured (token discipline).
        var badHeaders = identityHeaders()
        badHeaders["X-Plex-Token"] = "amberclad-probe-invalid-token-0000000000"
        let (badData, badHTTP) = try await rawRequest(metaURL, headers: badHeaders, label: "metadata (bad token)")
        print("  bad token -> HTTP \(badHTTP.statusCode)")
        print("    body: \(redactedBodyPreview(badData, limit: 300))")
        try Self.writeFixture([
            "scenario": "bad-token",
            "ratingKey": ratingKey,
            "status": badHTTP.statusCode,
            "bodyPreview": redactedBodyPreview(badData, limit: 300),
        ], name: "entitlement-401.json", directory: outDirectory)

        // Removed/invalid key → expect 404. A ratingKey that does not exist.
        let bogusURL = try pmsURL(base, path: "library/metadata/999999999")
        let (bogusData, bogusHTTP) = try await rawRequest(bogusURL, headers: headers, label: "metadata (nonexistent key)")
        print("  nonexistent key -> HTTP \(bogusHTTP.statusCode)")
        print("    body: \(redactedBodyPreview(bogusData, limit: 300))")
        try Self.writeFixture([
            "scenario": "nonexistent-key",
            "requestedKey": 999_999_999,
            "status": bogusHTTP.statusCode,
            "bodyPreview": redactedBodyPreview(bogusData, limit: 300),
        ], name: "entitlement-404.json", directory: outDirectory)

        print("  NOTE: exists-but-restricted text needs a restricted test profile (D14 gap);")
        print("        the 401/404 captures above are the entitlement evidence this pass.")
    }

    // MARK: - D14 probes: home-user listing + query-as-home-user (read-only; tokens memory-only)

    /// A home-user profile, sanitized for printing/fixtures: display title +
    /// capability flags only. The raw id is kept in memory for the switch call
    /// but only a prefix is ever printed or written (UUIDs redacted per the
    /// Phase 0 convention; short numeric ids are not secrets and show whole).
    struct HomeUserProfile {
        let id: String
        let title: String
        let admin: Bool?
        let restricted: Bool?
        let hasPassword: Bool?
        let guest: Bool?

        var idDisplay: String { id.count > 8 ? "\(id.prefix(8))…" : id }

        func flag(_ label: String, _ value: Bool?) -> String {
            "\(label)=\(value.map { $0 ? "yes" : "no" } ?? "?")"
        }

        var summary: String {
            "- \(title) | id=\(idDisplay) | \(flag("admin", admin)) | \(flag("restricted", restricted)) | \(flag("password", hasPassword)) | \(flag("guest", guest))"
        }
    }

    /// `GET https://plex.tv/api/home/users` with the account JWT (header-only).
    /// Phase 0 observed XML despite `Accept: application/json`; the parser is
    /// tolerant of both shapes and recognizes profiles by title/name fields.
    func fetchHomeUsers() async throws -> [HomeUserProfile] {
        guard let token = state.authToken, !token.isEmpty else { throw CommandError("Not signed in. Run `login` first.") }
        var headers = identityHeaders()
        headers["X-Plex-Token"] = token
        let (data, http) = try await rawRequest(URL(string: "https://plex.tv/api/home/users")!, headers: headers, label: "Home users")
        guard (200..<300).contains(http.statusCode) else {
            throw CommandError("home users -> HTTP \(http.statusCode): \(redactedBodyPreview(data, limit: 200))")
        }
        var profiles: [HomeUserProfile] = []
        if let obj = JSON.object(data) {
            let container = (obj["MediaContainer"] as? [String: Any]) ?? obj
            // Sorted key order keeps profile selection deterministic.
            for (_, value) in container.sorted(by: { $0.key < $1.key }) {
                guard let arr = value as? [Any] else { continue }
                let mapped = arr.compactMap { ($0 as? [String: Any]).flatMap(Self.homeUserProfile) }
                if !mapped.isEmpty { profiles = mapped; break }
            }
            if profiles.isEmpty, let single = Self.homeUserProfile(container) { profiles = [single] }
        }
        if profiles.isEmpty, let doc = try? XMLDocument(data: data), let root = doc.rootElement() {
            profiles = Self.xmlProfiles(in: root)
        }
        return Self.deduplicateHomeProfiles(profiles)
    }

    /// The same element can match through both attribute and child paths.
    /// Stable ids deduplicate that duplication without collapsing two
    /// different profiles that happen to share a title.
    static func deduplicateHomeProfiles(_ profiles: [HomeUserProfile]) -> [HomeUserProfile] {
        var seenIDs = Set<String>()
        return profiles.filter { profile in
            profile.id.isEmpty || seenIDs.insert(profile.id).inserted
        }
    }

    /// Pure selection policy shared by the live switch command and synthetic
    /// tests: exact titles must be unique; a unique id/title prefix is allowed.
    static func selectHomeProfile(_ profiles: [HomeUserProfile], query: String) throws -> HomeUserProfile {
        let q = query.lowercased()
        let exactMatches = profiles.filter { $0.title.lowercased() == q }
        let prefixMatches = profiles.filter {
            $0.title.lowercased().hasPrefix(q) || (!$0.id.isEmpty && $0.id.lowercased().hasPrefix(q))
        }
        if exactMatches.count == 1 { return exactMatches[0] }
        if exactMatches.count > 1 {
            throw CommandError("Ambiguous user title \"\(query)\": use a unique id prefix instead.")
        }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        if prefixMatches.isEmpty {
            throw CommandError("No home user matches \"\(query)\". Run `home-users` to list profiles.")
        }
        throw CommandError("Ambiguous user \"\(query)\": \(prefixMatches.map(\.title).joined(separator: ", "))")
    }

    /// Map a JSON profile dict (title/name + optional capability flags).
    static func homeUserProfile(_ dict: [String: Any]) -> HomeUserProfile? {
        func firstString(_ names: [String]) -> String? {
            for n in names { if let s = dict[n] as? String, !s.isEmpty { return s } }
            return nil
        }
        guard let title = firstString(["title", "Title", "name", "Name"]) else { return nil }
        let id = firstString(["id", "ID", "uuid", "UUID"]) ?? (dict["id"] as? Int).map(String.init) ?? ""
        func flag(_ names: [String]) -> Bool? {
            for n in names {
                guard let v = dict[n] else { continue }
                if let b = v as? Bool { return b }
                if let i = v as? Int { return i != 0 }
                if let s = v as? String { return s == "1" || s.lowercased() == "true" || s.lowercased() == "yes" }
            }
            return nil
        }
        return HomeUserProfile(id: id, title: title,
                               admin: flag(["admin", "Admin"]),
                               restricted: flag(["restricted", "Restricted"]),
                               hasPassword: flag(["hasPassword", "has_password", "HasPassword"]),
                               guest: flag(["guest", "Guest"]))
    }

    /// Collect profile-shaped XML elements (anything carrying a title/name
    /// attribute or child element) from a parsed document.
    static func xmlProfiles(in element: XMLElement) -> [HomeUserProfile] {
        var out: [HomeUserProfile] = []
        func attr(_ names: [String]) -> String? {
            for n in names { if let v = element.attribute(forName: n)?.stringValue, !v.isEmpty { return v } }
            return nil
        }
        func childText(_ names: [String]) -> String? {
            for n in names {
                for child in element.elements(forName: n) {
                    if let v = child.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
                }
            }
            return nil
        }
        func flag(_ names: [String]) -> Bool? {
            if let s = attr(names) ?? childText(names) {
                return s == "1" || s.lowercased() == "true" || s.lowercased() == "yes"
            }
            return nil
        }
        if let title = attr(["title", "Title", "name", "Name"]) ?? childText(["title", "Title", "name", "Name"]) {
            let id = attr(["id", "ID", "uuid", "UUID"]) ?? childText(["id", "ID"]) ?? ""
            out.append(HomeUserProfile(id: id, title: title,
                                       admin: flag(["admin", "Admin"]),
                                       restricted: flag(["restricted", "Restricted"]),
                                       hasPassword: flag(["hasPassword", "has_password", "HasPassword"]),
                                       guest: flag(["guest", "Guest"])))
        }
        for child in (element.children ?? []).compactMap({ $0 as? XMLElement }) {
            out.append(contentsOf: xmlProfiles(in: child))
        }
        return out
    }

    /// `home-users` — list the account's home-user profiles (sanitized).
    /// D14 prep: identifies restricted candidates (e.g. a restricted Guest).
    func homeUsers(outDirectory: URL) async throws {
        try requireLiveProbe(command: "home-users")
        let profiles = try await fetchHomeUsers()
        print("\nHome users visible to this account: \(profiles.count)")
        for p in profiles { print(p.summary) }
        if profiles.isEmpty {
            print("  (no profiles recognized — response shape may differ from the tolerant parser; inspect manually)")
        }
        try Self.writeFixture(profiles.map { p in
            ["title": p.title,
             "idPrefix": String(p.id.prefix(8)),
             "admin": p.admin.map { $0 ? "yes" : "no" } ?? "unknown",
             "restricted": p.restricted.map { $0 ? "yes" : "no" } ?? "unknown",
             "hasPassword": p.hasPassword.map { $0 ? "yes" : "no" } ?? "unknown",
             "guest": p.guest.map { $0 ? "yes" : "no" } ?? "unknown"]
        }, name: "home-users.json", directory: outDirectory)
    }

    /// Resolve a home-user profile by exact title or unique title/id prefix,
    /// switch to it with the admin account JWT, and return its short-lived
    /// user token. The token stays IN MEMORY ONLY (Phase 0 precedent, D14):
    /// never printed, logged, written to probe state, or included in fixtures.
    /// Shared by `as-user` and `discover-search --roundtrip --user`.
    func switchToHomeUser(_ userQuery: String) async throws -> (profile: HomeUserProfile, token: String, switchStatus: Int) {
        let profiles = try await fetchHomeUsers()
        let chosen = try Self.selectHomeProfile(profiles, query: userQuery)

        guard let accountToken = state.authToken, !accountToken.isEmpty else { throw CommandError("Not signed in. Run `login` first.") }
        var switchHeaders = identityHeaders()
        switchHeaders["X-Plex-Token"] = accountToken
        let switchURL = URL(string: "https://plex.tv/api/home/users/\(chosen.id)/switch")!
        let (switchData, switchHTTP) = try await rawRequest(switchURL, method: "POST", headers: switchHeaders, label: "Home-user switch")
        guard (200..<300).contains(switchHTTP.statusCode) else {
            throw CommandError("switch -> HTTP \(switchHTTP.statusCode) (expected 201; a PIN challenge or error needs manual handling). Body: \(redactedBodyPreview(switchData, limit: 200))")
        }
        guard let userToken = Self.extractUserToken(from: switchData) else {
            // The body is deliberately NOT previewed here: a 2xx switch response
            // contains the user token, and printing any fragment of an
            // unparseable body could expose it (token discipline). Inspect the
            // shape manually if this ever fires.
            throw CommandError("switch -> HTTP \(switchHTTP.statusCode) but no plausible user token located; response shape may have changed — inspect manually (body withheld: it may contain the user token)")
        }
        return (chosen, userToken, switchHTTP.statusCode)
    }

    /// Discover ratingKeys are 24-character hex (MongoDB ObjectID shape);
    /// PMS numeric ratingKeys never match, so the shape test safely
    /// discriminates watchlist-consumable keys (specs/watchlist.md).
    static func is24Hex(_ value: String) -> Bool {
        value.count == 24 && value.allSatisfy { $0.isHexDigit }
    }

    /// Filename-safe slug for fixture names derived from a search query.
    static func fixtureSlug(_ query: String) -> String {
        var slug = String(query.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "query" : String(slug.prefix(40))
    }

    /// `as-user` — switch to a home user and GET one library item as them.
    /// This is the D14 restricted-item probe: an item the admin can see but a
    /// restricted user gets 403 for is exactly the entitlement signal the app
    /// maps to `.restricted`. The switch yields a short-lived user token that
    /// is kept IN MEMORY ONLY (Phase 0 precedent): never printed, logged,
    /// written to probe state, or included in fixtures. The per-user server
    /// token follows the same discipline. The switch creates a transient user
    /// session that expires server-side; nothing is persisted.
    func asUser(ratingKey: String, userQuery: String, target: String, outDirectory: URL) async throws {
        try requireLiveProbe(command: "as-user")
        guard !userQuery.isEmpty else {
            throw CommandError("Usage: amberprobe as-user <ratingKey> --user <name|id-prefix> [host:port] [--out dir]")
        }
        // 1. Switch → short-lived user token (memory only, never printed).
        let (chosen, userToken, switchStatus) = try await switchToHomeUser(userQuery)
        print("as-user: \"\(chosen.summary)\"")
        print("  switch -> HTTP \(switchStatus); user token acquired (memory-only, never printed)")

        // 2. Identify the target server unauthenticated (mirrors findServer).
        let base = try parseTarget(target)
        let (idData, _) = try await rawRequest(base.appendingPathComponent("identity"), headers: ["Accept": "application/json"], label: "Server identity")
        guard let rawIdentity = JSON.object(idData) else { throw CommandError("Identity response was not JSON") }
        let identity = (rawIdentity["MediaContainer"] as? [String: Any]) ?? rawIdentity
        guard let machineID = identity["machineIdentifier"] as? String else { throw CommandError("Identity response missing machineIdentifier") }

        // 3. Per-user resources → per-user server token (memory only).
        var userResourceHeaders = identityHeaders()
        userResourceHeaders["X-Plex-Token"] = userToken
        let (resData, resHTTP) = try await rawRequest(URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1")!, headers: userResourceHeaders, label: "User resources")
        guard (200..<300).contains(resHTTP.statusCode) else {
            throw CommandError("user resources -> HTTP \(resHTTP.statusCode) (the user token may not grant resource access)")
        }
        let resObj = JSON.object(resData)
        let items: [Any] = JSON.array(resData) ?? ((resObj?["resources"]) as? [Any] ?? [])
        var serverVisible = false
        var userOwned = false
        var userServerToken: String?
        for item in items {
            guard let obj = item as? [String: Any] else { continue }
            let provides = (obj["provides"] as? String) ?? ""
            guard provides.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("server") else { continue }
            guard (obj["clientIdentifier"] as? String) == machineID else { continue }
            serverVisible = true
            userOwned = (obj["owned"] as? Bool) ?? false
            userServerToken = obj["accessToken"] as? String
            break
        }

        var result: [String: Any] = [
            "user": chosen.title,
            "userIdPrefix": String(chosen.id.prefix(8)),
            "admin": chosen.admin.map { $0 ? "yes" : "no" } ?? "unknown",
            "restricted": chosen.restricted.map { $0 ? "yes" : "no" } ?? "unknown",
            "ratingKey": ratingKey,
            "server": "\(machineID.prefix(12))…",
        ]

        guard serverVisible else {
            // No server resource visible to this user — restriction at the server level.
            print("RESULT: \"\(chosen.title)\" has NO visibility of this server resource (restricted at server level).")
            result["serverVisibleToUser"] = false
            result["metadataStatus"] = "n/a (server not visible)"
            try Self.writeFixture(result, name: "as-user-\(ratingKey).json", directory: outDirectory)
            return
        }
        result["serverVisibleToUser"] = true
        result["userOwnedServer"] = userOwned
        guard let userServerToken, !userServerToken.isEmpty else {
            throw CommandError("user sees the server but the resource returned no per-user accessToken")
        }

        // 4. Metadata GET as the user (header-only bearer; Accept */*).
        let metaURL = try pmsURL(base, path: "library/metadata/\(ratingKey)")
        let (metaData, metaHTTP) = try await rawRequest(metaURL, headers: mediaAuthHeaders(userServerToken), label: "metadata as \(chosen.title)")
        let interpretation: String
        switch metaHTTP.statusCode {
        case 200: interpretation = "entitled — the user sees the item (no restriction on this item)"
        case 403: interpretation = "RESTRICTED — exists but forbidden for this user (the D14 signal)"
        case 401: interpretation = "unauthorized — per-user token problem, inconclusive"
        case 404: interpretation = "not found / not visible to this user"
        default: interpretation = "unexpected status — inspect manually"
        }
        print("RESULT: \"\(chosen.title)\" GET library/metadata/\(ratingKey) -> HTTP \(metaHTTP.statusCode): \(interpretation)")
        print("  server visible to user: yes | owned=\(userOwned) | body: \(redactedBodyPreview(metaData, limit: 200))")
        result["metadataStatus"] = metaHTTP.statusCode
        result["interpretation"] = interpretation
        result["bodyPreview"] = redactedBodyPreview(metaData, limit: 300)
        try Self.writeFixture(result, name: "as-user-\(ratingKey).json", directory: outDirectory)
    }

    /// Extract the short user token from a switch response. Plex returns it
    /// under a token-named JSON key or XML attribute/element (Phase 0 observed
    /// a 20-char token in XML). Tolerant of shape; dashed-UUID identifiers are
    /// excluded. The value stays IN MEMORY — never printed or persisted.
    static func extractUserToken(from data: Data) -> String? {
        if let obj = JSON.object(data), let found = tokenInJSON(obj) { return found }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let patterns = [
            ##"[A-Za-z0-9_]*[Tt]oken[A-Za-z0-9_]*\s*=\s*"([^"]+)""##,     // XML attribute
            ##"<[A-Za-z0-9_]*[Tt]oken[A-Za-z0-9_]*>\s*([^<\s]+)\s*</"##,  // XML element text
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let value = String(text[r])
                if plausibleToken(value) { return value }
            }
        }
        return nil
    }

    /// A plausible short token: 12–64 alphanumeric/`-`/`_` chars, and not a
    /// dashed UUID (those are identifiers, not tokens).
    static func plausibleToken(_ s: String) -> Bool {
        guard s.count >= 12, s.count <= 64 else { return false }
        if UUID(uuidString: s) != nil { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    static func tokenInJSON(_ value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for (key, nested) in dict {
                if key.lowercased().contains("token"), let s = nested as? String, plausibleToken(s) { return s }
                if let found = tokenInJSON(nested) { return found }
            }
        }
        if let array = value as? [Any] {
            for item in array { if let found = tokenInJSON(item) { return found } }
        }
        return nil
    }

    // MARK: - Activity feed probes (read-only; live sessions + per-user history)

    /// Resolve a PMS server context for the activity probes (mirrors getPath).
    func activityContext(target: String) async throws -> ServerContext {
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken, !token.isEmpty else { throw CommandError("No per-server token") }
        return ServerContext(server: server, token: token, baseURL: base)
    }

    /// MediaContainer extraction shared by the activity probes.
    static func activityContainer(_ value: Any) -> [String: Any] {
        if let obj = value as? [String: Any] {
            return (obj["MediaContainer"] as? [String: Any]) ?? obj
        }
        return [:]
    }

    /// Stringify a JSON scalar (id fields arrive as String or Int).
    static func anyScalar(_ value: Any?) -> String? {
        switch value {
        case let s as String where !s.isEmpty: return s
        case let i as Int: return String(i)
        default: return nil
        }
    }

    /// Network address fields (Player.address / remotePublicAddress) can carry
    /// the user's public IP; the activity feed does not need them, so they are
    /// replaced in fixtures (privacy by omission — same spirit as the Step 16
    /// TranscodeSession.key redaction).
    static func omitNetworkAddresses(in value: Any) -> Any {
        if var dict = value as? [String: Any] {
            for key in ["address", "remotePublicAddress", "publicAddress"] where dict[key] != nil {
                dict[key] = "<omitted-network-address>"
            }
            for (key, nested) in dict { dict[key] = omitNetworkAddresses(in: nested) }
            return dict
        }
        if let array = value as? [Any] { return array.map(omitNetworkAddresses) }
        return value
    }

    /// Replace every dashed-UUID occurrence in string values (bare or embedded
    /// in paths) so tracked fixtures stay free of dashed UUIDs (Phase 6
    /// fixtures README convention). Sessions captures carry transient
    /// playback identifiers (`Player.playbackId`/`playbackSessionId`) as
    /// dashed UUIDs; the client `machineIdentifier`/`Session.id` shape is a
    /// `-com-plexapp-` identifier, handled by `redactPlexClientIdentifiers`.
    /// Field names (the wire shape) are preserved, values become
    /// `<redacted-uuid>`.
    static func redactUUIDStrings(in value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, nested) in dict { out[key] = redactUUIDStrings(in: nested) }
            return out
        }
        if let array = value as? [Any] { return array.map(redactUUIDStrings(in:)) }
        if let string = value as? String,
           let regex = try? NSRegularExpression(pattern: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}") {
            let range = NSRange(string.startIndex..., in: string)
            return regex.stringByReplacingMatches(in: string, range: range, withTemplate: "<redacted-uuid>")
        }
        return value
    }

    /// Plex client identifiers ride in sessions payloads (`Player.machineIdentifier`,
    /// `Session.id` — observed `<16-hex>-com-plexapp-android`). The Phase 6
    /// fixture convention keeps tracked files free of full client identifiers,
    /// so the activity captures replace the observed shape with
    /// `<redacted-client-id>`. Other identifier shapes stay provisional —
    /// extend the pattern only against a real capture.
    static func redactPlexClientIdentifiers(in value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, nested) in dict { out[key] = redactPlexClientIdentifiers(in: nested) }
            return out
        }
        if let array = value as? [Any] { return array.map(redactPlexClientIdentifiers(in:)) }
        if let string = value as? String,
           let regex = try? NSRegularExpression(pattern: "[0-9a-fA-F]{16}-com-plexapp-[A-Za-z0-9-]+") {
            let range = NSRange(string.startIndex..., in: string)
            return regex.stringByReplacingMatches(in: string, range: range, withTemplate: "<redacted-client-id>")
        }
        return value
    }

    /// Host:port target for targetless commands (first non-flag arg containing ":").
    func hostTarget(from args: [String]) -> String {
        args.first(where: { $0.contains(":") && !$0.hasPrefix("--") })
            ?? (ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400")
    }

    /// `sessions [host:port] [--out dir]` — full sanitized capture + summary of
    /// `GET /status/sessions`: the live "watching now" foundation for the
    /// Activity feed. Read-only PMS GET with the per-server token (header-only;
    /// same command class as `get`). Fixture: sessions-live.json.
    func sessions(target: String, outDirectory: URL) async throws {
        let context = try await activityContext(target: target)
        let value = try await authenticatedJSON("/status/sessions", context: context)
        let container = Self.activityContainer(value)
        // Pool every row key: modern PMS returns `Metadata`; classic JSON can
        // split video/music sessions into `Video`/`Track` (verifier 2026-12-27).
        var items: [Any] = []
        for key in ["Metadata", "Video", "Track"] {
            if let rows = container[key] as? [Any] { items += rows }
        }
        print("\nActive sessions: \(items.count)")
        for item in items {
            guard let dict = item as? [String: Any] else { continue }
            let title = Self.anyScalar(dict["title"]) ?? "?"
            let ratingKey = Self.anyScalar(dict["ratingKey"]) ?? "?"
            let type = Self.anyScalar(dict["type"]) ?? "?"
            let progress = "\(Self.anyScalar(dict["viewOffset"]) ?? "0")/\(Self.anyScalar(dict["duration"]) ?? "0") ms"
            print("- \(title) (\(type), rk=\(ratingKey)) progress=\(progress)")
            if let player = dict["Player"] as? [String: Any] {
                print("    Player: state=\(Self.anyScalar(player["state"]) ?? "?") userID=\(Self.anyScalar(player["userID"]) ?? "?") device=\(Self.anyScalar(player["device"]) ?? "?") platform=\(Self.anyScalar(player["platform"]) ?? "?") product=\(Self.anyScalar(player["product"]) ?? "?")")
            }
            if let user = dict["User"] as? [String: Any] {
                print("    User: id=\(Self.anyScalar(user["id"]) ?? "?") title=\(Self.anyScalar(user["title"]) ?? "?")")
            }
            if let session = dict["Session"] as? [String: Any] {
                print("    Session: id=\(Self.anyScalar(session["id"]) ?? "?")")
            }
            if dict["TranscodeSession"] != nil { print("    TranscodeSession: present") }
        }
        if items.isEmpty { print("  (no active sessions right now)") }
        // Publication shape: keep the root `MediaContainer` wrapper (fixture
        // convention), omit network addresses, redact client identifiers and
        // every dashed-UUID value (transient playback ids, machine
        // identifiers); writeFixture re-runs the secret sanitize pass.
        let safe = Self.redactUUIDStrings(in: redactClientIdentifier(Self.redactPlexClientIdentifiers(in: Self.omitNetworkAddresses(in: value))))
        try Self.writeFixture(safe, name: "sessions-live.json", directory: outDirectory)
    }

    /// `sessions-history [host:port] [--start N] [--size N] [--account-id N] [--out dir]`
    /// — full sanitized capture + per-account summary of
    /// `GET /status/sessions/history/all`: the historical activity-feed
    /// foundation (rows carry accountID + viewedAt). `--account-id` probes the
    /// community-claimed per-account filter (read-only): comparing summaries
    /// with/without it reveals whether the server honors the filter.
    /// Fixture: sessions-history.json.
    func sessionsHistory(target: String, start: Int, size: Int, accountID: Int?, outDirectory: URL) async throws {
        let context = try await activityContext(target: target)
        var query = "X-Plex-Container-Start=\(start)&X-Plex-Container-Size=\(size)"
        if let accountID { query += "&accountID=\(accountID)" }
        let value = try await authenticatedJSON("/status/sessions/history/all?\(query)", context: context)
        let container = Self.activityContainer(value)
        let items = (container["Metadata"] as? [Any]) ?? []
        print("\nHistory rows returned: \(items.count)"
            + (container["totalSize"].map { " (container totalSize: \($0))" } ?? ""))
        if let accountID {
            print("Filter probe: accountID=\(accountID) requested — the summary below is exactly what the server returned.")
        }
        var byAccount: [String: Int] = [:]
        var viewedAt: [Int] = []
        for item in items {
            guard let dict = item as? [String: Any] else { continue }
            if let acct = dict["accountID"] { byAccount[Self.anyScalar(acct) ?? "?", default: 0] += 1 }
            if let v = dict["viewedAt"] as? Int { viewedAt.append(v) }
        }
        for (acct, count) in byAccount.sorted(by: { $0.key < $1.key }) {
            print("- accountID \(acct): \(count) rows")
        }
        if let first = viewedAt.first, let last = viewedAt.last, viewedAt.count > 1 {
            print("- returned order: \(first <= last ? "ascending viewedAt (oldest first)" : "not ascending")")
        }
        if let lo = viewedAt.min(), let hi = viewedAt.max() {
            print("- viewedAt range: \(iso8601(Date(timeIntervalSince1970: TimeInterval(lo)))) … \(iso8601(Date(timeIntervalSince1970: TimeInterval(hi))))")
        }
        if let firstRow = items.compactMap({ $0 as? [String: Any] }).first {
            print("- row fields: \(firstRow.keys.sorted().joined(separator: ", "))")
        }
        // Same publication composition as `sessions`: root MediaContainer kept,
        // address omission (latent-leak guard even though 1.43.6 rows carry no
        // address fields), identifier/UUID redaction.
        let safe = Self.redactUUIDStrings(in: redactClientIdentifier(Self.redactPlexClientIdentifiers(in: Self.omitNetworkAddresses(in: value))))
        try Self.writeFixture(safe, name: "sessions-history.json", directory: outDirectory)
    }

    // MARK: - Transcode decision probe (read-only; never starts a transcode session)

    /// Verified contract for `GET /video/:/transcode/universal/decision` on PMS 1.43.6.11212
    /// (Phase 0b, 2026-12-24; full evidence in docs/phase-0/LAB.md):
    /// - `path` must be the raw item key `/library/metadata/{ratingKey}` with UNENCODED slashes.
    ///   Percent-encoded `%2F` → 400; a part key (`/library/parts/...`) → 400.
    /// - Mac-like `X-Plex-Platform` values (`Mac`, `macOS`, `mac` — all tested) or `Linux` → 400
    ///   for every decision request, any platform version. Windows/iOS/Android/tvOS → 200.
    ///   (Server-side platform whitelist; the rest of the API accepts macOS identities fine.
    ///   Amberclad must claim a supported platform for decision calls or skip the decision —
    ///   recorded as a PMS quirk, not something to "fix" client-side.)
    /// - `hasMDE=1` requires `mediaIndex`; `partIndex=-1` is rejected together with `hasMDE`
    ///   (use `partIndex=0` or omit). Without `hasMDE`, `partIndex=-1` is fine.
    /// - `add-transcode-target(...&replace=true)` → 400 in legacy (no-hasMDE) mode; `replace=true`
    ///   is accepted in MDE mode. `add-direct-play-profile(...)` is NOT a real directive — the
    ///   server silently ignores it and Plex Web never sends it.
    /// - Legacy response carries `directPlayDecisionCode`/`transcodeDecisionCode`/
    ///   `generalDecisionCode` (profile-sensitive); MDE response carries `mdeDecisionCode` plus a
    ///   `decision` attribute on `<Part>` (server-delivery decision; profile-insensitive on this
    ///   build).
    static func decisionProfileExtra(hasMDE: Bool) -> String {
        let replace = hasMDE ? "&replace=true" : ""
        return [
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mp4&videoCodec=h264|hevc&audioCodec=aac|ac3|eac3\(replace))",
            "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mkv&videoCodec=h264|hevc|av1|vc1&audioCodec=aac|ac3|eac3|mp3|opus|truehd|dts|flac\(replace))",
            "add-transcode-target(type=subtitleProfile&context=all&protocol=hls&container=webvtt&subtitleCodec=webvtt\(replace))",
        ].joined(separator: "+")
    }

    func decisionTest(_ ratingKey: String, target: String, hasMDE: Bool, platform: String) async throws {
        let base = try parseTarget(target)
        let server = try await findServer(matching: base)
        guard let token = server.accessToken else { throw CommandError("No per-server token") }

        let platformKey = platform.lowercased()
        if platformKey == "mac" || platformKey.hasPrefix("macos") || platformKey == "linux" {
            print("NOTE: PMS 1.43.6 rejects decision requests for Mac-like/Linux X-Plex-Platform values with 400 (platform whitelist). Expect HTTP 400 below; use --platform Windows to get a decision.")
        }

        // Manual query string to keep `path` byte-exact: the server 400s on percent-encoded %2F.
        // (URLComponents leaves `/` in query values unencoded, but manual building avoids any
        // encoding surprises across Foundation versions; everything else here is alphanumeric.)
        var query = [
            "path=/library/metadata/\(ratingKey)",
            "protocol=hls",
            "directPlay=1",
            "directStream=1",
            "offset=0",
            "location=lan",
            "context=streaming",
            "subtitles=auto",
        ]
        if hasMDE {
            query += ["hasMDE=1", "mediaIndex=0", "partIndex=0"]
        }
        let urlString = base.appendingPathComponent("video/:/transcode/universal/decision").absoluteString
            + "?" + query.joined(separator: "&")
        guard let url = URL(string: urlString) else { throw CommandError("Could not build decision URL") }

        let sessionIdentifier = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 25
        var headers = identityHeaders(acceptJSON: false)
        headers["Accept"] = "*/*"
        headers["X-Plex-Token"] = token
        headers["X-Plex-Platform"] = platform
        // Keep the platform version plausible for the claimed platform (cosmetic; the server
        // accepted macOS-style versions under any platform during Phase 0b isolation tests).
        switch platform.lowercased() {
        case "windows": headers["X-Plex-Platform-Version"] = "10"
        case "ios", "iphone": headers["X-Plex-Platform-Version"] = "18.0"
        case "android": headers["X-Plex-Platform-Version"] = "14"
        case "tvos", "appletv": headers["X-Plex-Platform-Version"] = "17.0"
        default: break
        }
        headers["X-Plex-Client-Profile-Name"] = "generic"
        headers["X-Plex-Client-Profile-Extra"] = Self.decisionProfileExtra(hasMDE: hasMDE)
        headers["X-Plex-Session-Identifier"] = sessionIdentifier
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        print("GET decision rk=\(ratingKey) mode=\(hasMDE ? "MDE(hasMDE=1)" : "legacy") platform=\(platform)")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CommandError("Non-HTTP response") }
        let text = redactedBodyPreview(data, limit: 6000)
        print("HTTP \(http.statusCode) · \(text.count) bytes")

        // Summary of the decision attributes, then the (sanitized, truncated) XML.
        if http.statusCode == 200 {
            for attribute in ["directPlayDecisionCode", "directPlayDecisionText", "transcodeDecisionCode",
                              "transcodeDecisionText", "generalDecisionCode", "generalDecisionText",
                              "mdeDecisionCode", "mdeDecisionText"] {
                if let range = text.range(of: "\(attribute)=\"") {
                    let tail = text[range.upperBound...]
                    if let end = tail.firstIndex(of: "\"") {
                        print("  \(attribute) = \(tail[..<end])")
                    }
                }
            }
            if let partRange = text.range(of: "<Part "), let end = text[partRange.upperBound...].firstIndex(of: ">") {
                let partAttrs = String(text[partRange.upperBound..<end])
                if let decisionRange = partAttrs.range(of: #"decision="[^"]*""#, options: .regularExpression) {
                    print("  Part \(partAttrs[decisionRange])")
                }
            }
        }
        print(text.prefix(6000))
    }

    // MARK: - Discover catalog search live probe (2026-12-29)

    /// `discover-search` — validates the global catalog (Discover) search wire
    /// contract researched 2026-12-29 (private brain: specs/discover-search.md)
    /// against `https://discover.provider.plex.tv/library/search`: required
    /// `searchTypes`, `searchProviders` groups (AVOD `plex` vs `external`),
    /// `limit` floor, container-pagination ignore, and the decision-critical
    /// fact whether `Metadata.ratingKey` is the 24-char-hex Discover key the
    /// watchlist actions consume directly. `--roundtrip` proves it end-to-end
    /// (addToWatchlist → userState → removeFromWatchlist, net-zero). Tokens
    /// are header-only; `--no-token` runs test the anonymous-read claim.
    /// Fixtures are sanitized by `writeFixture`; stage outside the repo,
    /// token-scan, then copy into docs.
    /// Live provider-decode verification (2026-12-30 perf options 2/6): runs
    /// the shipping PlexKit clients — bounded-parallel watchlist paging and
    /// single-pass `PageEnvelope`/`SearchEnvelope` decoding with the flexible
    /// String/Int id tolerance — against the live Discover provider. A
    /// provider field shape that fails to decode surfaces as the thrown
    /// error. Prints sanitized structural counts only: no tokens, titles,
    /// or account data.
    func providerDecode(query: String) async throws {
        try requireLiveProbe(command: "provider-decode")
        guard let accountToken = state.authToken, !accountToken.isEmpty else {
            throw CommandError("Not signed in. Run `login` first.")
        }
        let identity = PlexIdentity.current(clientIdentifier: state.clientIdentifier,
                                            productVersion: "0.0.0-probe")

        // Full watchlist walk: real parallel paging, every item decoded
        // through the shipping single-pass envelope.
        let watchlist = PlexWatchlistClient(identity: identity)
        let started = Date()
        let items = try await watchlist.all(token: accountToken)
        let elapsed = Date().timeIntervalSince(started)
        let mediaItems = items.filter { !($0.media ?? []).isEmpty }.count
        let partCount = items.reduce(0) {
            $0 + ($1.media ?? []).reduce(0) { $0 + ($1.parts ?? []).count }
        }
        let streamCount = items.reduce(0) {
            $0 + ($1.media ?? []).reduce(0) { $0 + ($1.streams ?? []).count }
        }
        let guidCount = items.filter { !($0.guid ?? "").isEmpty }.count
        let types = Dictionary(grouping: items, by: { $0.type ?? "?" })
            .mapValues(\.count)
            .sorted { $0.key < $1.key }
        print("provider-decode: watchlist — \(items.count) items in "
            + "\(String(format: "%.2f", elapsed))s (page size 100, up to 4 pages concurrent)")
        print("  decoded: media on \(mediaItems)/\(items.count) items, parts=\(partCount), "
            + "streams=\(streamCount), guid on \(guidCount)/\(items.count)")
        print("  types: " + types.map { "\($0.key)=\($0.value)" }.joined(separator: " "))

        // One live catalog search through the shipping SearchEnvelope decoder.
        let search = PlexDiscoverSearchClient(identity: identity)
        let results = try await search.search(token: accountToken, query: query, limit: 20)
        let searchMedia = results.filter { !($0.item.media ?? []).isEmpty }.count
        let discoverKeys = results.filter { $0.discoverKey != nil }.count
        print("provider-decode: search limit=20 — \(results.count) results, "
            + "discoverKey=\(discoverKeys)/\(results.count), media=\(searchMedia)/\(results.count)")
        print("provider-decode: PASS — live provider trees decode with the shipping "
            + "single-pass decoders")
    }

    func discoverSearch(query: String, outDirectory: URL, limit: Int, providers: String,
                        searchTypes: String, anonymous: Bool, containerStart: Int?,
                        roundtrip: Bool, roundtripUser: String?, includeMetadata: Bool) async throws {
        try requireLiveProbe(command: "discover-search")
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw CommandError("Usage: amberprobe discover-search --query \"<text>\" [--limit N] [--providers discover,PLEXAVOD] [--types movies,tv] [--no-token] [--container-start N] [--include-metadata] [--roundtrip [--user <name|id-prefix>]] [--out dir]")
        }

        var headers = identityHeaders()
        if !anonymous {
            guard let accountToken = state.authToken, !accountToken.isEmpty else {
                throw CommandError("Not signed in. Run `login` first (or pass --no-token to test the anonymous-read claim).")
            }
            headers["X-Plex-Token"] = accountToken
        }

        var components = URLComponents(string: "https://discover.provider.plex.tv/library/search")!
        var queryItems = [
            URLQueryItem(name: "query", value: trimmedQuery),
            URLQueryItem(name: "searchTypes", value: searchTypes),
            URLQueryItem(name: "searchProviders", value: providers),
            URLQueryItem(name: "limit", value: "\(max(1, limit))"),
        ]
        if let containerStart {
            queryItems.append(URLQueryItem(name: "X-Plex-Container-Start", value: "\(containerStart)"))
        }
        if includeMetadata {
            queryItems.append(URLQueryItem(name: "includeMetadata", value: "1"))
        }
        components.queryItems = queryItems
        guard let url = components.url else { throw CommandError("Could not build the discover-search URL") }

        print("discover-search: GET /library/search query=\"\(trimmedQuery)\" types=\(searchTypes) providers=\(providers) limit=\(limit) metadata=\(includeMetadata ? "yes" : "no") token=\(anonymous ? "NO (--no-token)" : "yes (header-only)")\(containerStart.map { " containerStart=\($0)" } ?? "")")
        let (data, http) = try await rawRequest(url, headers: headers, label: "discover search")
        print("  -> HTTP \(http.statusCode)")
        guard (200..<300).contains(http.statusCode) else {
            throw CommandError("search -> HTTP \(http.statusCode): \(redactedBodyPreview(data, limit: 300))")
        }
        guard let root = JSON.object(data) else {
            throw CommandError("search response was not a JSON object (Accept: application/json may have been ignored): \(redactedBodyPreview(data, limit: 200))")
        }
        let container = (root["MediaContainer"] as? [String: Any]) ?? root
        let groups = (container["SearchResults"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        print("  container identifier=\(container["identifier"] as? String ?? "?") size=\(container["size"] as? Int ?? -1) groups=\(groups.count)")

        var flat: [(groupID: String, groupTitle: String, metadata: [String: Any])] = []
        for group in groups {
            let groupID = (group["id"] as? String) ?? "?"
            let groupTitle = (group["title"] as? String) ?? ""
            print("  group \"\(groupID)\" (\(groupTitle)) size=\(group["size"] as? Int ?? -1)")
            for entry in (group["SearchResult"] as? [Any] ?? []) {
                guard let obj = entry as? [String: Any], let metadata = obj["Metadata"] as? [String: Any] else { continue }
                flat.append((groupID, groupTitle, metadata))
            }
        }

        // Decision-critical validation: watchlist-consumable results must carry
        // a 24-char-hex discover ratingKey (specs/watchlist.md key shape).
        var hexCount = 0
        var guidPresentCount = 0
        for item in flat {
            if Self.is24Hex(item.metadata["ratingKey"] as? String ?? "") { hexCount += 1 }
            if item.metadata["guid"] != nil { guidPresentCount += 1 }
        }
        print("  results: \(flat.count) total | ratingKey 24-hex: \(hexCount)/\(flat.count) | lowercase guid present: \(guidPresentCount)")
        for (index, item) in flat.prefix(10).enumerated() {
            let meta = item.metadata
            let ratingKey = meta["ratingKey"] as? String ?? ""
            let keyShape = ratingKey.isEmpty ? "MISSING" : "\(ratingKey.count)ch/\(Self.is24Hex(ratingKey) ? "hex" : "NOT-hex")"
            print("    [\(index + 1)] (\(item.groupID)) \(meta["type"] as? String ?? "?") \"\(meta["title"] as? String ?? "?")\" year=\(meta["year"].map { String(describing: $0) } ?? "—") ratingKey=\(keyShape)")
        }

        var fixture: [String: Any] = [
            "command": "discover-search",
            "capturedAt": iso8601(Date()),
            "query": trimmedQuery,
            "searchTypes": searchTypes,
            "searchProviders": providers,
            "limitRequested": limit,
            "anonymous": anonymous,
            "includeMetadata": includeMetadata,
            "httpStatus": http.statusCode,
            "containerIdentifier": container["identifier"] as? String ?? "",
            "containerSize": container["size"] as? Int ?? 0,
            "resultCount": flat.count,
            "ratingKey24HexCount": hexCount,
            "lowercaseGuidPresentCount": guidPresentCount,
            "response": container,
        ]
        if let containerStart { fixture["containerStartSent"] = containerStart }

        if roundtrip {
            guard let target = flat.first(where: { Self.is24Hex($0.metadata["ratingKey"] as? String ?? "") }),
                  let ratingKey = target.metadata["ratingKey"] as? String else {
                throw CommandError("--roundtrip: no search result carries a 24-hex discover ratingKey; contract not confirmed")
            }
            let title = (target.metadata["title"] as? String) ?? "?"
            print("  roundtrip: \"\(title)\" ratingKey=\(ratingKey) (\(target.groupID) group)")
            fixture["roundtrip"] = try await watchlistRoundtrip(ratingKey: ratingKey, title: title, groupID: target.groupID, roundtripUser: roundtripUser)
        }

        var nameSuffix = ""
        if anonymous { nameSuffix += "-no-token" }
        if let containerStart { nameSuffix += "-container-start\(containerStart)" }
        if limit != 20 { nameSuffix += "-limit\(limit)" }
        if includeMetadata { nameSuffix += "-include-metadata" }
        if roundtrip { nameSuffix += "-roundtrip" }
        try Self.writeFixture(fixture, name: "discover-search-\(Self.fixtureSlug(trimmedQuery))\(nameSuffix).json", directory: outDirectory)
    }

    /// Watchlist add → userState → remove round trip on one search-result
    /// ratingKey (net-zero on the chosen profile). Default: the admin account
    /// token; `--user` switches to a managed profile (memory-only token, D14
    /// precedent). Never prints or persists any token.
    func watchlistRoundtrip(ratingKey: String, title: String, groupID: String, roundtripUser: String?) async throws -> [String: Any] {
        var token = state.authToken ?? ""
        var profile = "admin account token"
        var switchStatus: Int?
        if let userQuery = roundtripUser, !userQuery.isEmpty {
            let switched = try await switchToHomeUser(userQuery)
            token = switched.token
            switchStatus = switched.switchStatus
            profile = "managed profile \"\(switched.profile.title)\" (memory-only token)"
        }
        guard !token.isEmpty else { throw CommandError("--roundtrip requires a signed-in account token (run `login` first)") }

        var watchlistHeaders = identityHeaders()
        watchlistHeaders["X-Plex-Token"] = token

        func countWatchlist() async throws -> Int {
            var c = URLComponents(string: "https://discover.provider.plex.tv/library/sections/watchlist/all")!
            c.queryItems = [
                URLQueryItem(name: "includeCollections", value: "1"),
                URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
                URLQueryItem(name: "X-Plex-Container-Size", value: "1"),
            ]
            guard let url = c.url else { throw CommandError("Invalid watchlist count URL") }
            let (d, h) = try await rawRequest(url, headers: watchlistHeaders, label: "watchlist count")
            guard (200..<300).contains(h.statusCode), let obj = JSON.object(d) else {
                throw CommandError("watchlist count -> HTTP \(h.statusCode) (expected 2xx + totalSize)")
            }
            let mc = (obj["MediaContainer"] as? [String: Any]) ?? obj
            guard let total = mc["totalSize"] as? Int else {
                throw CommandError("watchlist count response missing totalSize (HTTP \(h.statusCode))")
            }
            return total
        }

        func userState() async throws -> (status: Int, watchlisted: Bool?, preview: String) {
            guard let url = URL(string: "https://discover.provider.plex.tv/library/metadata/\(ratingKey)/userState") else {
                throw CommandError("Invalid userState URL")
            }
            let (d, h) = try await rawRequest(url, headers: watchlistHeaders, label: "userState")
            var watchlisted: Bool?
            if let obj = JSON.object(d) {
                let mc = (obj["MediaContainer"] as? [String: Any]) ?? obj
                if let states = mc["UserState"] as? [Any],
                   let first = states.first as? [String: Any] {
                    // watchlistedAt is a numeric epoch-seconds value when the
                    // item is listed and the key is absent when not (live
                    // fixture 2026-12-29); tolerate a String shape defensively.
                    if let value = first["watchlistedAt"] {
                        switch value {
                        case let string as String: watchlisted = !string.isEmpty
                        case let number as NSNumber: watchlisted = number.intValue > 0
                        default: watchlisted = false
                        }
                    } else {
                        watchlisted = false
                    }
                }
            }
            return (h.statusCode, watchlisted, redactedBodyPreview(d, limit: 240))
        }

        let beforeCount = try await countWatchlist()
        print("    watchlist before: \(beforeCount) item(s)")

        // Net-zero guard (verifier fix 2026-12-29): never remove an item this
        // run did not add. If the catalog item is already watchlisted, skip
        // both mutations instead of leaving the account net-negative.
        let preAdd = try await userState()
        // Unknown pre-state must not fall through to mutations: a failed or
        // odd-shape userState read could hide an existing membership and make
        // the remove net-negative (verifier nit 2026-12-29).
        guard (200..<300).contains(preAdd.status), preAdd.watchlisted != nil else {
            throw CommandError("pre-add userState unreadable (HTTP \(preAdd.status)) — refusing to mutate")
        }
        let alreadyWatchlisted = preAdd.watchlisted == true
        print("    userState before add: HTTP \(preAdd.status), watchlistedAt=\(preAdd.watchlisted.map { $0 ? "yes" : "no" } ?? "unknown")")

        var addStatus = 0
        var addPreview = ""
        var removeStatus = 0
        var removePreview = ""
        var removeEstablished = false
        if alreadyWatchlisted {
            print("    item already watchlisted — skipping add and remove (net-zero preserved)")
        } else {
            guard let addURL = URL(string: "https://discover.provider.plex.tv/actions/addToWatchlist?ratingKey=\(ratingKey)") else {
                throw CommandError("Invalid addToWatchlist URL")
            }
            let (addData, addHTTP) = try await rawRequest(addURL, method: "PUT", headers: watchlistHeaders, label: "addToWatchlist")
            addStatus = addHTTP.statusCode
            addPreview = redactedBodyPreview(addData, limit: 120)
            print("    addToWatchlist -> HTTP \(addStatus): \(addPreview)")
            guard (200..<300).contains(addStatus) else {
                throw CommandError("addToWatchlist failed (HTTP \(addStatus)) — refusing remove/cleanup")
            }
        }
        // Read membership BETWEEN the two mutations (verifier follow-up
        // 2026-12-29): an after-add read taken post-remove sees the removed
        // state and mis-verdicts a healthy round trip.
        let afterAdd = try await userState()
        let afterAddCount = try await countWatchlist()
        print("    userState after add: HTTP \(afterAdd.status), watchlistedAt=\(afterAdd.watchlisted.map { $0 ? "yes" : "no" } ?? "unknown") | count \(beforeCount) → \(afterAddCount)")
        print("    userState body: \(afterAdd.preview)")

        if !alreadyWatchlisted {
            // Only a confirmed transition caused by this run authorizes the
            // remove. If the add or post-add read is ambiguous, stop rather
            // than deleting membership another actor may own.
            guard (200..<300).contains(afterAdd.status),
                  afterAdd.watchlisted == true,
                  afterAddCount > beforeCount else {
                throw CommandError("post-add membership was not confirmed — refusing remove/cleanup")
            }
            removeEstablished = true
            guard let removeURL = URL(string: "https://discover.provider.plex.tv/actions/removeFromWatchlist?ratingKey=\(ratingKey)") else {
                throw CommandError("Invalid removeFromWatchlist URL")
            }
            let (removeData, removeHTTP) = try await rawRequest(removeURL, method: "PUT", headers: watchlistHeaders, label: "removeFromWatchlist")
            removeStatus = removeHTTP.statusCode
            removePreview = redactedBodyPreview(removeData, limit: 120)
            print("    removeFromWatchlist -> HTTP \(removeStatus): \(removePreview)")
        }
        let afterRemove = try await userState()
        let afterRemoveCount = try await countWatchlist()
        print("    userState after remove: HTTP \(afterRemove.status), watchlistedAt=\(afterRemove.watchlisted.map { $0 ? "yes" : "no" } ?? "unknown") | count \(afterAddCount) → \(afterRemoveCount)")
        print("    userState body: \(afterRemove.preview)")

        // Count transitions are the primary membership evidence (add/remove are
        // 2xx-empty-container by contract); the userState body is supplementary
        // shape evidence for the fixture.
        let addAccepted = (200..<300).contains(addStatus)
        let removeAccepted = (200..<300).contains(removeStatus)
        let verdict: String
        if alreadyWatchlisted {
            verdict = "SKIPPED — catalog item already watchlisted; add/remove not performed (net-zero preserved)"
        } else if removeEstablished, addAccepted, removeAccepted,
                  afterAdd.watchlisted == true, afterAddCount > beforeCount,
                  (200..<300).contains(afterRemove.status), afterRemove.watchlisted == false,
                  afterRemoveCount == beforeCount {
            verdict = "PASS — search ratingKey added to and removed from the live watchlist (count \(beforeCount) → \(afterAddCount) → \(beforeCount), net-zero)"
        } else {
            verdict = "INCONCLUSIVE — inspect statuses/counts above"
        }
        print("RESULT: discover-search ratingKey → watchlist round trip: \(verdict)")

        var roundtrip: [String: Any] = [
            "profile": profile,
            "ratingKey": ratingKey,
            "title": title,
            "groupID": groupID,
            "watchlistCountBefore": beforeCount,
            "addStatus": addStatus,
            "userStateAfterAddStatus": afterAdd.status,
            "watchlistedAfterAdd": afterAdd.watchlisted.map { $0 as Any } ?? NSNull(),
            "userStateAfterAddPreview": afterAdd.preview,
            "watchlistCountAfterAdd": afterAddCount,
            "removeStatus": removeStatus,
            "userStateAfterRemoveStatus": afterRemove.status,
            "watchlistedAfterRemove": afterRemove.watchlisted.map { $0 as Any } ?? NSNull(),
            "userStateAfterRemovePreview": afterRemove.preview,
            "watchlistCountAfterRemove": afterRemoveCount,
            "skippedAlreadyWatchlisted": alreadyWatchlisted,
            "verdict": verdict,
        ]
        if let switchStatus { roundtrip["switchStatus"] = switchStatus }
        return roundtrip
    }

    // MARK: - Live-probe argument parsing (Step 16 commands)

    /// `--out <dir>` override; otherwise the default staging directory.
    // MARK: - Payload projection probe (2026-12-30, large-library responsiveness)

    /// Measures the payload/decode effect of `excludeElements` / `excludeFields`
    /// projections on one `/library/sections/{id}/all` page (plus `/hubs?count=`),
    /// reporting exactly which per-item keys each variant loses versus the
    /// unprojected baseline. Read-only; env-gated like the other live probes;
    /// the server token stays header-only. Writes a sanitized JSON summary.
    func projectionProbe(target: String, sectionID: String?, pageSize: Int,
                          outDirectory: URL) async throws {
        try requireLiveProbe(command: "projection")
        let context = try await activityContext(target: target)

        // Resolve the section under test (default: the first movie section).
        var section = sectionID
        if section == nil {
            let sectionsValue = try await authenticatedJSON("library/sections", context: context)
            let dirs = Self.activityContainer(sectionsValue)["Directory"] as? [[String: Any]] ?? []
            let pick = dirs.first(where: { ($0["type"] as? String) == "movie" }) ?? dirs.first
            section = pick?["key"].flatMap { Self.anyScalar($0) }
        }
        guard let sectionKey = section, !sectionKey.isEmpty else {
            throw CommandError("projection: no library section available")
        }
        print("projection: section=\(sectionKey) pageSize=\(pageSize)")

        func fetchSectionPage(_ extra: [URLQueryItem]) async throws -> Data {
            var query = [
                URLQueryItem(name: "X-Plex-Container-Start", value: "0"),
                URLQueryItem(name: "X-Plex-Container-Size", value: "\(pageSize)"),
            ]
            query.append(contentsOf: extra)
            let url = try pmsURL(context.baseURL,
                                 path: "library/sections/\(sectionKey)/all", query: query)
            let (data, http) = try await rawRequest(url, headers: serverAuthHeaders(context.token),
                                                    label: "projection section page")
            guard (200..<300).contains(http.statusCode) else {
                throw CommandError("projection: section page HTTP \(http.statusCode)")
            }
            return data
        }

        /// Parse + item list + parse time for one response payload.
        func parseItems(_ data: Data) -> (items: [[String: Any]], bytes: Int, parseMS: Int) {
            let started = Date()
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let container = parsed.flatMap { $0["MediaContainer"] as? [String: Any] } ?? [:]
            let items = container["Metadata"] as? [[String: Any]] ?? []
            return (items, data.count, Int(Date().timeIntervalSince(started) * 1000))
        }

        /// Per-item presence counts for the fields the grid/shelf UI consumes.
        func presence(_ items: [[String: Any]], _ fields: [String]) -> [String: Int] {
            var counts: [String: Int] = [:]
            for field in fields {
                counts[field] = items.filter { item in
                    if let value = item[field] { return !(value is NSNull) }
                    return false
                }.count
            }
            return counts
        }

        let gridFields = ["ratingKey", "title", "type", "thumb", "Guid", "year",
                          "duration", "viewOffset", "viewCount", "contentRating",
                          "audienceRating", "userRating", "rating"]
        let wideElements = "Media,Genre,Country,Director,Writer,Producer,Role"
        let variants: [(String, [URLQueryItem])] = [
            ("baseline", []),
            ("excludeElements=Media", [URLQueryItem(name: "excludeElements", value: "Media")]),
            ("excludeElements=wide", [URLQueryItem(name: "excludeElements", value: wideElements)]),
            ("excludeFields=summary,tagline", [URLQueryItem(name: "excludeFields", value: "summary,tagline")]),
            ("combined", [
                URLQueryItem(name: "excludeElements", value: wideElements),
                URLQueryItem(name: "excludeFields", value: "summary,tagline"),
            ]),
        ]

        var baselineItems: [[String: Any]] = []
        var baselineBytes = 0
        var rows: [[String: Any]] = []
        print("\n— section page variants —")
        for (label, query) in variants {
            let data = try await fetchSectionPage(query)
            let (items, bytes, parseMS) = parseItems(data)
            if label == "baseline" {
                baselineItems = items
                baselineBytes = bytes
            }
            // Keys lost per item versus the baseline item at the same index
            // (aligned by ratingKey so order shifts can't fake a loss).
            var keysLost: [String: Int] = [:]
            if label != "baseline" {
                for (index, item) in items.enumerated() where index < baselineItems.count {
                    guard Self.anyScalar(item["ratingKey"]) == Self.anyScalar(baselineItems[index]["ratingKey"]) else { continue }
                    for key in Set(baselineItems[index].keys).subtracting(item.keys) {
                        keysLost[key, default: 0] += 1
                    }
                }
            }
            let fields = presence(items, gridFields)
            let reduction = baselineBytes > 0 ? Int(Double(bytes) / Double(baselineBytes) * 100) : 100
            let lostText = keysLost.isEmpty
                ? "none"
                : keysLost.sorted { $0.value > $1.value }.prefix(8)
                    .map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
            print("\(label)")
            print("  bytes=\(bytes) (\(reduction)% of baseline)  items=\(items.count)  parse=\(parseMS)ms")
            print("  grid-field presence=\(fields.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
            print("  keysLost(vs baseline): \(lostText)")
            var row: [String: Any] = [
                "variant": label,
                "bytes": bytes,
                "percentOfBaseline": reduction,
                "items": items.count,
                "parseMS": parseMS,
                "gridFieldPresence": fields,
            ]
            if !keysLost.isEmpty { row["keysLost"] = keysLost }
            rows.append(row)
        }

        // Hub probe: does the projection apply to /hubs?count= too?
        print("\n— hubs probe —")
        var hubRows: [[String: Any]] = []
        var baselineHubItems: [[String: Any]] = []
        for (label, extra) in [("hubs-baseline", []),
                               ("hubs-excludeElements=Media", [URLQueryItem(name: "excludeElements", value: "Media")])] {
            var query = [URLQueryItem(name: "count", value: "12")]
            query.append(contentsOf: extra)
            let url = try pmsURL(context.baseURL, path: "hubs", query: query)
            let (data, http) = try await rawRequest(url, headers: serverAuthHeaders(context.token),
                                                    label: "projection hubs")
            guard (200..<300).contains(http.statusCode) else {
                print("  \(label): HTTP \(http.statusCode) — probe skipped")
                hubRows.append(["variant": label, "status": http.statusCode])
                continue
            }
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let container = parsed.flatMap { $0["MediaContainer"] as? [String: Any] } ?? [:]
            let hubs = container["Hub"] as? [[String: Any]] ?? []
            let hubItems = hubs.flatMap { $0["Metadata"] as? [[String: Any]] ?? [] }
            if label == "hubs-baseline" { baselineHubItems = hubItems }
            var keysLost: [String: Int] = [:]
            if label != "hubs-baseline" {
                for (index, item) in hubItems.enumerated() where index < baselineHubItems.count {
                    guard Self.anyScalar(item["ratingKey"]) == Self.anyScalar(baselineHubItems[index]["ratingKey"]) else { continue }
                    for key in Set(baselineHubItems[index].keys).subtracting(item.keys) {
                        keysLost[key, default: 0] += 1
                    }
                }
            }
            let mediaPresent = hubItems.contains { $0["Media"] != nil }
            print("\(label): bytes=\(data.count) hubs=\(hubs.count) items=\(hubItems.count) mediaPresent=\(mediaPresent) keysLost=\(keysLost.isEmpty ? "none" : keysLost.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)×\($0.value)" }.joined(separator: ","))")
            var hubRow: [String: Any] = [
                "variant": label,
                "bytes": data.count,
                "hubs": hubs.count,
                "items": hubItems.count,
                "mediaPresent": mediaPresent,
            ]
            if !keysLost.isEmpty { hubRow["keysLost"] = keysLost }
            hubRows.append(hubRow)
        }

        let summary: [String: Any] = [
            "command": "projection",
            "section": sectionKey,
            "pageSize": pageSize,
            "baselineBytes": baselineBytes,
            "sectionVariants": rows,
            "hubVariants": hubRows,
        ]
        print("\nwriting sanitized summary…")
        try Self.writeFixture(summary, name: "projection-summary.json", directory: outDirectory)
    }

    func outDirectory(from args: [String]) -> URL {
        if let i = args.firstIndex(of: "--out"), args.indices.contains(i + 1) {
            return URL(fileURLWithPath: args[i + 1], isDirectory: true)
        }
        return defaultCaptureDirectory
    }

    /// Value of a `--flag` argument (nil when absent).
    func flagValue(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }

    /// Positional args for the live-probe commands: the first bare numeric arg is
    /// the ratingKey; the first bare `host:port` arg is the target. Flag values are
    /// skipped, so `--media 0` is never mistaken for a ratingKey.
    func liveProbePositional(_ args: [String]) -> (ratingKey: String?, target: String) {
        var afterFlag = false
        var ratingKey: String?
        var target: String?
        for arg in args {
            if arg.hasPrefix("--") { afterFlag = true; continue }
            if afterFlag { afterFlag = false; continue }
            if ratingKey == nil && Int(arg) != nil { ratingKey = arg }
            if target == nil && arg.contains(":") { target = arg }
        }
        let fallback = ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400"
        return (ratingKey, target ?? fallback)
    }

    func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            print("""
            amberprobe — Phase 0 probe for Amberclad

            Usage:
              amberprobe login                 JWT PIN sign-in, validate account, list server resources
              amberprobe resources             List Plex Media Server resources and connections
              amberprobe account               Re-validate and print the signed-in account
              amberprobe probe <host:port>     Authenticate to the given PMS using its per-server resource token
              amberprobe get <path> [host:port] Fetch a PMS JSON path with the server token (tokens redacted)
              amberprobe range <path> [host:port] Range-GET the first 1024 bytes of a server path (download probe)
              amberprobe decision <ratingKey> [host:port] [--no-mde] [--platform <name>]  Transcode decision probe (read-only; prints XML + decision summary; defaults: platform=Windows, MDE mode on)
              amberprobe snapshot <out-dir> [host:port]  Save sanitized Phase 0 fixtures for the test server
              amberprobe sessions [host:port] [--out dir]   Live /status/sessions: full sanitized capture + per-session summary (Activity feed foundation)
              amberprobe sessions-history [host:port] [--start N] [--size N] [--account-id N] [--out dir]   Per-user watch history /status/sessions/history/all: capture + per-account summary (Activity feed foundation)
              amberprobe logout                Remove local probe credentials/state

            Phase 6 + D14 live probes — require AMBERCLAD_LIVE_PROBE=1 (they refuse to run without it):
              amberprobe part-range <ratingKey> [host:port] [--media i] [--part j] [--bytes A-B] [--resume-at N] [--if-range etag] [--out dir]
              amberprobe part-key-refresh <ratingKey> [host:port] [--out dir]
              amberprobe download-queue <ratingKey> [host:port] [--platform <name>] [--out dir]   (creates a queue item, then deletes it — cleans up; default macOS identity hits the decision whitelist, --platform Windows enqueues)
              amberprobe entitlement <ratingKey> [host:port] [--out dir]      (bad-token 401 / nonexistent-key 404)
              amberprobe home-users [--out dir]                                (lists home-user profiles; sanitized; D14 prep)
              amberprobe as-user <ratingKey> --user <name|id-prefix> [host:port] [--out dir]  (switch to a home user + GET one item as them; restricted-item evidence for D14; tokens memory-only)
              amberprobe discover-search --query "<text>" [--limit N] [--providers discover,PLEXAVOD] [--types movies,tv] [--no-token] [--container-start N] [--include-metadata] [--roundtrip [--user <name|id-prefix>]] [--out dir]  (global catalog search contract evidence; --roundtrip proves a search ratingKey drives addToWatchlist/removeFromWatchlist net-zero; tokens header-only)
              amberprobe projection [host:port] [--section <id>] [--size N] [--out dir]   (payload projection probe: excludeElements/excludeFields effect on a section page + /hubs; read-only, sanitized summary only)
              amberprobe provider-decode [--query "<text>"]   (live single-pass decode verification: runs the shipping watchlist + catalog-search clients against Discover; read-only, sanitized structural counts only)
            """)
            return
        }

        if command == "logout" {
            if FileManager.default.fileExists(atPath: config.stateFile.path) {
                try FileManager.default.removeItem(at: config.stateFile)
            }
            print("Local probe state removed.")
            return
        }

        try loadOrCreateState()
        print("Probe client=\(state.clientIdentifier.prefix(8))… (state: \(config.stateDirectory.path))")

        switch command {
        case "login":
            try await login()
        case "resources":
            try await resources()
        case "account":
            try await printAccount()
        case "probe":
            guard args.count >= 2 else { throw CommandError("Usage: amberprobe probe <host:port>") }
            try await probeTestServer(args[1])
        case "get":
            guard args.count >= 2 else { throw CommandError("Usage: amberprobe get <path> [host:port]") }
            let target = args.count >= 3 ? args[2] : (ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400")
            try await getPath(args[1], target: target)
        case "range":
            guard args.count >= 2 else { throw CommandError("Usage: amberprobe range <path> [host:port]") }
            let target = args.count >= 3 ? args[2] : (ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400")
            try await rangeTest(args[1], target: target)
        case "decision":
            // ratingKey = first numeric argument; target = first argument containing ":" (host:port).
            guard let ratingKey = args.dropFirst().first(where: { Int($0) != nil }) else {
                throw CommandError("Usage: amberprobe decision <ratingKey> [host:port] [--no-mde] [--platform <name>]")
            }
            let target = args.first(where: { $0.contains(":") && !$0.hasPrefix("--") }) ?? (ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400")
            // PMS 1.43.6 decision platform whitelist: Mac-like/Linux → 400, Windows/iOS/Android/tvOS → 200.
            var platform = "Windows"
            if let index = args.firstIndex(of: "--platform"), args.indices.contains(index + 1) {
                platform = args[index + 1]
            }
            try await decisionTest(ratingKey, target: target, hasMDE: !args.contains("--no-mde"), platform: platform)
        case "snapshot":
            guard args.count >= 2 else { throw CommandError("Usage: amberprobe snapshot <out-dir> [host:port]") }
            let out = URL(fileURLWithPath: args[1], isDirectory: true)
            let target = args.count >= 3 ? args[2] : (ProcessInfo.processInfo.environment["AMBERCLAD_TEST_SERVER"] ?? "test-server.invalid:32400")
            try await snapshot(outDirectory: out, target: target)
        case "part-range":
            let (ratingKey, target) = liveProbePositional(args)
            guard let ratingKey else {
                throw CommandError("Usage: amberprobe part-range <ratingKey> [host:port] [--media i] [--part j] [--bytes A-B] [--resume-at N] [--if-range etag] [--out dir]")
            }
            try await partRange(ratingKey: ratingKey, target: target, outDirectory: outDirectory(from: args),
                                mediaIndex: Int(flagValue(args, "--media") ?? "0") ?? 0,
                                partIndex: Int(flagValue(args, "--part") ?? "0") ?? 0,
                                byteRange: flagValue(args, "--bytes"),
                                resumeAt: Int(flagValue(args, "--resume-at") ?? ""),
                                ifRange: flagValue(args, "--if-range"))
        case "part-key-refresh":
            let (ratingKey, target) = liveProbePositional(args)
            guard let ratingKey else {
                throw CommandError("Usage: amberprobe part-key-refresh <ratingKey> [host:port] [--out dir]")
            }
            try await partKeyRefresh(ratingKey: ratingKey, target: target, outDirectory: outDirectory(from: args))
        case "download-queue":
            let (ratingKey, target) = liveProbePositional(args)
            guard let ratingKey else {
                throw CommandError("Usage: amberprobe download-queue <ratingKey> [host:port] [--platform <name>] [--out dir]")
            }
            // PMS 1.43.6 download-queue decision platform whitelist (same as the
            // transcode decision endpoint): Mac-like/Linux → item lands at
            // status "error" (decisionError); Windows/iOS/Android/tvOS → decision
            // succeeds and the item can be enqueued. Default = real macOS identity.
            try await downloadQueueFlow(ratingKey: ratingKey, target: target,
                                        outDirectory: outDirectory(from: args),
                                        platform: flagValue(args, "--platform"))
        case "entitlement":
            let (ratingKey, target) = liveProbePositional(args)
            guard let ratingKey else {
                throw CommandError("Usage: amberprobe entitlement <ratingKey> [host:port] [--out dir]")
            }
            try await entitlement(ratingKey: ratingKey, target: target, outDirectory: outDirectory(from: args))
        case "home-users":
            try await homeUsers(outDirectory: outDirectory(from: args))
        case "as-user":
            let (ratingKey, target) = liveProbePositional(args)
            guard let ratingKey else {
                throw CommandError("Usage: amberprobe as-user <ratingKey> --user <name|id-prefix> [host:port] [--out dir]")
            }
            guard let user = flagValue(args, "--user") else {
                throw CommandError("as-user requires --user <name|id-prefix> (run `home-users` to list profiles)")
            }
            try await asUser(ratingKey: ratingKey, userQuery: user, target: target, outDirectory: outDirectory(from: args))
        case "discover-search":
            guard let query = flagValue(args, "--query") else {
                throw CommandError("Usage: amberprobe discover-search --query \"<text>\" [--limit N] [--providers discover,PLEXAVOD] [--types movies,tv] [--no-token] [--container-start N] [--include-metadata] [--roundtrip [--user <name|id-prefix>]] [--out dir]")
            }
            try await discoverSearch(query: query,
                                     outDirectory: outDirectory(from: args),
                                     limit: Int(flagValue(args, "--limit") ?? "20") ?? 20,
                                     providers: flagValue(args, "--providers") ?? "discover,PLEXAVOD",
                                     searchTypes: flagValue(args, "--types") ?? "movies,tv",
                                     anonymous: args.contains("--no-token"),
                                     containerStart: Int(flagValue(args, "--container-start") ?? ""),
                                     roundtrip: args.contains("--roundtrip"),
                                     roundtripUser: flagValue(args, "--user"),
                                     includeMetadata: args.contains("--include-metadata"))
        case "projection":
            try await projectionProbe(target: hostTarget(from: args),
                                      sectionID: flagValue(args, "--section"),
                                      pageSize: Int(flagValue(args, "--size") ?? "60") ?? 60,
                                      outDirectory: outDirectory(from: args))
        case "provider-decode":
            try await providerDecode(query: flagValue(args, "--query") ?? "matrix")
        case "sessions":
            try await sessions(target: hostTarget(from: args), outDirectory: outDirectory(from: args))
        case "sessions-history":
            try await sessionsHistory(target: hostTarget(from: args),
                                      start: Int(flagValue(args, "--start") ?? "0") ?? 0,
                                      size: Int(flagValue(args, "--size") ?? "20") ?? 20,
                                      accountID: flagValue(args, "--account-id").flatMap { Int($0) },
                                      outDirectory: outDirectory(from: args))
        default:
            throw CommandError("Unknown command: \(command)")
        }
    }
}

@main
struct AmberProbeMain {
    @MainActor
    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        do {
            try await Probe().run()
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }
}
