import Foundation

/// Pure watchlist helpers shared by the app and tests: server matching,
/// sort orders matching Plex's Watchlist menu, and remote-artwork URL policy.
public enum PlexWatchlistAvailability: Hashable, Sendable {
    case onServer(ratingKey: String)
    case notOnServer
    case unknown
}

public enum PlexWatchlistSort: String, CaseIterable, Identifiable, Sendable {
    case addedAt
    case title
    case releaseDate
    case audienceRating
    case criticRating
    case availableAt

    public var id: String { rawValue }

    /// Plex Watchlist menu labels (reference screenshots 2026-12-29).
    public var label: String {
        switch self {
        case .addedAt: return "Added At"
        case .title: return "Title"
        case .releaseDate: return "Release Date"
        case .audienceRating: return "Audience Rating"
        case .criticRating: return "Critic Rating"
        case .availableAt: return "Available At"
        }
    }

    /// First direction when a sort field is chosen: titles A→Z; dates and
    /// ratings newest/highest first.
    public var defaultAscending: Bool { self == .title }

    /// Client-side sort over the fully loaded provider list. The provider's
    /// input order is watchlisted-at descending, so `.addedAt` used descending
    /// preserves that list order. Missing dates/ratings always sort last.
    public static func sorted(_ items: [PlexMetadata], by sort: PlexWatchlistSort,
                              ascending: Bool) -> [PlexMetadata] {
        let indexed = Array(items.enumerated())
        return indexed.sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element
            switch sort {
            case .addedAt:
                if lhs.offset != rhs.offset {
                    return ascending ? lhs.offset > rhs.offset : lhs.offset < rhs.offset
                }
            case .title:
                let order = compareTitles(left.title ?? "", right.title ?? "")
                if order != .orderedSame {
                    return ascending ? order == .orderedAscending : order == .orderedDescending
                }
            case .releaseDate:
                if let order = compareOptional(left.originallyAvailableAt,
                                               right.originallyAvailableAt,
                                               ascending: ascending),
                   order != .orderedSame {
                    return order == .orderedAscending
                }
            case .audienceRating:
                if let order = compareOptional(left.audienceRating, right.audienceRating,
                                               ascending: ascending),
                   order != .orderedSame {
                    return order == .orderedAscending
                }
            case .criticRating:
                if let order = compareOptional(left.rating, right.rating,
                                               ascending: ascending),
                   order != .orderedSame {
                    return order == .orderedAscending
                }
            case .availableAt:
                if let order = compareOptional(left.addedAt, right.addedAt,
                                               ascending: ascending),
                   order != .orderedSame {
                    return order == .orderedAscending
                }
            }
            // Deterministic tie-break: title A→Z, then provider order.
            let titleOrder = compareTitles(left.title ?? "", right.title ?? "")
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func compareTitles(_ left: String, _ right: String) -> ComparisonResult {
        left.localizedCaseInsensitiveCompare(right)
    }

    /// Nil values sort after present values regardless of direction.
    private static func compareOptional<T: Comparable>(_ left: T?, _ right: T?,
                                                       ascending: Bool) -> ComparisonResult? {
        switch (left, right) {
        case let (left?, right?):
            if left == right { return .orderedSame }
            let less = left < right
            return (less == ascending) ? .orderedAscending : .orderedDescending
        case (_?, nil):
            return .orderedAscending
        case (nil, _?):
            return .orderedDescending
        case (nil, nil):
            return .orderedSame
        }
    }
}

extension PlexWatchlistClient {
    /// Resolves an item's active-server match. A fresh GUID index wins; when
    /// the server is unreachable, cached rows resolve only against the same
    /// server they were matched on (otherwise the match is unknown).
    public static func availability(guid: String?,
                                    serverIndex: [String: String]?,
                                    activeServerID: String?,
                                    cachedServerID: String?,
                                    cachedServerRatingKey: String?) -> PlexWatchlistAvailability {
        if let serverIndex {
            if let guid, let ratingKey = serverIndex[guid] {
                return .onServer(ratingKey: ratingKey)
            }
            return .notOnServer
        }
        if let activeServerID, cachedServerID == activeServerID {
            if let cachedServerRatingKey {
                return .onServer(ratingKey: cachedServerRatingKey)
            }
            return .notOnServer
        }
        return .unknown
    }
}

/// Remote artwork policy for provider-hosted images (`metadata-static.plex.tv`,
/// `image.tmdb.org`, `m.media-amazon.com`, …). Only HTTPS URLs are fetched and
/// the image loader NEVER sends a Plex token, cookies, or credentials, so any
/// HTTPS CDN host is deliberately accepted as third-party provider artwork;
/// HTTP is rejected outright.
public enum PlexArtworkPolicy {
    public static func isAllowedRemoteURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }
}
