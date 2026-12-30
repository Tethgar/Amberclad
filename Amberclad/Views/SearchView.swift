import SwiftUI
import PlexKit

/// Search (PLAN.md §2.3 Search): debounced live query over `/hubs/search`
/// plus the Plex global catalog (Discover) search, results as rows with
/// thumbnail, metadata line and two-line overview.
///
/// Query, results, and the debounce live in `AppState` so the search survives
/// back/forward navigation (verifier finding M2) and post-watch-toggle
/// refreshes have a stable target (M5).
struct SearchView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            TextField("Search Plex", text: Binding(
                get: { app.searchQuery },
                set: { app.searchQuery = $0 }
            ))
                .textFieldStyle(.plain)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.field)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                )
                .onChange(of: app.searchQuery) {
                    app.searchDebounced()
                }

            if app.trimmedSearchQuery.isEmpty {
                emptyPrompt
            } else if app.searchResults.isEmpty && app.catalogSearchDisplay.isEmpty {
                if app.searchLoading || app.catalogSearchLoading {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Searching…")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = app.searchError ?? app.catalogSearchError {
                    ErrorStateView(message: error) {
                        app.searchDebounced()
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(theme.textTertiary)
                        Text("No results for “\(app.trimmedSearchQuery)”")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(app.searchResults) { item in
                            SearchResultRow(item: item) {
                                app.push(.item(ratingKey: item.ratingKey))
                            }
                        }
                        if !app.catalogSearchDisplay.isEmpty {
                            catalogHeader
                            ForEach(app.catalogSearchDisplay) { result in
                                CatalogSearchRow(result: result)
                            }
                        }
                        if app.searchLoading || app.catalogSearchLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Searching…")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.textSecondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.bottom, 20)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 44)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var catalogHeader: some View {
        HStack(spacing: 8) {
            Text("Plex Catalog")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textPrimary)
            Text("titles that may not be on this server")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.top, 12)
    }

    private var emptyPrompt: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(theme.textTertiary)
            Text("Search movies, shows and episodes")
                .font(.system(size: 14))
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
    }
}

/// One search result row: thumbnail, title, metadata line, two-line overview.
struct SearchResultRow: View {
    let item: PlexMetadata
    /// Compact thumbnails for the 360 pt top-search results panel.
    var compact: Bool = false
    let onOpen: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var isEpisode: Bool { item.type == "episode" }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 14) {
                // maxPixel = 2× the rendered long edge (perf option 1).
                RemoteImage(path: isEpisode ? (item.art ?? item.thumb) : item.thumb,
                            maxPixel: isEpisode ? (compact ? 220 : 380) : (compact ? 192 : 276))
                    .aspectRatio(isEpisode ? 16 / 9 : 2 / 3, contentMode: .fill)
                    .frame(width: isEpisode ? (compact ? 110 : 190) : (compact ? 64 : 92))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(theme.hairline, lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 5) {
                    // Brighter text on the dark Liquid Glass search panel
                    // (user decision 2026-12-28) for legibility over content.
                    Text(item.title ?? "Untitled")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.isDark ? Color.white : theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let meta = Format.metaLine(item) {
                        Text(meta)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.isDark ? Color.white.opacity(0.86) : theme.textSecondary)
                            .lineLimit(1)
                    }
                    if let summary = item.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.isDark ? Color.white.opacity(0.78) : theme.textTertiary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovering ? (theme.isDark ? Color.white.opacity(0.10) : theme.hover) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu {
            Button {
                app.play(ratingKey: item.ratingKey)
            } label: {
                Label("Play", systemImage: "play.fill")
            }
            Divider()
            Button {
                app.setWatched(ratingKey: item.ratingKey, watched: !app.isWatched(item), item: item) {
                    let q = app.trimmedSearchQuery
                    guard !q.isEmpty else { return }
                    await app.runSearch(q)
                }
            } label: {
                Label(app.isWatched(item) ? "Mark Unwatched" : "Mark Watched",
                      systemImage: "checkmark.circle")
            }
            if item.type == "show" || item.type == "season" {
                let noun = item.type == "show" ? "Show" : "Season"
                Divider()
                Button {
                    app.setWatched(container: item, watched: true) {
                        let q = app.trimmedSearchQuery
                        guard !q.isEmpty else { return }
                        await app.runSearch(q)
                    }
                } label: {
                    Label("Mark \(noun) Watched", systemImage: "checkmark.circle")
                }
                Button {
                    app.setWatched(container: item, watched: false) {
                        let q = app.trimmedSearchQuery
                        guard !q.isEmpty else { return }
                        await app.runSearch(q)
                    }
                } label: {
                    Label("Mark \(noun) Unwatched", systemImage: "arrow.counterclockwise")
                }
            }
        }
    }
}

/// One Plex global catalog (Discover) hit (2026-12-29): poster, title, and a
/// watchlist bookmark toggle. Catalog rows are NOT server items — the
/// 24-hex Discover ratingKey is not a server ratingKey, so rows never
/// navigate or offer Play; the only affordance is the watchlist, whose
/// `plex://` GUID the search results carry (live round-trip verified).
struct CatalogSearchRow: View {
    let result: PlexDiscoverSearchClient.Result
    /// Compact poster for the 360 pt top-search results panel.
    var compact: Bool = false
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false
    @State private var toggling = false

    private var item: PlexMetadata { result.item }

    private var metaLine: String? {
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        if let genre = item.genre?.first?.tag, !genre.isEmpty { parts.append(genre) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var inWatchlist: Bool { app.watchlist.isInWatchlist(item) }

    /// Only rows carrying a `plex://` GUID can join the watchlist; the hex
    /// ratingKey fallback on `Result.discoverKey` serves dedupe only, so
    /// GUID-less rows get no bookmark affordance (verifier fix 2026-12-29).
    private var canToggleWatchlist: Bool {
        PlexWatchlistClient.discoverKey(for: item) != nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteImage(path: item.thumb, maxPixel: compact ? 192 : 276)
                .aspectRatio(2 / 3, contentMode: .fill)
                .frame(width: compact ? 64 : 92)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.hairline, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 5) {
                // Brighter text on the dark Liquid Glass search panel
                // (user decision 2026-12-28) for legibility over content.
                Text(item.title ?? "Untitled")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.isDark ? Color.white : theme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let metaLine {
                    Text(metaLine)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.isDark ? Color.white.opacity(0.86) : theme.textSecondary)
                        .lineLimit(1)
                }
                if result.groupID == "plex" {
                    Text("Free On Demand")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.isDark ? Color.white.opacity(0.7) : theme.textTertiary)
                }
            }
            Spacer(minLength: 0)

            if canToggleWatchlist {
                Button {
                    guard !toggling else { return }
                    toggling = true
                    Task {
                        await app.watchlist.toggle(item: item)
                        toggling = false
                    }
                } label: {
                    Image(systemName: inWatchlist ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(inWatchlist
                                         ? theme.accent
                                         : (theme.isDark ? Color.white.opacity(0.8) : theme.textSecondary))
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(toggling)
                .help(inWatchlist ? "Remove from Watchlist" : "Add to Watchlist")
                .accessibilityLabel(inWatchlist ? "Remove from Watchlist" : "Add to Watchlist")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(hovering ? (theme.isDark ? Color.white.opacity(0.10) : theme.hover) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}