import Foundation

/// Offline session cache (Phase 6 PLAN §7 Step 5 / §3 "Offline launch").
///
/// A small, **token-free** snapshot of the signed-in state — account summary,
/// discovered servers with their connections, home users, library sections,
/// the active server id, the last working base URL and a save timestamp — so
/// `AppState.restoreSession()` can reach `.ready` with a provisional base URL
/// when the network is down. Per-server access tokens live in the Keychain
/// (`ServerTokenVault`), never here: the cache DTOs below simply have no token
/// field, so a token cannot leak into the JSON by accident.
///
/// `SessionCacheStore` writes atomically to a caller-supplied URL (the app
/// container) and returns `nil` for a missing or corrupt file — the offline
/// launch then falls back to today's sign-in behaviour.

// MARK: - Cache DTOs (Codable, token-free by construction)

/// One server connection candidate, mirrored from `PlexConnection`.
public struct CachedConnection: Codable, Sendable, Hashable {
    public var address: String
    public var port: Int?
    public var protocolField: String
    public var uri: String
    public var local: Bool

    public init(address: String, port: Int?, protocolField: String, uri: String, local: Bool) {
        self.address = address
        self.port = port
        self.protocolField = protocolField
        self.uri = uri
        self.local = local
    }
}

/// Account summary (no credentials — just who is signed in).
public struct CachedAccount: Codable, Sendable, Hashable {
    public var id: String
    public var title: String?
    public var friendlyName: String?
    public var email: String?
    public var home: Bool?
    public var homeAdmin: Bool?
    public var guest: Bool?
    public var plexPass: Bool?
    public var thumb: String?

    public init(id: String, title: String?, friendlyName: String?, email: String?,
                home: Bool?, homeAdmin: Bool?, guest: Bool?, plexPass: Bool?,
                thumb: String? = nil) {
        self.id = id
        self.title = title
        self.friendlyName = friendlyName
        self.email = email
        self.home = home
        self.homeAdmin = homeAdmin
        self.guest = guest
        self.plexPass = plexPass
        self.thumb = thumb
    }
}

/// A discovered server **without** its access token (the vault owns tokens).
public struct CachedServer: Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var provides: String
    public var owned: Bool
    public var presence: Bool
    public var publicAddress: String?
    public var connections: [CachedConnection]

    public init(id: String, name: String, provides: String, owned: Bool, presence: Bool,
                publicAddress: String?, connections: [CachedConnection]) {
        self.id = id
        self.name = name
        self.provides = provides
        self.owned = owned
        self.presence = presence
        self.publicAddress = publicAddress
        self.connections = connections
    }
}

/// A Plex Home profile (XML-sourced live; plain data here).
public struct CachedHomeUser: Codable, Sendable, Hashable {
    public var id: String
    public var title: String
    public var guest: Bool
    public var homeAdmin: Bool
    public var email: String?
    public var username: String?
    public var hasPassword: Bool?
    public var restricted: Bool?
    public var thumb: String?

    public init(id: String, title: String, guest: Bool, homeAdmin: Bool,
                email: String?, username: String?,
                hasPassword: Bool? = nil, restricted: Bool? = nil,
                thumb: String? = nil) {
        self.id = id
        self.title = title
        self.guest = guest
        self.homeAdmin = homeAdmin
        self.email = email
        self.username = username
        self.hasPassword = hasPassword
        self.restricted = restricted
        self.thumb = thumb
    }
}

/// A library section (offline Library renders from these + download snapshots).
public struct CachedSection: Codable, Sendable, Hashable {
    public var key: String
    public var title: String?
    public var type: String?
    public var uuid: String?
    public var scanning: Bool?
    public var agent: String?

    public init(key: String, title: String?, type: String?, uuid: String?,
                scanning: Bool?, agent: String?) {
        self.key = key
        self.title = title
        self.type = type
        self.uuid = uuid
        self.scanning = scanning
        self.agent = agent
    }
}

/// The whole cached session. `lastBaseURL` is a plain string (a corrupt URL
/// must not fail the decode of the entire cache).
public struct CachedSession: Codable, Sendable, Hashable {
    public var account: CachedAccount?
    public var servers: [CachedServer]
    public var homeUsers: [CachedHomeUser]
    public var sections: [CachedSection]
    public var activeServerID: String?
    public var lastBaseURL: String?
    public var savedAt: Date

