import SwiftUI
import PlexKit

/// Home (PLAN.md §2.3): Continue Watching first, then promoted hubs in server
/// order. Data lives in `AppState` so navigating away and back is instant.
struct HomeView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // Phase 6: offline state card — the home hubs need the
                // server, but downloads and the last-synced state remain.
                if app.isOffline {
                    offlineCard
                }
                if app.homeLoading && app.homeHubs.isEmpty && app.continueWatching.isEmpty {
                    HomeSkeleton()
                        .padding(.horizontal, SoftScrollEdges.defaultFadeWidth)
                } else if let error = app.homeError, app.homeHubs.isEmpty, app.continueWatching.isEmpty {
                    ErrorStateView(message: error) {
                        Task { await app.loadHome() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 320)
                    .padding(.horizontal, SoftScrollEdges.defaultFadeWidth)
                } else {
                    if !app.continueWatching.isEmpty {
                        HubSection(title: "Continue Watching", titleInset: SoftScrollEdges.defaultFadeWidth) {
                            horizontalRow(items: app.continueWatching, isLandscape: true)
                        }
                    }
                    ForEach(filteredHubs) { hub in
                        if let items = hub.items, !items.isEmpty {
                            let isTVRecentlyAdded = hub.hubIdentifier?.hasPrefix("tv.recentlyadded") ?? false
                            HubSection(title: hub.title ?? "From your libraries", titleInset: SoftScrollEdges.defaultFadeWidth) {
                                horizontalRow(
                                    items: isTVRecentlyAdded ? PlexHomeShelfPolicy.seriesDeduped(items) : items,
                                    isLandscape: false,
                                    tvPosterStyle: isTVRecentlyAdded
                                )
                            }
                        }
                    }
                    if app.homeHubs.isEmpty && app.continueWatching.isEmpty && !app.homeLoading {
                        Text("This library is empty.")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: .infinity, minHeight: 200)
                            .padding(.horizontal, SoftScrollEdges.defaultFadeWidth)
                    }
                }
            }
            .padding(.top, 44)
            .padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .refreshable {
            await app.loadHome()
        }
    }

    /// Phase 6 (Step 13): compact offline banner. Home hubs are server-fed;
    /// downloads keep playing and the library pages fall back to their
    /// SQLite snapshots (Library/Detail), so the message points there.
    private var offlineCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Offline")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text("Home shelves need the server. Downloaded items keep playing, and the library pages use their saved copies.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(theme.warning.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(theme.warning.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, SoftScrollEdges.defaultFadeWidth)
    }

    /// The Continue Watching row already renders in-progress items, so the
    /// promoted `home.continue` hub is dropped; music hubs and playlists are
    /// out of scope until their phases land (PLAN §2.6). User decision
    /// 2026-12-28: the `home.ondeck` hub is also suppressed on Home because
    /// Plex repeats the same in-progress items active in Continue Watching
    /// (data stays loaded for the playback Up Next fallback).
    private var filteredHubs: [PlexHubItem] {
        let hubs = app.homeHubs.filter { hub in
            if let identifier = hub.hubIdentifier {
                if identifier.hasPrefix("home.continue") { return false }
                if identifier.hasPrefix("home.ondeck") { return false }
                if identifier.hasPrefix("music.") { return false }
                if identifier.hasPrefix("home.playlists") { return false }
            }
            if let type = hub.type, ["album", "track", "artist", "photo", "photoalbum"].contains(type) {
                return false
            }
            return true
        }
        return hubs.enumerated().sorted { lhs, rhs in
            let left = PlexHomeShelfPolicy.homeHubRank(lhs.element)
            let right = PlexHomeShelfPolicy.homeHubRank(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    /// Meta line for a Recently Added in TV Shows card (user decision
    /// 2026-12-28: same poster styling as Recently Added in Movies). The
    /// card item itself is the series (`seriesCardItem`); this describes the
    /// newly added episode/season.
    private func tvPosterMeta(for item: PlexMetadata) -> String? {
        switch item.type {
        case "episode":
            var parts: [String] = []
            if let code = item.episodeCode { parts.append(code) }
            if let duration = Format.duration(item.duration) { parts.append(duration) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case "season":
            return item.parentTitle == nil ? nil : item.title
        default:
            return nil
        }
    }

    @ViewBuilder
    private func horizontalRow(items: [PlexMetadata], isLandscape: Bool, tvPosterStyle: Bool = false) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(items) { item in
                    // Episode hubs (On Deck, up-next shelves) carry 16:9 thumbs;
                    // the 2:3 poster frame would fill-crop them into zoomed
                    // slices, so episodes get the landscape card — except in
                    // Recently Added in TV Shows, which presents series posters.
                    if tvPosterStyle {
                        let series = item.seriesCardItem
                        PosterCard(
                            item: series,
                            width: 150,
                            displayMeta: tvPosterMeta(for: item),
                            onWatchStateChange: { await app.loadHome() }
                        ) {
                            app.push(.item(ratingKey: series.ratingKey))
                        }
                    } else if isLandscape || item.type == "episode" {
                        ContinueCard(item: item, onWatchStateChange: { await app.loadHome() }) {
                            app.push(.item(ratingKey: item.ratingKey))
                        }
                    } else {
                        PosterCard(item: item, width: 150, onWatchStateChange: { await app.loadHome() }) {
                            app.push(.item(ratingKey: item.ratingKey))
                        }
                    }
                }
            }
            // Match the page gutter on both sides so the leading persistent
            // fade sits over empty space at rest and reveals only when scrolled.
            .padding(.horizontal, SoftScrollEdges.defaultFadeWidth)
            .padding(.bottom, 2)
        }
        .softHorizontalScrollEdges()
    }
}