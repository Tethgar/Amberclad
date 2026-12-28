import AppKit
import Foundation
import MediaPlayer
import PlexKit
import PlaybackKit

/// Builds the Now Playing identity dictionary handed to `AetherEngine.setNowPlayingInfo`
/// (title, show/episode line, duration, video media type, and decoded artwork).
@MainActor
enum NowPlayingMetadata {
    static func make(item: PlexMetadata, artworkData: Data?, durationSeconds: Double) -> [String: Any] {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = item.title ?? "Untitled"
        if let artist = artistLine(item) {
            info[MPMediaItemPropertyArtist] = artist
        }
        info[MPMediaItemPropertyAlbumTitle] = "Amberclad"
        if durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        }
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
        info[MPNowPlayingInfoPropertyIsLiveStream] = false
        if let artworkData, let artwork = Self.artwork(from: artworkData) {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        return info
    }

    /// Builds `MPMediaItemArtwork` outside main-actor isolation.
    ///
    /// MediaPlayer invokes the request handler on its own internal queue
    /// (`*\/accessQueue`), so the handler must NOT inherit `@MainActor`
    /// isolation — a main-actor-isolated closure traps
    /// (`dispatch_assert_queue_fail`) when the runtime checks the current
    /// executor off the main actor. Being declared `nonisolated` keeps the
    /// handler isolation-free, and it captures only the Sendable `Data`
    /// (decoding `NSImage` inline is safe off the main thread).
    nonisolated private static func artwork(from data: Data) -> MPMediaItemArtwork? {
        guard let probe = decodedImage(from: data) else { return nil }
        let size = probe.size.width > 0 ? probe.size : NSSize(width: 512, height: 512)
        return MPMediaItemArtwork(boundsSize: size) { _ in
            decodedImage(from: data) ?? NSImage()
        }
    }

    /// Decodes artwork bytes. Must stay `nonisolated` and thread-safe: this
    /// runs on MediaPlayer's internal queue when the Now Playing artwork is
    /// rendered (the DEBUG gate probes it off-main as a regression guard).
    nonisolated static func decodedImage(from data: Data) -> NSImage? {
        NSImage(data: data)
    }

    static func artistLine(_ item: PlexMetadata) -> String? {
        if item.type == "episode" {
            var parts: [String] = []
            if let show = item.grandparentTitle { parts.append(show) }
            if let code = item.episodeCode { parts.append(code) }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        if let year = item.year { return String(year) }
        return nil
    }
}
