import Foundation

/// Plex client identity + header construction (PLAN.md §4.4).
///
/// The client identifier is a stable per-install UUID (UserDefaults); the
/// Ed25519 device key and account token live in the Keychain (see `PlexAuth`).
public struct PlexIdentity: Sendable, Hashable {
    public var clientIdentifier: String
    public var productName: String
    public var productVersion: String
    public var platform: String
    public var platformVersion: String
    public var deviceName: String
    public var deviceVendor: String

    public static func current(clientIdentifier: String, productVersion: String) -> PlexIdentity {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return PlexIdentity(
            clientIdentifier: clientIdentifier,
            productName: "Amberclad",
            productVersion: productVersion,
            platform: "Mac",
            platformVersion: "\(os.majorVersion).\(os.minorVersion)",
            deviceName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            deviceVendor: "Apple"
        )
    }

    /// Identity headers for every Plex request. `token` is the active
    /// bearer: the account JWT for plex.tv calls, the per-server access token
    /// (or a Home-user account token after a switch) for server calls.
    public func headers(acceptJSON: Bool = true, token: String? = nil) -> [String: String] {
        var result: [String: String] = [
            "X-Plex-Client-Identifier": clientIdentifier,
            "X-Plex-Product": productName,
            "X-Plex-Version": productVersion,
            "X-Plex-Platform": platform,
            "X-Plex-Platform-Version": platformVersion,
            "X-Plex-Device": "Mac",
            "X-Plex-Device-Name": deviceName,
            "X-Plex-Device-Vendor": deviceVendor,
            "X-Plex-Language": "en",
        ]
        if acceptJSON { result["Accept"] = "application/json" }
        if let token, !token.isEmpty { result["X-Plex-Token"] = token }
        return result
    }
}

public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
