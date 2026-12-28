import Foundation

/// Activity feed models + client surface (Activity increment, 2026-12-27).
///
/// The History tab became a server-activity feed: **Watching now**
/// (`GET /status/sessions`) plus **Recently watched**
/// (`GET /status/sessions/history/all`) across the users of the signed-in
/// account's server. Plex exposes no public friends-activity API (research
/// verdict 2026-12-27: the plex.tv friends endpoint is retired; the official
/// Activity Feed is internal cloud-only), so the feed covers server users —
/// user decision 2026-12-27.
///
/// Wire shapes were **captured live** on PMS 1.43.6.11212 (2026-12-27,
/// `Tools/AmberProbe` `sessions` / `sessions-history`; evidence in
/// `docs/activity/fixtures/`):
///   - sessions rows are full library `Metadata` items plus nested
///     `User{id (String), thumb, title}`, `Player{state, userID (Int),
///     device, platform, product, …}` and `Session{id, bandwidth, location}`
///     — attribution rides in the row.
///   - history rows carry `accountID` (Int: owner rows use the PMS-local id
///     `1`; home-user rows use the user's plex.tv account id), `viewedAt`
///     (Int epoch seconds), `historyKey`, and episode context; the container
///     pages **ascending** (`offset`/`size`/`totalSize`).
///   - the `accountID` query filter is server-honored (observed:
///     totalSize 881 → 483 for one home user).
///   - `/status/accounts` (community-guessed) answered 404 — it does not
///     exist; account→name attribution uses the home-users listing instead
///     (`PlexCloudClient.homeUsers`, Phase 0a-verified).
///
/// Decoding stays tolerant where the wire varies: `accountID`/`userID`/
/// `User.id` accept String **or** Int scalars (normalized to String) and
/// `librarySectionID` accepts String **or** Int (normalized to Int — observed
/// String on session/history rows, Int on library responses). Every other
/// field decodes at its observed wire type (`ratingKey`/`historyKey`/
/// `Session.id` are strict String); missing sub-dictionaries decode to nil.
/// Read-only surface; the bearer rides in `X-Plex-Token` headers only
/// through the shared `PlexServerClient` plumbing — never in a URL.

// MARK: - Tolerant id scalars

/// PMS sends account/user ids as Int on the 1.43.6 captures and as String in
/// other shapes; this normalizes either to String. A type mismatch throws
/// inside `decodeIfPresent`, and `try? … ?? nil` flattens it so the other
/// scalar shape still gets its chance; absent keys yield nil.
fileprivate extension KeyedDecodingContainer {
    func flexibleString(_ key: Key) -> String? {
        if let string = (try? decodeIfPresent(String.self, forKey: key)) ?? nil {
            return string
        }
        if let int = (try? decodeIfPresent(Int.self, forKey: key)) ?? nil {
            return String(int)
        }
        return nil
    }

    /// The inverse of `flexibleString`: session/history rows carry
    /// `librarySectionID` as a String on the 1.43.6 wire while library
    /// responses use Int; normalize either shape to Int.
    func flexibleInt(_ key: Key) -> Int? {
        if let int = (try? decodeIfPresent(Int.self, forKey: key)) ?? nil {
            return int
        }
        if let string = (try? decodeIfPresent(String.self, forKey: key)) ?? nil {
            return Int(string)
        }
        return nil
    }
}

// MARK: - Watching now (live sessions)

/// One `GET /status/sessions` row: library metadata plus who is playing it
/// and where. Row identity is the `Session.id` — two devices can play the
/// same item simultaneously (the core "watching now" case), so `ratingKey`
/// alone would collide in SwiftUI diffing; it is the fallback only when the
/// `Session` dict is absent.
public struct PlexActivitySession: Sendable, Identifiable, Hashable, Decodable {
    public var ratingKey: String
    public var id: String { activitySession?.id ?? ratingKey }
    public var title: String?
    public var type: String?
    public var viewOffset: Int?       // milliseconds into the item
    public var duration: Int?         // milliseconds
    public var grandparentTitle: String?
    public var parentTitle: String?
    public var parentIndex: Int?
    public var index: Int?
    public var thumb: String?
    public var key: String?
    public var librarySectionID: Int?
    public var user: PlexActivityUser?
    public var player: PlexActivityPlayer?
    public var activitySession: PlexActivitySessionInfo?

