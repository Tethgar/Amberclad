import Foundation

// Cast & crew (user-approved increment 2026-12-31): structured person
// entries from the PMS metadata people arrays. Wire truth:
// `docs/cast-crew/` fixtures + README.
//
// The official People table (developer.plex.tv/pms) documents four people
// arrays on the metadata route — `Role`, `Producer`, `Director`, `Writer` —
// with `{tag, thumb?, role?, order?}`; live PMS 1.43.x additionally emits
// `{id, filter, tagKey}` and omits `order` entirely (pinned by the
// fixtures). Every field decodes leniently — search/hub rows trim people
// entries down to a bare `tag`, and `thumb` is optional on every array.

/// Which metadata people array an entry arrived from. The official detail
/// strip is composed cast-first, then crew concatenated Director → Writer →
/// Producer (Plex Web 4.163.0 bundle analysis, research 2026-12-31); the
/// merge below mirrors that order.
public enum PlexCreditKind: Sendable, Hashable {
    case cast, director, writer, producer

    /// Job title used as the crew sub-label when the entry carries no `role`
    /// string of its own (local PMS sends none on crew entries).
    var crewJobTitle: String? {
        switch self {
        case .cast: return nil
        case .director: return "Director"
        case .writer: return "Writer"
        case .producer: return "Producer"
        }
    }
}

/// One person from a `Role`/`Director`/`Writer`/`Producer` metadata entry.
public struct PlexPersonCredit: Sendable, Hashable, Decodable, Encodable {
    public var id: Int?
    public var filter: String?
    /// The person's name — display text and the merge dedupe key.
    public var tag: String?
    /// Wire `role`: character name for cast, job string for crew (often absent).
    public var character: String?
    /// Hex person id (the plex guid tail) — the person-page navigation key.
    public var tagKey: String?
    /// Absolute public headshot URL (metadata-static.plex.tv). Optional on
    /// every array; must NEVER be fetched with the PMS token (the app's
    /// remote-artwork branch is token-free by contract).
    public var thumb: String?
    /// Officially documented display order; local PMS omits it, so it is
    /// honored only when an entire array carries it (see `merged`).
    public var order: Int?

    enum CodingKeys: String, CodingKey {
        case id, filter, tag, tagKey, thumb, order
        case character = "role"
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        id = try keys.decodeFlexibleInt(ifPresent: .id)
        filter = try keys.decodeIfPresent(String.self, forKey: .filter)
        tag = try keys.decodeIfPresent(String.self, forKey: .tag)
        character = try keys.decodeIfPresent(String.self, forKey: .character)
        tagKey = try keys.decodeIfPresent(String.self, forKey: .tagKey)
        thumb = try keys.decodeIfPresent(String.self, forKey: .thumb)
        order = try keys.decodeIfPresent(Int.self, forKey: .order)
    }

    /// Trimmed display name; nil when the entry carries no usable name
    /// (nameless entries can never become cards).
    public var displayName: String? {
        guard let tag else { return nil }
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A credit paired with the array it came from — the strip's row model.
public struct PlexCreditedPerson: Sendable, Hashable, Identifiable {
    public let credit: PlexPersonCredit
    public let kind: PlexCreditKind

    public init(credit: PlexPersonCredit, kind: PlexCreditKind) {
        self.credit = credit
        self.kind = kind
    }

    /// Names are unique after the merge dedupe, so kind+name is a stable id.
    public var id: String { "\(kind)-\(credit.displayName ?? "")" }
}

public enum PlexCreditsSupport {
    /// Compose the detail-page strip: cast first (server order), then
    /// Director → Writer → Producer (each in server order).
    ///
    /// - Nameless entries are dropped (a person card needs a name).
    /// - Dedupe on the exact trimmed person name: the first occurrence wins
    ///   (cast position) and missing `thumb`/`tagKey`/`id` are back-filled
    ///   from the duplicate — Plex Web's merge semantics (research
    ///   2026-12-31).
    /// - `order` is honored only when EVERY entry of an array carries it;
    ///   partial data must not reshuffle the server's order.
    public static func merged(cast: [PlexPersonCredit]?,
                              directors: [PlexPersonCredit]?,
                              writers: [PlexPersonCredit]?,
                              producers: [PlexPersonCredit]?) -> [PlexCreditedPerson] {
        var result: [PlexCreditedPerson] = []
        var indexByName: [String: Int] = [:]

        func append(_ entries: [PlexPersonCredit]?, kind: PlexCreditKind) {
            for credit in ordered(entries ?? []) {
                guard let name = credit.displayName else { continue }
                if let existing = indexByName[name] {
                    var survivor = result[existing].credit
                    if survivor.thumb == nil { survivor.thumb = credit.thumb }
                    if survivor.tagKey == nil { survivor.tagKey = credit.tagKey }
                    if survivor.id == nil { survivor.id = credit.id }
                    result[existing] = PlexCreditedPerson(credit: survivor, kind: result[existing].kind)
                    continue
                }
                indexByName[name] = result.count
                result.append(PlexCreditedPerson(credit: credit, kind: kind))
            }
        }

        append(cast, kind: .cast)
        append(directors, kind: .director)
        append(writers, kind: .writer)
        append(producers, kind: .producer)
        return result
    }

    public static func merged(from item: PlexMetadata) -> [PlexCreditedPerson] {
        merged(cast: item.role, directors: item.director,
               writers: item.writer, producers: item.producer)
    }

    /// Sub-label under the name: the character for cast (nil when absent —
    /// no fabricated line), and for crew the entry's own `role` string when
    /// present, else the job title of its array.
    public static func label(for person: PlexCreditedPerson) -> String? {
        nonEmpty(person.credit.character) ?? person.kind.crewJobTitle
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func ordered(_ entries: [PlexPersonCredit]) -> [PlexPersonCredit] {
        guard !entries.isEmpty, entries.allSatisfy({ $0.order != nil }) else { return entries }
        return entries.enumerated()
            .sorted { ($0.element.order!, $0.offset) < ($1.element.order!, $1.offset) }
            .map(\.element)
    }
}