import SwiftUI
import PlexKit

/// Account watchlist (PLAN.md §2.3 Watchlist): Plex Discover account list
/// matched against the active server's movie/show library by `plex://` GUID.
/// Items absent from the active server remain visible with a muted badge and
/// can only be removed; cached rows stay readable offline.
struct WatchlistView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var sort: PlexWatchlistSort = .addedAt
    @State private var ascending = false
    @AppStorage("amberclad.watchlistGridScale") private var gridScale: Double = 0.5

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                controls
                if let notice = app.watchlist.offlineNotice {
                    offlineBanner(notice)
                }
                content
            }
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            await app.watchlist.loadIfNeeded()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Watchlist")
                    .font(.system(size: 26, weight: .heavy))
                    .foregroundStyle(theme.textPrimary)
                if app.watchlist.loaded || app.watchlist.totalCount > 0 {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            Spacer(minLength: 12)
            Button {
                Task { await app.watchlist.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(HoverButtonStyle(theme: theme, radius: 9, hoverFill: theme.hover))
            .foregroundStyle(theme.textSecondary)
            .disabled(app.watchlist.loading)
            .help("Refresh the Watchlist")
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(PlexWatchlistSort.allCases) { option in
                    Button {
                        if sort == option {
                            ascending.toggle()
                        } else {
                            sort = option
                            ascending = option.defaultAscending
                        }
                    } label: {
                        Text(option.label + (sort == option
                            ? (ascending ? "  ↑" : "  ↓")
                            : ""))
                    }
                }
            } label: {
                Text("By \(sort.label) \(ascending ? "↑" : "↓")")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Sort Watchlist — choose the active sort again to reverse direction")

            if app.watchlist.loaded || app.watchlist.totalCount > 0 {
                Text("\(app.watchlist.totalCount)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule(style: .continuous).fill(theme.chip))
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Slider(value: $gridScale, in: 0...1)
                    .controlSize(.small)
                    .tint(theme.textSecondary)
                    .frame(width: 110)
                    .accessibilityLabel("Grid size")
                Image(systemName: "square.grid.3x3.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
            .help("Grid size")
        }
        .padding(.top, 2)
    }

    private var subtitle: String {
        let count = app.watchlist.totalCount
        let noun = count == 1 ? "item" : "items"
        return "\(count) \(noun)"
    }

    private func offlineBanner(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.warning)
            Text(notice)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(theme.warning.opacity(0.12))
        )
    }

    @ViewBuilder
    private var content: some View {
        if app.watchlist.items.isEmpty, app.watchlist.errorMessage == nil,
           app.watchlist.loading || !app.watchlist.loaded {
            skeleton
        } else if let error = app.watchlist.errorMessage, app.watchlist.items.isEmpty {
            ErrorStateView(message: error) {
                Task { await app.watchlist.refresh() }
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if app.watchlist.items.isEmpty {
            emptyState
        } else {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(sortedItems) { entry in
                    WatchlistCard(entry: entry)
                }
            }
        }
    }

    private var columns: [GridItem] {
        let minimum = 110 + gridScale * 80
        return [GridItem(.adaptive(minimum: minimum, maximum: minimum + 60),
                         spacing: 16, alignment: .top)]
    }

    /// Client-side sort over the fully loaded watchlist via the shared pure
    /// PlexKit sort helper (input order = provider watchlisted-at descending).
    private var sortedItems: [WatchlistEntry] {
        let entries = app.watchlist.items
        let sortedKeys = PlexWatchlistSort.sorted(entries.map(\.item), by: sort,
                                                  ascending: ascending).map(\.ratingKey)
        var order: [String: Int] = [:]
        for (index, key) in sortedKeys.enumerated() where order[key] == nil {
            order[key] = index
        }
        return entries.enumerated().sorted { lhs, rhs in
            let left = order[lhs.element.item.ratingKey] ?? lhs.offset
            let right = order[rhs.element.item.ratingKey] ?? rhs.offset
            if left == right { return lhs.offset < rhs.offset }
            return left < right
        }.map(\.element)
    }

    private var skeleton: some View {
        LazyVGrid(columns: columns, spacing: 20) {
            ForEach(0..<12, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 7) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(theme.elevated)
                        .aspectRatio(2 / 3, contentMode: .fit)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(theme.elevated)
                        .frame(width: 110, height: 13)
                }
            }
        }
        .redacted(reason: .placeholder)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bookmark")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(theme.textTertiary)
            Text("Your Watchlist is empty")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Text("Add movies and shows from their detail pages to see them here.")
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }
}

/// Poster card for one account watchlist row. On-server items open the normal
/// detail page; unmatched items stay visible with a muted badge and only
/// support removal. Context menu removes from the watchlist.
private struct WatchlistCard: View {
    let entry: WatchlistEntry
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var item: PlexMetadata { entry.item }
    private var canOpen: Bool { entry.isOnServer && entry.serverRatingKey != nil }
    private var isNotOnServer: Bool {
        if case .notOnServer = entry.availability { return true }
        return false
    }
    private var isUnknownMatch: Bool {
        if case .unknown = entry.availability { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                if let key = entry.serverRatingKey, entry.isOnServer {
                    app.push(.item(ratingKey: key))
                }
            } label: {
                ZStack {
                    RemoteImage(path: item.thumb)
                        .aspectRatio(2 / 3, contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(theme.hairline, lineWidth: 1)
                        )
                        .opacity(isNotOnServer ? 0.72 : 1)
                    if isNotOnServer || isUnknownMatch {
                        VStack {
                            Spacer()
                            HStack {
                                Text(isNotOnServer ? "Not on this server" : "Match unknown")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(.black.opacity(0.62)))
                                    .padding(6)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    if hovering && canOpen {
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 42, height: 42)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            )
                            .transition(.opacity)
                    }
                }
                .scaleEffect(hovering && canOpen ? 1.012 : 1)
                .animation(.easeOut(duration: 0.16), value: hovering)
            }
            .buttonStyle(.plain)
            .disabled(!canOpen)
            .onHover { hovering = $0 }
            .help(isNotOnServer
                  ? "This title is not in your Plex library on this server"
                  : (isUnknownMatch
                     ? "Server match unavailable — reconnect to check availability"
                     : (item.title ?? "")))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title ?? "Untitled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                if let meta = cardMeta {
                    Text(meta)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if canOpen {
                Button {
                    if let key = entry.serverRatingKey {
                        app.push(.item(ratingKey: key))
                    }
                } label: {
                    Label("Go to Title", systemImage: "info.circle")
                }
                Divider()
            }
            Button(role: .destructive) {
                Task { await app.watchlist.remove(entry: entry) }
            } label: {
                Label("Remove from Watchlist", systemImage: "bookmark.slash")
            }
        }
    }

    private var cardMeta: String? {
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        if let type = item.type { parts.append(type == "show" ? "TV Series" : "Movie") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
