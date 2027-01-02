import Foundation

/// Per-server access-token vault (Phase 6 PLAN §7 Step 5 / §3 "Offline launch").
///
/// Each server's `accessToken` (from `clients.plex.tv/api/v2/resources`) is
/// stored in the Keychain under account `serverToken.<serverID>`, reusing
/// `PlexAuth`'s keychain helpers and service. Tokens stay in the Keychain and
/// in memory only — never in UserDefaults, the session cache JSON, URLs, or
/// logs (PLAN §7.2). The read/write/delete operations are injectable closures
/// so tests run against an in-memory backend; the production backend is
/// `keychainBacked`.
public struct ServerTokenVault: Sendable {
    /// Keychain account naming scheme; isolates every server's token.
    public static let accountPrefix = "serverToken."

    private let read: @Sendable (String) throws -> Data?
    private let write: @Sendable (String, Data) throws -> Void
    private let delete: @Sendable (String) throws -> Void
    private let listAccounts: @Sendable () throws -> [String]

    public init(read: @escaping @Sendable (String) throws -> Data?,
                write: @escaping @Sendable (String, Data) throws -> Void,
                delete: @escaping @Sendable (String) throws -> Void,
                listAccounts: @escaping @Sendable () throws -> [String] = { [] }) {
        self.read = read
        self.write = write
        self.delete = delete
        self.listAccounts = listAccounts
    }

    /// The production vault over the app's Keychain service (same one
    /// `PlexAuth` uses for the device identity and account JWT).
    public static var keychainBacked: ServerTokenVault {
        ServerTokenVault(
            read: { account in try PlexAuth.keychainCopy(account: account) },
            write: { account, data in try PlexAuth.keychainSet(account: account, data: data) },
            delete: { account in try PlexAuth.keychainDelete(account: account) },
            listAccounts: { try PlexAuth.keychainAccountNames() })
    }

    /// The Keychain account name for one server.
    public func accountName(forServer serverID: String) -> String {
        Self.accountPrefix + serverID
    }

    /// The stored token for `serverID`, or `nil` when none is stored.
    public func token(forServer serverID: String) throws -> String? {
        guard let data = try read(accountName(forServer: serverID)) else { return nil }
        let value = String(data: data, encoding: .utf8)
        return (value?.isEmpty == false) ? value : nil
    }

    /// Stores `token` for `serverID`. An empty token removes the entry (there
    /// is no such thing as a stored empty token).
    public func setToken(_ token: String, forServer serverID: String) throws {
        guard !token.isEmpty else {
            try delete(accountName(forServer: serverID))
            return
        }
        try write(accountName(forServer: serverID), Data(token.utf8))
    }

    /// Removes the stored token for `serverID` (sign-out wipe).
    public func removeToken(forServer serverID: String) throws {
        try delete(accountName(forServer: serverID))
    }

    /// Removes every per-server token in the vault (sign-out wipe across all
    /// Plex Home profiles). Only accounts under `serverToken.` are touched.
    /// A failed delete does not prevent attempts on the remaining entries; the
    /// first error is rethrown after the best-effort wipe so callers cannot
    /// mistake an incomplete wipe for success.
    public func removeAllTokens() throws {
        var firstError: Error?
        for account in try listAccounts() where account.hasPrefix(Self.accountPrefix) {
            do {
                try delete(account)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }
}
