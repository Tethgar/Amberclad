import Foundation

/// Server-driven library filter field (`GET /library/sections/{id}/filters`,
/// live-verified 2026-12-31; fixtures `docs/library-filters/`). Each field
/// names the query parameter to apply (`filter`), the value type
/// (`filterType`: string/integer/boolean), and the route that lists candidate
/// values (`key` — may carry a query suffix, e.g. the TV collection field's
/// `?type=2`). Movies expose 28 fields, TV shows 15.
public struct PlexLibraryFilterField: Sendable, Hashable, Identifiable, Decodable {
    /// The apply parameter is unique within a section, so it identifies the
    /// field.
    public var id: String { filter }
    /// Optional defensively: a server row missing `title` degrades to the
    /// filter parameter in the UI instead of failing the whole field list.
    public let title: String?
    public let filter: String
    /// "string" | "integer" | "boolean". Unknown types degrade to a value
    /// list (defensive — the server may add fields).
    public let filterType: String?
    public let key: String?

    public var isBoolean: Bool { filterType == "boolean" }

    enum CodingKeys: String, CodingKey { case title, filter, filterType, key }
}

/// One candidate value of a filter field (`GET {field.key}`). `fastKey` is
/// the server-assembled single-value apply route; the client composes the
/// equivalent query itself so multi-select can join tokens.
public struct PlexLibraryFilterValue: Sendable, Hashable, Identifiable, Decodable {
    public var id: String { applyToken }
    /// The token the apply query uses: `key`, else `title`.
    public var applyToken: String { key ?? title ?? "" }
    public let title: String?
    public let key: String?
    public let fastKey: String?

    enum CodingKeys: String, CodingKey { case title, key, fastKey }
}

// MARK: - Response envelopes

public struct PlexLibraryFiltersResponse: Decodable, Sendable {
    public let container: PlexLibraryFiltersContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexLibraryFiltersContainer: Decodable, Sendable {
    public var size: Int?
    public var identifier: String?
    public var title1: String?
    public var title2: String?
    public var fields: [PlexLibraryFilterField]?
    enum CodingKeys: String, CodingKey {
        case size, identifier, title1, title2
        case fields = "Directory"
    }
}

public struct PlexLibraryFilterValuesResponse: Decodable, Sendable {
    public let container: PlexLibraryFilterValuesContainer
    enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
}

public struct PlexLibraryFilterValuesContainer: Decodable, Sendable {
    public var size: Int?
    public var title1: String?
    public var title2: String?
    /// Candidate values. Boolean fields return none — their `size` is the
    /// match count (probe-verified: `unwatched` → size 349, no entries).
    public var values: [PlexLibraryFilterValue]?
    enum CodingKeys: String, CodingKey {
        case size, title1, title2
        case values = "Directory"
    }
}

// MARK: - Server routes

extension PlexServerClient {

    /// `GET /library/sections/{id}/filters` — the server-driven field list.
    public func libraryFilterFields(sectionID: Int) async throws -> [PlexLibraryFilterField] {
        let data = try await request(components("/library/sections/\(sectionID)/filters"))
        let response = try PlexJSON.decode(PlexLibraryFiltersResponse.self, from: data)
        return response.container.fields ?? []
    }

    /// `GET {field.key}` — candidate values for one field. The key may carry
    /// a query suffix (`?type=2` on TV value routes); it is split so the
    /// token stays header-only like every other request.
    public func libraryFilterValues(fieldKey: String) async throws -> [PlexLibraryFilterValue] {
        let (path, query) = Self.splitFieldKey(fieldKey)
        let data = try await request(components(path, query))
        let response = try PlexJSON.decode(PlexLibraryFilterValuesResponse.self, from: data)
        return response.container.values ?? []
    }

