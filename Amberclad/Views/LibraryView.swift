import SwiftUI
import PlexKit
import DownloadsKit

/// Library browser (PLAN.md §2.3 Library): adaptive poster grid with Plex
/// container paging (both Start and Size required), sort + unwatched filter,
/// plus the Phase 6 client-side "Available Offline" filter and the offline
/// SQLite snapshot source.
struct LibraryView: View {
    let sectionID: Int
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    @State private var items: [PlexMetadata] = []
    @State private var totalSize = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var sort: PlexServerClient.LibrarySort = .title
    @State private var filter: PlexServerClient.LibraryFilter = .all
    /// Phase 6: client-side filter — shows only items with a completed,
    /// playable download on this Mac.
    @State private var offlineOnly = false
    /// Grid-size slider scale (0...1), shared across all library sections
    /// (user request 2026-12-30); same control and metrics as the
    /// Watchlist slider.
    @AppStorage("amberclad.libraryGridScale") private var gridScale: Double = 0.5

    private let pageSize = 60

    private var taskKey: String { "\(sectionID)|\(sort.rawValue)|\(filter.rawValue)" }

    /// The grid feed: server items narrowed by the offline chip.
    private var displayedItems: [PlexMetadata] {
        guard offlineOnly else { return items }
        return items.filter { app.downloads.isDownloaded(ratingKey: $0.ratingKey) }
    }

    var body: some View {
        let section = app.section(id: sectionID)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(section: section)
                controls
                gridContent
            }
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: taskKey) {
            await reload()
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func header(section: PlexSection?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(section?.title ?? "Library")
                .font(.system(size: 26, weight: .heavy))
                .foregroundStyle(theme.textPrimary)
            if !items.isEmpty || totalSize > 0 {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }

    private var subtitle: String {
        let section = app.section(id: sectionID)
        var text = "Showing \(items.count)"
        if totalSize > 0 { text += " of \(totalSize)" }
        if let type = section?.type, type == "show" { text += " shows" }
        else if let type = section?.type, type == "movie" { text += " movies" }
        return text
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: 10) {
            // Filter chips
            HStack(spacing: 6) {
                ForEach(PlexServerClient.LibraryFilter.allCases) { option in
                    Button {
                        filter = option
                    } label: {
                        Text(option.label)
                            .font(.system(size: 12.5, weight: filter == option ? .semibold : .medium))
                            .foregroundStyle(filter == option ? theme.chipSelectedText : theme.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(filter == option ? theme.chipSelected : theme.chip)
                            )
                    }
                    .buttonStyle(.plain)
                }
                // Phase 6: client-side offline filter (not a server filter —
                // the download set is local state).
                Button {
                    offlineOnly.toggle()
                } label: {
                    Text("Available Offline")
                        .font(.system(size: 12.5, weight: offlineOnly ? .semibold : .medium))
                        .foregroundStyle(offlineOnly ? theme.chipSelectedText : theme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Capsule(style: .continuous)
                                .fill(offlineOnly ? theme.chipSelected : theme.chip)
                        )
                }
                .buttonStyle(.plain)
                .help("Show only items downloaded on this Mac")
            }

            Spacer()

            // Sort menu
            Menu {
                ForEach(PlexServerClient.LibrarySort.allCases) { option in
                    Button {
                        sort = option
                    } label: {
                        if sort == option {
                            Label(option.label, systemImage: "checkmark")
                        } else {
                            Text(option.label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Sort")
                        .font(.system(size: 12.5, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Capsule(style: .continuous).fill(theme.chip))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            // Grid-size slider — the Watchlist control (user request
            // 2026-12-30), same metrics and trailing placement.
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
    }

    // MARK: - Content

    @ViewBuilder
    private var gridContent: some View {
        if loading && items.isEmpty {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(0..<18, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 11)
                        .fill(theme.elevated)
                        .aspectRatio(2 / 3, contentMode: .fit)
                }
            }
            .redacted(reason: .placeholder)
        } else if let error, items.isEmpty {
            ErrorStateView(message: error) {
                Task { await reload() }
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if displayedItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "film.stack")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(theme.textTertiary)
                Text("Nothing here yet")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                if filter != .all || offlineOnly {
                    Text(offlineOnly && filter == .all
                         ? "Nothing in this section is downloaded on this Mac yet."
                         : "No items match the current filter.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(displayedItems) { item in
                    // No reload on watch-state toggles (perf option 7,
                    // 2026-12-30): the sync mirror already drives watched
                    // badges and progress, and refetching page 1 dropped
                    // every loaded page while the server state lagged.
                    PosterCard(item: item, width: nil,
                               downloadedBadge: app.downloads.isDownloaded(ratingKey: item.ratingKey)) {
                        app.push(.item(ratingKey: item.ratingKey))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onAppear {
                        if item.id == displayedItems.last?.id {
                            Task { await loadMore() }
                        }
                    }
                }
            }
            if loadingMore {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Spacer()
                }
                .padding(.vertical, 18)
            }
        }
    }

    /// Slider-driven cell sizing (same shape as the Watchlist grid): the
    /// default 0.5 reproduces the former fixed 150–190 pt grid exactly.
    /// Resizing never re-fetches — cell width is not part of the artwork
    /// cache key, and PosterCard's adaptive 570 px budget still covers
    /// 2× at the widest slider cell.
    private var columns: [GridItem] {
        let minimum = 110 + gridScale * 80
        return [GridItem(.adaptive(minimum: minimum, maximum: minimum + 40),
                         spacing: 16, alignment: .top)]
    }

    // MARK: - Loading

    private func reload() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let sectionType = app.section(id: sectionID)?.type
            let page = try await app.serverRequest {
                try await $0.sectionItems(sectionID: sectionID, start: 0, size: pageSize,
                                          sort: sort, filter: filter, sectionType: sectionType)
            }
            items = page.items
            totalSize = page.totalSize
        } catch {
            // Phase 6 (offline): the SQLite mirror of downloaded items
            // keeps this section browsable without the server. Multiple
            // parts of one item collapse to a single card (deduped by
            // ratingKey); paging is meaningless offline, so the feed is
            // whatever the mirror holds.
            if app.isOffline {
                let offline = app.downloads.sectionItems(sectionID: sectionID)
                var seen = Set<String>()
                items = offline.compactMap { record in
                    guard seen.insert(record.ratingKey).inserted else { return nil }
                    return record.snapshot.item
                }
                totalSize = items.count
                self.error = nil
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    private func loadMore() async {
        guard !loading, !loadingMore, items.count < totalSize else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let sectionType = app.section(id: sectionID)?.type
            let page = try await app.serverRequest {
                try await $0.sectionItems(sectionID: sectionID, start: items.count, size: pageSize,
                                          sort: sort, filter: filter, sectionType: sectionType)
            }
            let known = Set(items.map(\.ratingKey))
            items.append(contentsOf: page.items.filter { !known.contains($0.ratingKey) })
            if page.totalSize > 0 { totalSize = page.totalSize }
        } catch {
            // Paging failures are non-fatal; the grid keeps what it has.
        }
    }
}