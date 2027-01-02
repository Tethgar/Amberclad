import SwiftUI
import AppKit
import PlexKit

/// Person-page data slice produced by `AppState.loadPersonPage` (person-page
/// increment 2026-12-31). Both halves degrade independently: `discoverOK`
/// false means the Discover people routes didn't answer (no/expired account
/// token, 401, or transport failure); `localOK` false means the server's
/// `/library/people/{tagKey}/media` didn't answer. A 200-empty bio is a
/// valid answer ("no Discover entry") and still counts as discoverOK.
struct PersonPageData: Sendable {
    var bio: PlexPersonBio?
    var creditGroups: [PlexPersonCreditGroup]
    var localRows: [PlexMetadata]
    var discoverOK: Bool
    var localOK: Bool

    static var empty: PersonPageData {
        PersonPageData(bio: nil, creditGroups: [], localRows: [],
                       discoverOK: false, localOK: false)
    }
}

/// Person page (person-page increment 2026-12-31; wire truth
/// `docs/person-page/`, contract `specs/person-page.md`): opened by tapping
/// a Cast & Crew card. Hybrid composition — Discover bio + global
/// filmography (account token) over the local filmography (server token).
/// Global rows that match an item on the active server (join: the local
/// `/media` rows' own `plex://` guid tails) carry an "On this server" chip
/// and tap through to Detail; catalog-only rows are informational. The hex
/// `tagKey` is the navigation identity (numeric person ids are
/// role-specific).
struct PersonView: View {
    let tagKey: String
    let name: String

    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    @State private var loading = true
    @State private var data = PersonPageData.empty
    /// Formatted life line ("Born April 27, 1966 in … · Died …"), computed
    /// once per load so body re-evaluations never rebuild date formatters.
    @State private var lifeLine: String?
    @State private var loadGeneration = 0

    var body: some View {
        ScrollView {
            if loading {
                skeleton
            } else if !data.discoverOK && !data.localOK {
                ErrorStateView(message: "Couldn't load this person. Check your connection and sign-in, then try again.") {
                    Task { await reload() }
                }
                .frame(maxWidth: .infinity, minHeight: 400)
            } else {
                page
            }
        }
        .task(id: tagKey) { await reload() }
    }

    private func reload() async {
        loading = true
        loadGeneration += 1
        let generation = loadGeneration
        let loaded = await app.loadPersonPage(tagKey: tagKey)
        guard !Task.isCancelled, loadGeneration == generation else { return }
        lifeLine = PlexPersonSupport.lifeLine(loaded.bio)
        data = loaded
        loading = false
    }

    // MARK: - Page

    @ViewBuilder
    private var page: some View {
        VStack(alignment: .leading, spacing: 28) {
            hero
            if !data.creditGroups.isEmpty {
                globalFilmography
            }
            if !data.localRows.isEmpty {
                localSection
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 30)
    }

    private var displayName: String {
        if let bioName = data.bio?.name, !bioName.isEmpty { return bioName }
        return name
    }

    private var hero: some View {
        HStack(alignment: .top, spacing: 20) {
            headshot
                .frame(width: 120, height: 120)
            VStack(alignment: .leading, spacing: 8) {
                Text(displayName)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                if let roles = PlexPersonSupport.rolesLine(data.bio) {
                    Text(roles)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
                if let lifeLine {
                    Text(lifeLine)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textSecondary)
                }
                if let knownFor = data.bio?.knownFor, !knownFor.isEmpty {
                    Text("Known for \(knownFor)")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textTertiary)
                }
                if let summary = data.bio?.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
                externalLinks
            }
            Spacer(minLength: 0)
        }
    }