    public init(account: CachedAccount?, servers: [CachedServer], homeUsers: [CachedHomeUser],
                sections: [CachedSection], activeServerID: String?, lastBaseURL: String?,
                savedAt: Date) {
        self.account = account
        self.servers = servers
        self.homeUsers = homeUsers
        self.sections = sections
        self.activeServerID = activeServerID
        self.lastBaseURL = lastBaseURL
        self.savedAt = savedAt
    }
}

// MARK: - Conversion to the live models (tokens attached by the caller)

extension CachedConnection {
    public func toConnection() -> PlexConnection {
        PlexConnection(address: address, port: port, protocolField: protocolField,
                       uri: uri, local: local)
    }
}

extension CachedAccount {
    public func toAccount() -> PlexAccount {
        PlexAccount(id: id, title: title, friendlyName: friendlyName, email: email,
                    home: home, homeAdmin: homeAdmin, guest: guest, plexPass: plexPass,
                    thumb: thumb)
    }
}

extension CachedServer {
    /// Rebuilds a `PlexServer` for offline launch. The caller supplies the
    /// access token from `ServerTokenVault`; without one the server exists but
    /// cannot authenticate (requests fail as transport/auth, never silently).
    public func toServer(accessToken: String?) -> PlexServer {
        PlexServer(id: id, name: name, provides: provides, owned: owned, presence: presence,
                   accessToken: accessToken, publicAddress: publicAddress,
                   connections: connections.map { $0.toConnection() })
    }
}

extension CachedHomeUser {
    public func toHomeUser() -> PlexHomeUser {
        PlexHomeUser(id: id, title: title, guest: guest, homeAdmin: homeAdmin,
                     email: email, username: username,
                     hasPassword: hasPassword ?? false, restricted: restricted ?? false,
                     thumb: thumb)
    }
}

extension CachedSection {
    public func toSection() -> PlexSection {
        PlexSection(key: key, title: title, type: type, uuid: uuid,
                    scanning: scanning, agent: agent)
    }
}

// MARK: - Conversion from the live models (cache write path)

extension PlexAccount {
    public func toCachedAccount() -> CachedAccount {
        CachedAccount(id: id, title: title, friendlyName: friendlyName, email: email,
                      home: home, homeAdmin: homeAdmin, guest: guest, plexPass: plexPass,
                      thumb: thumb)
    }
}

extension PlexConnection {
    public func toCachedConnection() -> CachedConnection {
        CachedConnection(address: address, port: port, protocolField: protocolField,
                         uri: uri, local: local)
    }
}

extension PlexServer {
    /// Snapshot for the cache — the access token is deliberately **not**
    /// carried (the `ServerTokenVault` owns tokens; the cache JSON has no
    /// token field, so none can leak).
    public func toCachedServer() -> CachedServer {
        CachedServer(id: id, name: name, provides: provides, owned: owned, presence: presence,
                     publicAddress: publicAddress,
                     connections: connections.map { $0.toCachedConnection() })
    }
}

extension PlexHomeUser {
    public func toCachedHomeUser() -> CachedHomeUser {
        CachedHomeUser(id: id, title: title, guest: guest, homeAdmin: homeAdmin,
                       email: email, username: username,
                       hasPassword: hasPassword, restricted: restricted, thumb: thumb)
    }
}

extension PlexSection {
    public func toCachedSection() -> CachedSection {
        CachedSection(key: key, title: title, type: type, uuid: uuid,
                      scanning: scanning, agent: agent)
    }
}

// MARK: - Store

/// Atomic JSON persistence for `CachedSession` at a caller-supplied URL.
///
/// `save` creates missing parent directories and writes atomically (a crash
/// mid-write leaves the previous session intact). `load` returns `nil` for a
/// missing or corrupt file — never throws at the caller.
public struct SessionCacheStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func save(_ session: CachedSession) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(session)
        try data.write(to: url, options: .atomic)
    }

    /// The cached session, or `nil` when the file is missing/unreadable/corrupt.
    public func load() -> CachedSession? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedSession.self, from: data)
    }

    /// Best-effort removal (sign-out wipe); a missing file is not an error.
    public func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
