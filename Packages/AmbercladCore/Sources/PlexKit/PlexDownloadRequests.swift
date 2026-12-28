import Foundation

/// Original-part download request construction (Phase 6 Downloads).
///
/// Downloads reuse the playback part-URL resolution verbatim: the part key
/// resolves against the server base (absolute keys pass through untouched),
/// identity headers + `X-Plex-Token` + `Accept: */*` ride in headers only,
/// and the bearer never enters the URL. Resume adds `Range: bytes=<start>-`;
/// `If-Range: <etag>` makes a changed entity restart instead of appending
/// stale bytes. The engine re-resolves the part key by `ratingKey` before
/// every start/resume, so `ifRange` always comes from current metadata.
public enum PlexDownloadRequestBuilder {
    /// Builds the (url, headers) pair for one original-part download.
    ///
    /// - Parameter rangeStart: resume offset in bytes; a `Range` header is
    ///   emitted only when this is greater than zero.
    /// - Parameter ifRange: the current entity ETag for `If-Range`; nil or
    ///   empty omits the header.
    ///
    /// The returned headers dictionary carries the bearer token: hand it
    /// straight to `URLRequest` and never log, persist, or describe it.
    public static func partRequest(client: PlexServerClient, partKey: String,
                                   rangeStart: Int = 0, ifRange: String? = nil) -> (url: URL, headers: [String: String]) {
        let source = client.playbackRequest(forPartKey: partKey)
        var headers = source.forTransport()
        if rangeStart > 0 {
            headers["Range"] = "bytes=\(rangeStart)-"
        }
        if let ifRange, !ifRange.isEmpty {
            headers["If-Range"] = ifRange
        }
        return (source.url, headers)
    }
}
