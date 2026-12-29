import Foundation

/// Pure Home shelf policy for hubs returned by Plex:
/// - shelf order after the app-rendered Continue Watching row (user decision
///   2026-12-28): Recently Added in TV Shows, Recently Added in Movies, the
///   seasonal Santa's Nice List shelf, Popular in Your Libraries;
/// - series-card dedupe for the Recently Added in TV Shows hub, which Plex
///   fills with episodes/seasons of the same series.
public enum PlexHomeShelfPolicy {
    /// Rank for a home hub; callers sort stably so rank 4 keeps server order.
    public static func homeHubRank(_ hub: PlexHubItem) -> Int {
        let identifier = hub.hubIdentifier ?? ""
        let title = hub.title ?? ""
        if identifier.hasPrefix("tv.recentlyadded") { return 0 }
        if identifier.hasPrefix("movie.recentlyadded") { return 1 }
        if identifier.hasPrefix("movie.curated")
            || identifier.localizedCaseInsensitiveContains("seasonal")
            || title.localizedCaseInsensitiveContains("Santa")
            || title.localizedCaseInsensitiveContains("Seasonal") {
            return 2
        }
        if identifier.hasPrefix("home.popular") { return 3 }
        return 4
    }

    /// One card per series for the Recently Added in TV Shows hub, keeping
    /// the first (newest) item seen for each series.
    public static func seriesDeduped(_ items: [PlexMetadata]) -> [PlexMetadata] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.seriesCardItem.ratingKey).inserted }
    }
}