    enum CodingKeys: String, CodingKey {
        case ratingKey, title, type, viewOffset, duration
        case grandparentTitle, parentTitle, parentIndex, index
        case thumb, key, librarySectionID
        case user = "User"
        case player = "Player"
        case activitySession = "Session"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ratingKey = try container.decode(String.self, forKey: .ratingKey)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        viewOffset = try container.decodeIfPresent(Int.self, forKey: .viewOffset)
        duration = try container.decodeIfPresent(Int.self, forKey: .duration)
        grandparentTitle = try container.decodeIfPresent(String.self, forKey: .grandparentTitle)
        parentTitle = try container.decodeIfPresent(String.self, forKey: .parentTitle)
        parentIndex = try container.decodeIfPresent(Int.self, forKey: .parentIndex)
        index = try container.decodeIfPresent(Int.self, forKey: .index)
        thumb = try container.decodeIfPresent(String.self, forKey: .thumb)
        key = try container.decodeIfPresent(String.self, forKey: .key)
        librarySectionID = container.flexibleInt(.librarySectionID)
        user = try container.decodeIfPresent(PlexActivityUser.self, forKey: .user)
        player = try container.decodeIfPresent(PlexActivityPlayer.self, forKey: .player)
        activitySession = try container.decodeIfPresent(PlexActivitySessionInfo.self, forKey: .activitySession)
    }

