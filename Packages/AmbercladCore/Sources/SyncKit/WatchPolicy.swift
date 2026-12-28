import Foundation
import PlexKit
import PlaybackKit

/// Server watch-state completion policy derived from `GET /:/prefs`
/// (defaults match PMS: threshold 90 %, behaviour 3, On Deck 16 days).
public struct WatchPolicy: Sendable, Equatable, Codable {
    /// `LibraryVideoPlayedThreshold` as a percentage (clamped 1...100).
    public var thresholdPercent: Int
    /// `LibraryVideoPlayedAtBehaviour` (3 on the test server).
    public var playedAtBehaviour: Int

    public init(thresholdPercent: Int = 90, playedAtBehaviour: Int = 3) {
        self.thresholdPercent = min(100, max(1, thresholdPercent))
        self.playedAtBehaviour = playedAtBehaviour
    }

    public init(prefs: PlexServerPrefs) {
        self.init(thresholdPercent: prefs.playedThresholdPercent,
                  playedAtBehaviour: prefs.playedAtBehaviour)
    }

    public var thresholdFraction: Double { Double(thresholdPercent) / 100.0 }

    /// Whether a timeline report at `timeMs` is past the watched threshold.
    ///
    /// Live-verified on PMS 1.43.6: a `playing` report past the 95 % threshold
    /// on an established session acks `complete` and increments `viewCount`
    /// once. Credits-based completion is included when the server's behaviour
    /// selects it (2 or 3) and a credits marker is supplied; the threshold
    /// check remains the floor so a missing marker never blocks completion.
    public func isPastThreshold(timeMs: Int, durationMs: Int, markers: [PlaybackMarker] = []) -> Bool {
        guard durationMs > 0, timeMs > 0 else { return false }
        if timeMs * 100 >= durationMs * thresholdPercent { return true }
        if playedAtBehaviour == 2 || playedAtBehaviour == 3 {
            if let credits = markers.first(where: { $0.kind == .credits }), credits.startMs > 0,
               timeMs >= credits.startMs {
                return true
            }
        }
        return false
    }

    /// Completion rule used by the tracker for end-of-item.
    public func isPastThreshold(timeMs: Int, durationMs: Int) -> Bool {
        isPastThreshold(timeMs: timeMs, durationMs: durationMs, markers: [])
    }
}
