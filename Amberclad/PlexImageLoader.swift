import Foundation
import PlexKit

/// In-memory, token-authenticated artwork loader (PLAN.md §3.3 image pipeline).
///
/// Plex artwork paths are relative; the token is sent as an `X-Plex-Token`
/// **header** on an ephemeral session, so tokens never appear in URLs that a
/// shared `URLCache` would persist to disk. Successful responses are cached
/// in memory for the process lifetime.
actor PlexImageLoader {
    static let shared = PlexImageLoader()

    private var cache = NSCache<NSString, NSData>()
    private let session: URLSession

    init(session: URLSession = PlexURLSession.ephemeral) {
        cache.countLimit = 400
        self.session = session
    }

    func data(baseURL: URL, path: String, token: String,
              width: Int? = nil, height: Int? = nil) async -> Data? {
        let cacheKey = "\(baseURL.absoluteString)|\(path)|\(width ?? 0)x\(height ?? 0)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached as Data
        }

        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        components.path = path
        var query: [URLQueryItem] = []
        if let width { query.append(URLQueryItem(name: "width", value: "\(width)")) }
        if let height { query.append(URLQueryItem(name: "height", value: "\(height)")) }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return nil
        }
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        cache.setObject(data as NSData, forKey: cacheKey)
        return data
    }

    /// Fetches absolute provider artwork URLs (e.g. Plex Discover watchlist
    /// posters on `metadata-static.plex.tv`, `image.tmdb.org`,
    /// `m.media-amazon.com`). Provider artwork is public, so these requests
    /// NEVER carry the account token — verifier finding M1. Only HTTPS URLs
    /// are accepted.
    func remoteArtworkData(url: URL) async -> Data? {
        guard PlexArtworkPolicy.isAllowedRemoteURL(url) else { return nil }
        let cacheKey = "remote|" + url.absoluteString as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached as Data
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        cache.setObject(data as NSData, forKey: cacheKey)
        return data
    }

    /// Memory-cache lookup for an avatar URL (no network/Keychain read).
    func cachedAvatarData(url: URL) -> Data? {
        cache.object(forKey: "avatar|\(url.absoluteString)" as NSString) as? Data
    }

    /// Fetches an absolute plex.tv profile-avatar URL. The URL's `c=` query
    /// value changes when the picture changes, so the cache key naturally
    /// picks up new artwork. Token (when supplied) rides in the header only;
    /// public avatars fall back to an unauthenticated retry.
    func avatarData(url: URL, token: String?) async -> Data? {
        let cacheKey = "avatar|\(url.absoluteString)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached as Data
        }
        func fetch(withToken: Bool) async -> (Int, Data)? {
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            if withToken, let token, !token.isEmpty {
                request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
            }
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else { return nil }
            return (http.statusCode, data)
        }
        guard var result = await fetch(withToken: true) else { return nil }
        if (result.0 == 401 || result.0 == 403), token?.isEmpty == false {
            if let retry = await fetch(withToken: false) { result = retry }
        }
        guard (200..<300).contains(result.0), !result.1.isEmpty else { return nil }
        cache.setObject(result.1 as NSData, forKey: cacheKey)
        return result.1
    }
}