    /// "Show · S4 E11" for episodes; nil otherwise (mirrors `PlexMetadata`).
    public var episodeLine: String? {
        guard type == "episode" else { return nil }
        var parts: [String] = []
        if let grandparentTitle { parts.append(grandparentTitle) }
        if let parentIndex, let index { parts.append("S\(parentIndex) · E\(index)") }
        else if let index { parts.append("E\(index)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Progress fraction clamped to 0…1; nil without both stamps.
    public var progressFraction: Double? {
        guard let viewOffset, let duration, duration > 0 else { return nil }
        return min(1, max(0, Double(viewOffset) / Double(duration)))
    }
}

/// The account a session belongs to (embedded by the server). `thumb` is an
/// absolute plex.tv avatar URL — the feed renders initials instead until an
/// avatar fetch is verified (never build on an unverified auth shape).
public struct PlexActivityUser: Sendable, Hashable, Decodable {
    public var id: String?
    public var title: String?
    public var thumb: String?

    enum CodingKeys: String, CodingKey { case id, title, thumb }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.flexibleString(.id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        thumb = try container.decodeIfPresent(String.self, forKey: .thumb)
    }
}

/// The playing device and state of a session row. Address fields are never
/// modeled (the feed does not need them; privacy by omission).
public struct PlexActivityPlayer: Sendable, Hashable, Decodable {
    public var state: String?      // "playing" / "paused" observed
    public var userID: String?     // Int on the 1.43.6 wire; normalized
    public var device: String?
    public var platform: String?
    public var product: String?

    enum CodingKeys: String, CodingKey { case state, userID, device, platform, product }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decodeIfPresent(String.self, forKey: .state)
        userID = container.flexibleString(.userID)
        device = try container.decodeIfPresent(String.self, forKey: .device)
        platform = try container.decodeIfPresent(String.self, forKey: .platform)
        product = try container.decodeIfPresent(String.self, forKey: .product)
    }
}

/// Transport-level session info (the `Session` sub-dict).
public struct PlexActivitySessionInfo: Sendable, Hashable, Decodable {
    public var id: String?
    public var bandwidth: Int?
    public var location: String?   // "lan" observed
}

/// `GET /status/sessions` answer. Rows pool the `Metadata` key (the shape of
/// the published capture) plus the classic `Video`/`Track` split keys as a
/// **tolerance measure** — that split was not observed this pass, so the
/// pooling is pinned by a synthetic test, not claimed as a capture
/// (same marking discipline as `PlexDownloadQueue`'s provisional shapes).
public struct PlexActivitySessionsResponse: Decodable, Sendable {
    public var container: PlexActivitySessionsContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexActivitySessionsContainer: Decodable, Sendable {
    public var rows: [PlexActivitySession]

    enum RowKeys: String, CodingKey {
        case metadata = "Metadata"
        case video = "Video"
        case track = "Track"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: RowKeys.self)
        var rows: [PlexActivitySession] = []
        for key in [RowKeys.metadata, .video, .track] {
            rows += (try container.decodeIfPresent([PlexActivitySession].self, forKey: key) ?? [])
        }
        self.rows = rows
    }
}

// MARK: - Recently watched (per-user history)

/// One `GET /status/sessions/history/all` row. `accountID` attributes the
/// row to a user; resolution to a display name goes through
/// `PlexActivityResolver`. The `id` fallback composite applies only when
/// `historyKey` is absent (not observed — every captured row carries it);
/// identical `ratingKey`+`viewedAt` rows would then collide, accepted for
/// the observed shape.
public struct PlexActivityHistoryRow: Sendable, Identifiable, Hashable, Decodable {
    public var ratingKey: String
    public var historyKey: String?
    public var id: String { historyKey ?? "history-\(ratingKey)-\(viewedAt ?? 0)" }
    public var title: String?
    public var type: String?
    public var viewedAt: Int?            // epoch seconds
    public var accountID: String?        // Int on the 1.43.6 wire; normalized
    public var key: String?              // /library/metadata/{ratingKey} — deep link
    public var thumb: String?
    public var grandparentTitle: String?
    public var parentTitle: String?
    public var parentIndex: Int?
    public var index: Int?
    public var librarySectionID: Int?

    enum CodingKeys: String, CodingKey {
        case ratingKey, historyKey, title, type, viewedAt, accountID
        case key, thumb, grandparentTitle, parentTitle, parentIndex, index
        case librarySectionID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ratingKey = try container.decode(String.self, forKey: .ratingKey)
        historyKey = try container.decodeIfPresent(String.self, forKey: .historyKey)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        viewedAt = try container.decodeIfPresent(Int.self, forKey: .viewedAt)
        accountID = container.flexibleString(.accountID)
        key = try container.decodeIfPresent(String.self, forKey: .key)
        thumb = try container.decodeIfPresent(String.self, forKey: .thumb)
        librarySectionID = container.flexibleInt(.librarySectionID)
        grandparentTitle = try container.decodeIfPresent(String.self, forKey: .grandparentTitle)
        parentTitle = try container.decodeIfPresent(String.self, forKey: .parentTitle)
        parentIndex = try container.decodeIfPresent(Int.self, forKey: .parentIndex)
        index = try container.decodeIfPresent(Int.self, forKey: .index)
    }

    /// "Show · S4 E11" for episodes; nil otherwise.
    public var episodeLine: String? {
        guard type == "episode" else { return nil }
        var parts: [String] = []
        if let grandparentTitle { parts.append(grandparentTitle) }
        if let parentIndex, let index { parts.append("S\(parentIndex) · E\(index)") }
        else if let index { parts.append("E\(index)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// One paged slice of the history container. `rows` stay in **wire order —
/// ascending `viewedAt`** (observed); the feed renders newest first via
/// `newestFirst`.
public struct PlexActivityHistoryPage: Sendable, Hashable {
    public var rows: [PlexActivityHistoryRow]
    public var totalSize: Int

    public init(rows: [PlexActivityHistoryRow], totalSize: Int) {
        self.rows = rows
        self.totalSize = totalSize
    }

    /// Newest-first view of the same slice. Rows without `viewedAt` sort
    /// last (behind every real stamp, including `0`); ties keep wire order —
    /// deterministic regardless of sort stability.
    public var newestFirst: PlexActivityHistoryPage {
        var copy = self
        copy.rows = rows.enumerated().sorted { lhs, rhs in
            let left = lhs.element.viewedAt ?? Int.min
            let right = rhs.element.viewedAt ?? Int.min
            if left != right { return left > right }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return copy
    }

    /// Start offset of the last full page: the server pages ascending, so
    /// the newest rows sit at the container's end. `pageSize` is clamped to
    /// ≥ 1 so a nonsensical caller size can never produce a start past the
    /// container's end.
    public static func lastPageStart(totalSize: Int, pageSize: Int) -> Int {
        max(0, totalSize - max(1, pageSize))
    }
}

public struct PlexActivityHistoryResponse: Decodable, Sendable {
    public var container: PlexActivityHistoryContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexActivityHistoryContainer: Decodable, Sendable {
    public var metadata: [PlexActivityHistoryRow]?
    public var totalSize: Int?
    enum CodingKeys: String, CodingKey {
        case metadata = "Metadata"
        case totalSize
    }
}

// MARK: - Attribution (pure)

/// Display identity for an activity row's account.
public enum PlexActivityAttribution: Sendable, Hashable {
    /// Matched a home user of the signed-in account.
    case homeUser(name: String)
    /// The signed-in user themself: owner history rows carry the PMS-local
    /// account id (observed `1` on 1.43.6), pinned via `ownerAccountID`.
    case you
    /// The row carried no usable account id, or an id that is neither a home
    /// user nor the owner (e.g. a shared-server account, or a home user
    /// missing from a stale listing). Never mislabeled as the signed-in user.
    case unknown
}

/// Maps account ids onto home users of the signed-in account
/// (`PlexHomeUser.id`, from the Phase 0a-verified home-users listing).
public enum PlexActivityResolver {
    /// The PMS-local owner account id, observed on history rows 1.43.6.11212
    /// (the owner's plex.tv account id never appears there).
    public static let ownerAccountID = "1"

    public static func attribute(accountID: String?, homeUsers: [PlexHomeUser]) -> PlexActivityAttribution {
        guard let accountID, !accountID.isEmpty else { return .unknown }
        if let user = homeUsers.first(where: { $0.id == accountID }) {
            return .homeUser(name: user.title)
        }
        if accountID == ownerAccountID { return .you }
        return .unknown
    }
}

// MARK: - Client surface

extension PlexServerClient {
    /// `GET /status/sessions` — live "watching now" rows. Read-only.
    public func activitySessions() async throws -> [PlexActivitySession] {
        let data = try await request(components("/status/sessions"))
        let response = try PlexJSON.decode(PlexActivitySessionsResponse.self, from: data)
        return response.container.rows
    }

    /// Query pairs for `GET /status/sessions/history/all` (pure; the bearer
    /// never rides in the query — shared `components` plumbing). `accountID`
    /// filters server-side (observed honored on 1.43.6: totalSize 881 → 483
    /// for one home user).
    static func activityHistoryQuery(start: Int, size: Int, accountID: String?) -> [(String, String?)] {
        var query: [(String, String?)] = [
            ("X-Plex-Container-Start", "\(start)"),
            ("X-Plex-Container-Size", "\(size)"),
        ]
        if let accountID, !accountID.isEmpty {
            query.append(("accountID", accountID))
        }
        return query
    }

    /// One ascending page of per-user watch history.
    public func activityHistory(start: Int = 0, size: Int = 20, accountID: String? = nil) async throws -> PlexActivityHistoryPage {
        let data = try await request(components("/status/sessions/history/all",
                                                Self.activityHistoryQuery(start: start, size: size, accountID: accountID)))
        let response = try PlexJSON.decode(PlexActivityHistoryResponse.self, from: data)
        let rows = response.container.metadata ?? []
        return PlexActivityHistoryPage(rows: rows, totalSize: response.container.totalSize ?? rows.count)
    }

    /// Newest-first feed load: probes `totalSize` with a 1-row page, then
    /// fetches the last full page (two read-only GETs). Rows stay in wire
    /// order — callers render via `PlexActivityHistoryPage.newestFirst`.
    /// A nonsensical `size` (≤ 0) clamps to 1 for both the offset and the
    /// request. Degradation: if the server ever omits `totalSize` (not
    /// observed on 1.43.6), the probe falls back to the returned row count
    /// and the load silently degrades to the oldest page.
    public func recentActivityHistory(size: Int = 20, accountID: String? = nil) async throws -> PlexActivityHistoryPage {
        let effectiveSize = max(1, size)
        let probe = try await activityHistory(start: 0, size: 1, accountID: accountID)
        let start = PlexActivityHistoryPage.lastPageStart(totalSize: probe.totalSize, pageSize: effectiveSize)
        return try await activityHistory(start: start, size: effectiveSize, accountID: accountID)
    }
}
