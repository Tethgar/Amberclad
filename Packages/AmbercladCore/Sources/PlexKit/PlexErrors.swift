import Foundation

public enum PlexAPIError: Error, LocalizedError, Equatable {
    case invalidResponse(String)
    case http(status: Int, snippet: String)
    /// 401/498 from plex.tv or a server: the bearer token is expired or was
    /// revoked. The UI must fall back to re-authentication.
    case tokenExpired
    case decoding(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse(let detail):
            return "Invalid response from Plex: \(detail)"
        case .http(let status, let snippet):
            return "Plex returned HTTP \(status)\(snippet.isEmpty ? "" : ": \(snippet)")"
        case .tokenExpired:
            return "Your Plex session expired. Please sign in again."
        case .decoding(let detail):
            return "Could not read the Plex response: \(detail)"
        case .transport(let detail):
            return "Network error reaching Plex: \(detail)"
        }
    }

    /// Maps an HTTP status + body to an error, redacting anything that looks
    /// like a token from the snippet (PLAN.md §3.2 logging rules).
    public static func httpError(status: Int, body: Data) -> PlexAPIError {
        if status == 401 || status == 498 { return .tokenExpired }
        var snippet = String(data: body.prefix(400), encoding: .utf8) ?? "<non-UTF8>"
        snippet = PlexRedactor.redact(snippet)
        return .http(status: status, snippet: snippet)
    }
}

/// Plex Home switching failures that the UI handles differently from generic
/// Plex errors: a PIN prompt, the active account token being rejected, or a
/// profile with no shared servers.
public enum PlexHomeSwitchError: Error, LocalizedError, Equatable {
    /// A protected profile needs a PIN (plex.tv error 1041 with no PIN sent).
    case pinRequired
    /// The supplied PIN was rejected (plex.tv error 1041 with a PIN sent).
    case pinRejected
    case tokenRejected
    /// The switched managed profile's own token was rejected while listing
    /// its servers; the admin session is still valid.
    case profileTokenRejected
    case noServers
    case inProgress

    public var errorDescription: String? {
        switch self {
        case .pinRequired:
            return "This profile needs a PIN."
        case .pinRejected:
            return "That PIN is not correct."
        case .tokenRejected:
            return "Your Plex session was rejected. Sign in again."
        case .profileTokenRejected:
            return "Plex could not start a session for this profile. Try again."
        case .noServers:
            return "This profile can't see any Plex Media Servers."
        case .inProgress:
            return "A profile switch is already in progress."
        }
    }
}

public enum PlexRedactor {
    private static let tokenPatterns: [NSRegularExpression] = {
        let patterns = [
            // query/header forms: X-Plex-Token=abc, token=abc, pin=1234
            #"(?i)(X-Plex-Token|authenticationToken|authToken|token|deviceJWT|pin)=([^&\s"' ]+)"#,
            // JSON forms: "token":"abc", "X-Plex-Token":"abc",
            // "authenticationToken":"abc"
            #"(?i)"(X-Plex-Token|authenticationToken|authToken|token|deviceJWT|pin)"\s*:\s*"[^"]+""#,
            // XML attribute forms: authenticationToken="abc", X-Plex-Token="abc"
            #"(?i)(X-Plex-Token|authenticationToken|authToken|token)="([^"]+)""#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    public static func redact(_ text: String) -> String {
        var result = text
        for pattern in tokenPatterns {
            result = pattern.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "$1=<redacted>"
            )
        }
        return result
    }
}
