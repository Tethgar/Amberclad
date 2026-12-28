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
}