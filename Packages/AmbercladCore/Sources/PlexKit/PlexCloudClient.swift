import Foundation

/// Shared ephemeral session: no on-disk URLCache/cookies, so tokens in
/// request headers never persist to disk (PLAN.md §3.2/§3.3).
public enum PlexURLSession {
    public static let ephemeral: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}

/// plex.tv cloud API: account, resources, Home users (PLAN.md §3.1).
/// All calls use the account JWT as bearer.
public struct PlexCloudClient: Sendable {
    private let identity: PlexIdentity
    private let session: URLSession

    public init(identity: PlexIdentity, session: URLSession = PlexURLSession.ephemeral) {
        self.identity = identity
        self.session = session
    }

    private func get(_ url: URL, token: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        for (key, value) in identity.headers(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("cloud")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return data
    }

    /// `GET https://clients.plex.tv/api/v2/user` — the signed-in account.
    /// `id` arrives as a JSON number on real accounts (fixture: 123456787),
    /// so both number and string forms are accepted.
    public func currentUser(token: String) async throws -> PlexAccount {
        let data = try await get(URL(string: "https://clients.plex.tv/api/v2/user")!, token: token)
        return try Self.parseAccount(data)
    }

    static func parseAccount(_ data: Data) throws -> PlexAccount {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let idValue = object["id"] else {
            throw PlexAPIError.decoding("user response missing id")
        }
        let id: String
        if let string = idValue as? String {
            id = string
        } else if let number = idValue as? NSNumber {
            id = number.stringValue
        } else {
            throw PlexAPIError.decoding("user id has unsupported type \(type(of: idValue))")
        }
        // Plex Pass capability: `roles` (verified live: ["plexpass"]) is
        // preferred; `subscription.active` is the fallback. Unknown when
        // neither field is present so callers never guess entitlement.
        let roles = object["roles"] as? [String]
        let subscriptionActive = (object["subscription"] as? [String: Any])?["active"] as? Bool
        let plexPass: Bool?
        if let roles {
            plexPass = roles.contains { $0.lowercased() == "plexpass" }
        } else {
            plexPass = subscriptionActive
        }
        return PlexAccount(
            id: id,
            title: object["title"] as? String,
            friendlyName: object["friendlyName"] as? String,
            email: object["email"] as? String,
            home: object["home"] as? Bool,
            homeAdmin: object["homeAdmin"] as? Bool,
            guest: object["guest"] as? Bool,
            plexPass: plexPass,
            thumb: object["thumb"] as? String
        )
    }

    /// `GET https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1`
    /// — owned + shared servers with per-server access tokens (verified live).
    public func resources(token: String) async throws -> [PlexResource] {
        let url = URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1")!
        let data = try await get(url, token: token)
        return try Self.parseResources(data)
    }

    static func parseResources(_ data: Data) throws -> [PlexResource] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw PlexAPIError.decoding("resources response is not a JSON array")
        }
        var result: [PlexResource] = []
        for object in array {
            let connections: [PlexConnection] = ((object["connections"] as? [[String: Any]]) ?? []).compactMap { entry in
                guard let uri = entry["uri"] as? String else { return nil }
                return PlexConnection(
                    address: entry["address"] as? String ?? "",
                    port: entry["port"] as? Int,
                    protocolField: entry["protocol"] as? String ?? "http",
                    uri: uri,
                    local: entry["local"] as? Bool ?? false
                )
            }
            result.append(PlexResource(
                name: object["name"] as? String ?? "Server",
                provides: object["provides"] as? String ?? "",
                presence: object["presence"] as? Bool ?? false,
                owned: object["owned"] as? Bool ?? false,
                accessToken: object["accessToken"] as? String,
                connections: connections,
                publicAddress: object["publicAddress"] as? String,
                home: object["home"] as? Bool,
                ownerId: object["ownerId"] as? String
            ))
        }
        return result.filter { $0.isServer }
    }

    /// `POST https://plex.tv/api/home/users/{id}/switch` — exchanges the
    /// signed-in account token for a Plex Home profile's account token.
    /// The PIN (when the profile is protected) travels in the `pin` query
    /// parameter per the de-facto API used by Plex clients; the returned
    /// token stays in memory (callers exchange it for per-server tokens via
    /// `/api/v2/resources`). Never log the URL or the returned token.
    public func switchHomeUser(id: String, accountToken: String, pin: String? = nil) async throws -> String {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        guard var components = URLComponents(string: "https://plex.tv/api/home/users/\(encoded)/switch") else {
            throw PlexAPIError.invalidResponse("home user switch URL")
        }
        if let pin, !pin.isEmpty {
            components.queryItems = [URLQueryItem(name: "pin", value: pin)]
        }
        guard let url = components.url else {
            throw PlexAPIError.invalidResponse("home user switch URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        for (key, value) in identity.headers(token: accountToken) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("home user switch")
        }
        // protected profiles answer 403 with error code 1041 ("Invalid PIN");
        // 401 means the account token itself was rejected.
        if http.statusCode == 401 || http.statusCode == 403 {
            if Self.switchErrorCode(in: data) == 1041 {
                throw (pin?.isEmpty ?? true) ? PlexHomeSwitchError.pinRequired : PlexHomeSwitchError.pinRejected
            }
            if http.statusCode == 401 { throw PlexHomeSwitchError.tokenRejected }
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        guard let token = Self.extractSwitchToken(from: data), !token.isEmpty else {
            // Withhold the body: a 2xx switch response contains the user token.
            throw PlexAPIError.decoding("home user switch response missing token")
        }
        return token
    }

    /// plex.tv error envelope: `{"errors":[{"code":1041,"message":"Invalid PIN"}]}`.
    static func switchErrorCode(in data: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let errors = object["errors"] as? [[String: Any]],
           let code = errors.first?["code"] as? Int {
            return code
        }
        return object["code"] as? Int
    }

    /// Extracts the switched user token from a JSON (`authToken` /
    /// `authenticationToken`) or XML (`authenticationToken` attribute) body.
    static func extractSwitchToken(from data: Data) -> String? {
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in ["authToken", "authenticationToken", "token"] {
                if let value = object[key] as? String, !value.isEmpty { return value }
            }
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let patterns = [
            #"(?i)\b(?:authenticationToken|authToken)="([^"]+)""#,
            #"(?i)<(?:authenticationToken|authToken)>\s*([^<\s]+)\s*</"#,
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let value = String(text[range])
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    /// `GET https://plex.tv/api/home/users` — answers with **XML** even with
    /// `Accept: application/json` (verified live, Phase 0a). Parsed leniently
    /// for `User` elements and their attributes.
    public func homeUsers(token: String) async throws -> [PlexHomeUser] {
        let url = URL(string: "https://plex.tv/api/home/users")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in identity.headers(acceptJSON: false, token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PlexAPIError.transport(PlexRedactor.redact(String(describing: error)))
        }
        guard let http = response as? HTTPURLResponse else {
            throw PlexAPIError.invalidResponse("home users")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexAPIError.httpError(status: http.statusCode, body: data)
        }
        return PlexHomeUsersXMLParser.parse(data)
    }
}

/// Lenient extractor for `<User id=… title=… guest=… homeAdmin=… email=… username=…/>`
/// elements inside the home-users XML envelope.
final class PlexHomeUsersXMLParser: NSObject, XMLParserDelegate {
    static func parse(_ data: Data) -> [PlexHomeUser] {
        let delegate = PlexHomeUsersXMLParser()
        let xml = XMLParser(data: data)
        xml.delegate = delegate
        _ = xml.parse()
        return delegate.users
    }

    private var users: [PlexHomeUser] = []

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String]) {
        guard elementName.lowercased().hasSuffix("user") else { return }
        func bool(_ key: String) -> Bool {
            guard let raw = attributeDict[key] else { return false }
            return raw == "1" || raw.lowercased() == "true" || raw.lowercased() == "yes"
        }
        users.append(PlexHomeUser(
            id: attributeDict["id"] ?? UUID().uuidString,
            title: attributeDict["title"] ?? attributeDict["username"] ?? "User",
            guest: bool("guest"),
            homeAdmin: bool("homeAdmin") || bool("admin"),
            email: attributeDict["email"],
            username: attributeDict["username"],
            hasPassword: bool("hasPassword") || bool("protected"),
            restricted: bool("restricted"),
            thumb: attributeDict["thumb"]
        ))
    }
}