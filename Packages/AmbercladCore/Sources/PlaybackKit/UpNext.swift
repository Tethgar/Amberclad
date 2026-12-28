import Foundation
import PlexKit

/// One "Up Next" suggestion for the player rail and the credits pill. This is
/// a suggestion, not a server play queue.
public struct UpNextItem: Sendable, Equatable, Hashable {
    public var ratingKey: String
    public var episodeTitle: String
    public var showTitle: String?
    public var episodeCode: String?
    public var thumbPath: String?
    public var durationMs: Int?
    public var showRatingKey: String?

    public init(ratingKey: String,
                episodeTitle: String,
                showTitle: String? = nil,
                episodeCode: String? = nil,
                thumbPath: String? = nil,
                durationMs: Int? = nil,
                showRatingKey: String? = nil) {
        self.ratingKey = ratingKey
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.episodeCode = episodeCode
        self.thumbPath = thumbPath
        self.durationMs = durationMs
        self.showRatingKey = showRatingKey
    }
}

/// Pure Up Next selection over Plex children/On Deck metadata.
public enum UpNextSelector {
    /// Selects the episode that follows `episode`.
    ///
    /// - Non-episodes (movies, shows, …) and episodes without an `index`
    ///   return `nil`.
    /// - `seasonChildren` are the children of the current episode's parent
    ///   season: the next episode is the lowest `index` greater than the
    ///   current one. Entries from other seasons, other types, entries with
    ///   no season number when the current season is known, and the episode
    ///   itself are ignored.
    /// - If none remains, `nextSeasonChildren` (the following season's
    ///   children, including for specials season 0 → first regular season)
    ///   supplies the first episode, ordered by season then episode index.
    ///   Candidates must be at or after the current season: a regular season
    ///   never picks a special (season 0) or an earlier season, and a same-
    ///   season entry must still come after the current episode's index.
    /// - Returns `nil` for the last episode of the last available season.
    public static func nextEpisode(after episode: PlexMetadata,
                                   seasonChildren: [PlexMetadata],
                                   nextSeasonChildren: [PlexMetadata]) -> UpNextItem? {
        guard episode.type == "episode", let currentIndex = episode.index else { return nil }
        let currentSeason = episode.parentIndex

        let sameSeason = seasonChildren.filter { candidate in
            guard candidate.type == "episode", candidate.index != nil,
                  candidate.ratingKey != episode.ratingKey else { return false }
            if let currentSeason {
                // A candidate without a season cannot be proven to belong to
                // the current season, so it is rejected.
                guard candidate.parentIndex == currentSeason else { return false }
            }
            return true
        }
        if let next = sameSeason
            .filter({ $0.index! > currentIndex })
            .min(by: { lhs, rhs in
                if lhs.index! != rhs.index! { return lhs.index! < rhs.index! }
                return lhs.ratingKey < rhs.ratingKey
            }) {
            return item(from: next, fallback: episode)
        }

        let following = nextSeasonChildren.filter { candidate in
            guard candidate.type == "episode", candidate.index != nil,
                  candidate.ratingKey != episode.ratingKey else { return false }
            if let currentSeason {
                // Lower bound: never go to an earlier season (this also
                // excludes specials for regular episodes). An entry in the
                // same season must still come after the current episode.
                guard let candidateSeason = candidate.parentIndex,
                      candidateSeason >= currentSeason else { return false }
                if candidateSeason == currentSeason, candidate.index! <= currentIndex {
                    return false
                }
            } else if candidate.parentIndex == 0 {
                // Unknown current season: treat it as regular and skip specials.
                return false
            }
            return true
        }
        guard let first = following.min(by: { lhs, rhs in
            let ls = lhs.parentIndex ?? Int.max
            let rs = rhs.parentIndex ?? Int.max
            if ls != rs { return ls < rs }
            if lhs.index! != rhs.index! { return lhs.index! < rhs.index! }
            return lhs.ratingKey < rhs.ratingKey
        }) else { return nil }
        return item(from: first, fallback: episode)
    }

    /// The season that follows `episode` among a show's `seasons` children:
    /// the lowest season `index` strictly greater than the episode's season.
    /// Specials (season 0) therefore roll to the first regular season, and a
    /// later regular season never picks a special or an earlier season.
    /// Returns nil for non-episodes, missing/invalid season indexes, or when
    /// no later season exists.
    public static func nextSeason(after episode: PlexMetadata,
                                  seasons: [PlexMetadata]) -> PlexMetadata? {
        guard episode.type == "episode" else { return nil }
        let current = episode.parentIndex ?? 0
        return seasons
            .filter { candidate in
                guard candidate.type == "season", let index = candidate.index else { return false }
                return index > current
            }
            .min { lhs, rhs in
                let li = lhs.index ?? Int.max
                let ri = rhs.index ?? Int.max
                if li != ri { return li < ri }
                return lhs.ratingKey < rhs.ratingKey
            }
    }

    /// Fallback suggestion from existing On Deck metadata: the first episode
    /// in `items` belonging to the show identified by `showKey`
    /// (`grandparentRatingKey`), skipping `excludingRatingKey` (normally the
    /// episode currently playing — On Deck's first same-show row is usually
    /// that in-progress episode). Input order (the hub's order) is preserved;
    /// movies and other shows are skipped.
    public static func fallbackFromOnDeck(showKey: String,
                                          items: [PlexMetadata],
                                          excludingRatingKey: String? = nil) -> UpNextItem? {
        guard !showKey.isEmpty else { return nil }
        guard let match = items.first(where: { candidate in
            guard candidate.type == "episode",
                  candidate.grandparentRatingKey == showKey else { return false }
            if let excludingRatingKey, candidate.ratingKey == excludingRatingKey {
                return false
            }
            return true
        }) else { return nil }
        return item(from: match, fallback: match)
    }

    private static func item(from metadata: PlexMetadata, fallback: PlexMetadata) -> UpNextItem {
        UpNextItem(
            ratingKey: metadata.ratingKey,
            episodeTitle: metadata.title ?? "",
            showTitle: metadata.grandparentTitle ?? fallback.grandparentTitle,
            episodeCode: metadata.episodeCode,
            thumbPath: metadata.thumb,
            durationMs: metadata.duration,
            showRatingKey: metadata.grandparentRatingKey ?? fallback.grandparentRatingKey
        )
    }
}