    /// Circular headshot from the bio's absolute public thumb (token-free
    /// remote branch); initials fallback mirrors `CastCrewCard`.
    private var headshot: some View {
        ZStack {
            if let thumb = data.bio?.thumb, !thumb.isEmpty {
                RemoteImage(path: thumb, maxPixel: 360)
            } else {
                Text(initials)
                    .font(.system(size: 38, weight: .bold))
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Circle().fill(theme.chip))
            }
        }
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(theme.hairline, lineWidth: 1))
    }

    private var initials: String {
        let words = displayName.split(separator: " ")
        let combined = [words.first, words.count > 1 ? words[1] : nil]
            .compactMap { $0?.first }
            .prefix(2)
            .map(String.init)
            .joined()
        let upper = combined.uppercased()
        return upper.isEmpty ? "?" : upper
    }

    /// Social links from the bio (`External[]`); https-only, opened in the
    /// default browser.
    @ViewBuilder
    private var externalLinks: some View {
        let links = (data.bio?.external ?? []).filter { link in
            guard let url = link.url else { return false }
            return url.hasPrefix("https://")
        }
        if !links.isEmpty {
            HStack(spacing: 10) {
                ForEach(links, id: \.self) { link in
                    Button {
                        openExternal(link.url)
                    } label: {
                        Text(link.sourceTitle ?? link.source ?? "Link")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(theme.chip))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(link.sourceTitle ?? "External link")
                }
            }
            .padding(.top, 2)
        }
    }

    private func openExternal(_ raw: String?) {
        guard let raw, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Global filmography (Discover credits)

    /// Role groups in provider order (Director, Producer, Writer, Actor,
    /// Appearances, …); within a group: ratingKey dedupe (first occurrence
    /// wins) then most-recent-first (ties keep wire order). Groups are keyed
    /// by position — the whole list is replaced on each load, and wire
    /// title+type is not guaranteed unique (verifier m3, 2026-12-31).
    private var globalFilmography: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(Array(data.creditGroups.enumerated()), id: \.offset) { _, group in
                let credits = orderedCredits(group.credits)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(group.title ?? "Credits")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(theme.textPrimary)
                        Text("\(credits.count)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.textTertiary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(theme.chip))
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 16) {
                            ForEach(credits) { credit in
                                PersonCreditCard(credit: credit,
                                                 localRatingKey: localRatingKey(for: credit))
                            }
                        }
                        .padding(.bottom, 2)
                    }
                }
            }
        }
    }

    /// Duplicate ratingKeys inside one group would break ForEach identity;
    /// first occurrence wins, wire order preserved. The deduped list then
    /// goes through the shared most-recent-first policy.
    private func orderedCredits(_ credits: [PlexMetadata]) -> [PlexMetadata] {
        PlexPersonSupport.mostRecentFirst(deduped(credits))
    }

    private func deduped(_ credits: [PlexMetadata]) -> [PlexMetadata] {
        var seen = Set<String>()
        return credits.filter { seen.insert($0.ratingKey).inserted }
    }

    /// GUID-index tail map from the local rows' OWN guids (the `/media`
    /// route populates `plex://movie/<hex>` / `plex://show/<hex>`; an early
    /// probe misread this as null). Built per body evaluation over a small
    /// list — no full library scan needed on this page.
    private var tailIndex: [String: String] {
        PlexPersonSupport.plexTailIndex(
            Dictionary(data.localRows.compactMap { row in
                row.guid.map { ($0, row.ratingKey) }
            }, uniquingKeysWith: { first, _ in first }))
    }

    private func localRatingKey(for credit: PlexMetadata) -> String? {
        PlexPersonSupport.localRatingKey(creditRatingKey: credit.ratingKey,
                                         tailIndex: tailIndex)
    }

    // MARK: - Local filmography (server /media)

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("On This Server")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(deduped(data.localRows)) { row in
                    PosterCard(item: row, width: nil) {
                        app.push(.item(ratingKey: row.ratingKey))
                    }
                }
            }
        }
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: 130, maximum: 190), spacing: 16, alignment: .top)]
    }

    // MARK: - Loading / skeleton

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top, spacing: 20) {
                Circle()
                    .fill(theme.elevated)
                    .frame(width: 120, height: 120)
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 240, height: 26)
                    RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 150, height: 14)
                    RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 320, height: 14)
                    RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 290, height: 14)
                }
                Spacer()
            }
            HStack(spacing: 16) {
                ForEach(0..<6, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(theme.elevated)
                        .frame(width: 110, height: 165)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .redacted(reason: .placeholder)
    }

}

/// Poster card for one global (Discover) credit row. Rows matching an item
/// on the active server carry an "On this server" chip and tap through to
/// Detail; catalog-only rows are informational (never played/navigated from
/// here — same rule as catalog search rows).
private struct PersonCreditCard: View {
    let credit: PlexMetadata
    let localRatingKey: String?
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var isTappable: Bool { localRatingKey != nil }

    var body: some View {
        Group {
            if isTappable {
                Button {
                    // Navigate to the LOCAL item — never the hex Discover
                    // ratingKey (catalog rows are not playable here).
                    if let localRatingKey {
                        app.push(.item(ratingKey: localRatingKey))
                    }
                } label: { content }
                    .buttonStyle(.plain)
                    .onHover { hovering = $0 }
            } else {
                content
            }
        }
        .scaleEffect(hovering && isTappable ? 1.02 : 1)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .accessibilityElement(children: .combine)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(path: credit.thumb, maxPixel: 330)
                    .aspectRatio(2 / 3, contentMode: .fill)
                    .frame(width: 110)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.hairline, lineWidth: 1)
                    )
                if isTappable {
                    Text("On this server")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(.black.opacity(0.55)))
                        .padding(5)
                }
            }
            Text(credit.title ?? "Untitled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
                .frame(width: 110, alignment: .leading)
            if let year = credit.year {
                Text(String(year))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
        }
    }
}