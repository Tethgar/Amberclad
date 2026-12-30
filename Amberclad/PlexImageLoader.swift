import Foundation
import ImageIO
import UniformTypeIdentifiers
import PlexKit

/// In-memory, token-authenticated artwork loader (PLAN.md §3.3 image pipeline).
///
/// Plex artwork paths are relative; the token is sent as an `X-Plex-Token`
/// **header** on an ephemeral session, so tokens never appear in URLs that a
/// shared `URLCache` would persist to disk. Successful responses are cached
/// in memory for the process lifetime.
///
/// 2026-12-30 perf option 1: the cache is byte-budgeted (downsampled,
/// cell-sized artwork instead of full-resolution originals), and every fetch
/// with a pixel budget downsamples through ImageIO off the actor's executor,
/// so grid cells never download or decode 1–2 MB posters.
actor PlexImageLoader {
    static let shared = PlexImageLoader()

    /// Byte budget for cached artwork. A downsampled poster runs ~40–150 KB
    /// (vs. 0.3–2 MB full-resolution), so 64 MB holds several hundred cards
    /// with headroom for remote watchlist art and avatars; NSCache evicts by
    /// cost under pressure.
    private static let cacheCostLimit = 64 * 1024 * 1024

    private var cache = NSCache<NSString, NSData>()
    private let session: URLSession

    init(session: URLSession = PlexURLSession.ephemeral) {
        cache.totalCostLimit = Self.cacheCostLimit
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
        // Server-side resize when width/height ride the query; the local
        // downsample is the safety net for sources that ignore the params.
        let processed = await Self.downsampleIfNeeded(data, maxPixel: max(width ?? 0, height ?? 0))
        cache.setObject(processed as NSData, forKey: cacheKey, cost: processed.count)
        return processed
    }

    /// Fetches absolute provider artwork URLs (e.g. Plex Discover watchlist
    /// posters on `metadata-static.plex.tv`, `image.tmdb.org`,
    /// `m.media-amazon.com`). Provider artwork is public, so these requests
    /// NEVER carry the account token — verifier finding M1. Only HTTPS URLs
    /// are accepted. Remote providers share no size-query contract, so
    /// `maxPixel` is enforced by local downsampling only (URL untouched).
    func remoteArtworkData(url: URL, maxPixel: Int? = nil) async -> Data? {
        guard PlexArtworkPolicy.isAllowedRemoteURL(url) else { return nil }
        let cacheKey = "remote|\(url.absoluteString)|\(maxPixel ?? 0)" as NSString
        if let cached = cache.object(forKey: cacheKey) {
            return cached as Data
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else { return nil }
        let processed = await Self.downsampleIfNeeded(data, maxPixel: maxPixel ?? 0)
        cache.setObject(processed as NSData, forKey: cacheKey, cost: processed.count)
        return processed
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
        cache.setObject(result.1 as NSData, forKey: cacheKey, cost: result.1.count)
        return result.1
    }

    // MARK: - Downsampling (perf option 1, 2026-12-30)

    /// ImageIO thumbnail generation off the actor's executor (PlexBar
    /// pattern): `CGImageSourceCreateThumbnailAtIndex` decodes only a
    /// downsampled proxy instead of a full-resolution bitmap. `maxPixel <= 0`
    /// returns the input untouched; a failed downsample falls back to the
    /// original bytes.
    private static func downsampleIfNeeded(_ data: Data, maxPixel: Int) async -> Data {
        guard maxPixel > 0 else { return data }
        return await Task.detached(priority: .userInitiated, operation: {
            Self.thumbnail(data, maxPixel: maxPixel) ?? data
        }).value
    }

    private nonisolated static func thumbnail(_ data: Data, maxPixel: Int) -> Data? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return nil }
        guard let output = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(output,
                                                                 UTType.jpeg.identifier as CFString,
                                                                 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail,
                                   [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let length = CFDataGetLength(output)
        guard length > 0, let bytes = CFDataGetBytePtr(output) else { return nil }
        return Data(bytes: bytes, count: length)
    }
}