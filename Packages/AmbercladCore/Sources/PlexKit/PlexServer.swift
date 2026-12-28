import Foundation

/// A discovered Plex Media Server (from `clients.plex.tv/api/v2/resources`),
/// with ranked connection candidates for failover (PLAN.md §3.1 PlexKit).
public struct PlexServer: Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var provides: String
    public var owned: Bool
    public var presence: Bool
    public var accessToken: String?
    public var publicAddress: String?
    public var connections: [PlexConnection]

    public init(id: String, name: String, provides: String, owned: Bool, presence: Bool,
                accessToken: String?, publicAddress: String?, connections: [PlexConnection]) {
        self.id = id
        self.name = name
        self.provides = provides
        self.owned = owned
        self.presence = presence
        self.accessToken = accessToken
        self.publicAddress = publicAddress
        self.connections = connections
    }

    public init(resource: PlexResource) {
        self.init(id: resource.id, name: resource.name, provides: resource.provides,
                  owned: resource.owned, presence: resource.presence,
                  accessToken: resource.accessToken, publicAddress: resource.publicAddress,
                  connections: resource.connections)
    }

    /// Connection candidates in preference order: local plex.direct HTTPS
    /// first (verified working in Phase 0a), then other local HTTPS, then
    /// remote HTTPS, then plain HTTP last. Duplicated URIs are collapsed.
    public var candidateConnections: [PlexConnection] {
        func rank(_ connection: PlexConnection) -> Int {
            var score = 0
            if connection.local { score += 0 } else { score += 4 }
            if connection.isPlexDirect { score += 0 } else { score += 2 }
            if connection.isHTTPS { score += 0 } else { score += 1 }
            return score
        }
        var seen = Set<String>()
        return connections
            .sorted { rank($0) < rank($1) }
            .filter { connection in
                let uri = connection.uri
                guard !uri.isEmpty else { return false }
                return seen.insert(uri).inserted
            }
    }

    /// The base URL to try first; callers fail over through
    /// `candidateConnections` on transport errors.
    public var primaryBaseURL: URL? {
        candidateConnections.compactMap { URL(string: $0.uri) }.first
    }
}