    /// Splits a value-route key into path + decoded query items.
    static func splitFieldKey(_ key: String) -> (path: String, query: [(String, String?)]) {
        guard let mark = key.firstIndex(of: "?") else { return (key, []) }
        let path = String(key[key.startIndex..<mark])
        let query = key[key.index(after: mark)...]
        let items: [(String, String?)] = query.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1,
                                   omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]).removingPercentEncoding ?? String(parts[0]),
                    String(parts[1]).removingPercentEncoding ?? String(parts[1]))
        }
        return (path, items)
    }

    /// `GET /library/sections/{id}/collections` — the section's collection
    /// rows (`Metadata` in the ratingKey space). Live-verified 2026-12-31:
    /// a clean empty envelope while no collections have materialized —
    /// automatic collections build at library scan/metadata-refresh time and
    /// are not retroactive (`docs/library-filters/README.md`).
    public func sectionCollections(sectionID: Int) async throws -> [PlexMetadata] {
        let data = try await request(components("/library/sections/\(sectionID)/collections"))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return response.container.metadata ?? []
    }

    /// `GET /library/collections/{ratingKey}/items` — collection member
    /// browse with container paging. No `sort` is sent on purpose: members
    /// keep the server's natural collection order, and the route had no
    /// populated collection to verify a sort param against at capture time
    /// (2026-12-31).
    public func collectionItems(ratingKey: String,
                                start: Int, size: Int) async throws -> (items: [PlexMetadata], totalSize: Int) {
        let query: [(String, String?)] = [
            ("X-Plex-Container-Start", "\(start)"),
            ("X-Plex-Container-Size", "\(size)"),
        ]
        let data = try await request(components("/library/collections/\(ratingKey)/items", query))
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: data)
        return (response.container.metadata ?? [], response.container.totalSize ?? 0)
    }
}

// MARK: - Pure composition

/// Applied filter selections and their composition into section query items.
/// Server semantics (live-verified 2026-12-31, Movies section): multiple
/// values of ONE field join with commas and behave as a union
/// (`genre=227,16` → 173 items vs 140 Action / 117 Adventure, intersection
/// 84 under the repeated-parameter form); different parameters AND
/// (`hdr=1&genre=227` → 88; `decade=2020&genre=227` → 47); booleans apply
/// as `field=1`. Value IDs and titles are equivalent (`genre=227` ≡
/// `genre=Action` → 140).
public enum PlexLibraryFilterSupport {

    /// A field's applied selection: booleans carry `enabled`; value fields
    /// carry the chosen apply tokens (empty = not applied).
    public struct Selection: Sendable, Hashable {
        public let field: PlexLibraryFilterField
        public let enabled: Bool
        public let tokens: [String]

        public init(boolean field: PlexLibraryFilterField, enabled: Bool) {
            self.field = field
            self.enabled = enabled
            self.tokens = []
        }

        public init(values field: PlexLibraryFilterField, tokens: [String]) {
            self.field = field
            self.enabled = !tokens.isEmpty
            self.tokens = tokens
        }

        public init(value: PlexLibraryFilterValue, field: PlexLibraryFilterField) {
            let token = value.applyToken
            self.field = field
            self.enabled = !token.isEmpty
            self.tokens = token.isEmpty ? [] : [token]
        }
    }

    /// Composes the query items to append to the section browse request:
    /// one item per applied selection, tokens comma-joined within a field.
    public static func applyQuery(_ selections: [Selection]) -> [(String, String)] {
        var query: [(String, String)] = []
        for selection in selections where selection.enabled {
            if selection.field.isBoolean {
                query.append((selection.field.filter, "1"))
            } else if !selection.tokens.isEmpty {
                query.append((selection.field.filter, selection.tokens.joined(separator: ",")))
            }
        }
        return query
    }

    /// The `duplicate=1` toggle (library duplicates). Not part of the server
    /// field list — probe-verified on both Movies (1 duplicate title) and TV
    /// (`duplicates=1` is ignored, `duplicate=1` is not), so the UI offers it
    /// as a built-in row for movie/show sections.
    public static let duplicatesQuery: (name: String, value: String) = ("duplicate", "1")

    /// Usable apply tokens from a value list, order preserved, empties
    /// dropped.
    public static func tokens(from values: [PlexLibraryFilterValue]) -> [String] {
        values.map(\.applyToken).filter { !$0.isEmpty }
    }
}