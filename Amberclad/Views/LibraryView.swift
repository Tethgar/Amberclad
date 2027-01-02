import SwiftUI
import PlexKit
import DownloadsKit

/// Library browser (PLAN.md §2.3 Library): adaptive poster or compact list
/// grid with Plex container paging (both Start and Size required), sort +
/// unwatched chips, the Step 3 server-driven filter popover and collections
/// browse (user-approved #5/#6, 2026-12-31), plus the Phase 6 client-side
/// "Available Offline" filter and the offline SQLite snapshot source.
struct LibraryView: View {
    let sectionID: Int
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    /// Browse mode: the server item feed (narrowed by a `LibraryFilter`) or
    /// the section's collections. Member browse rides on top as `collection`.
    private enum BrowseMode {
        case items(PlexServerClient.LibraryFilter)
        case collections
    }

    @State private var items: [PlexMetadata] = []
    @State private var totalSize = 0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var reloadRequestID = 0
    @State private var pageRequestID = 0
    @State private var error: String?
    @State private var sort: PlexServerClient.LibrarySort = .title
    @State private var mode: BrowseMode = .items(.all)
    /// Non-nil while browsing one collection's members (Step 3); nil shows
    /// the collections grid while in collections mode.
    @State private var collection: PlexMetadata?
    /// Step 3: server-driven filter selections keyed by apply parameter;
    /// composition into query items lives in `PlexLibraryFilterSupport`.
    @State private var selections: [String: PlexLibraryFilterSupport.Selection] = [:]
    /// Step 3: built-in `duplicate=1` toggle (probe-verified movie/show).
    @State private var duplicates = false
    @State private var filterFields: [PlexLibraryFilterField] = []
    @State private var showFilterPopover = false
    /// Phase 6: client-side filter — shows only items with a completed,
    /// playable download on this Mac.
    @State private var offlineOnly = false
    /// Grid-size slider scale (0...1), shared across all library sections
    /// (user request 2026-12-30); same @AppStorage key as the Watchlist
    /// slider.
    @AppStorage("amberclad.libraryGridScale") private var gridScale: Double = 0.5
    /// Step 3 view types (user-approved #6): poster grid or compact list.
    @AppStorage("amberclad.libraryViewStyle") private var viewStyle: String = "grid"

    private let pageSize = 60

    private var itemFilter: PlexServerClient.LibraryFilter {
        if case .items(let filter) = mode { return filter }
        return .all
    }

    private var inCollectionsGrid: Bool {
        if case .collections = mode { return true }
        return false
    }

    private var inCollectionsBrowse: Bool { collection != nil }

    /// Anything that swaps the feed away from the plain item grid — the
    /// sort/filter/offline controls hide and the collections/member feeds
    /// run instead.
    private var isCollectionsFeed: Bool { inCollectionsGrid || inCollectionsBrowse }

    private var taskKey: String {
        let modeKey: String
        switch mode {
        case .items(let filter): modeKey = "items|\(filter.rawValue)"
        case .collections: modeKey = "collections"
        }
        return "\(sectionID)|\(sort.rawValue)|\(modeKey)|\(filterSignature)|\(collection?.ratingKey ?? "-")"
    }

    /// Stable signature of the applied server filters + duplicates toggle —
    /// drives reloads without leaking dictionary ordering.
    private var filterSignature: String {
        var parts: [String] = []
        for selection in selections.values.sorted(by: { $0.field.filter < $1.field.filter })
        where selection.enabled {
            parts.append("\(selection.field.filter)=\(selection.tokens.joined(separator: ","))")
        }
        if duplicates {
            let (name, value) = PlexLibraryFilterSupport.duplicatesQuery
            parts.append("\(name)=\(value)")
        }
        return parts.joined(separator: "&")
    }

    /// The feed: server items narrowed by the offline chip (items mode only —
    /// collections/member feeds are not download-mirror backed).
    private var displayedItems: [PlexMetadata] {
        guard offlineOnly, !isCollectionsFeed else { return items }
        return items.filter { app.downloads.isDownloaded(ratingKey: $0.ratingKey) }
    }

    /// Applied server filters + duplicates as section query items. Sorted by
    /// field parameter so the request (and any log of it) is deterministic
    /// regardless of dictionary ordering.
    private var appliedFilterQuery: [(String, String)] {
        var query = PlexLibraryFilterSupport.applyQuery(
            selections.values.sorted { $0.field.filter < $1.field.filter })
        if duplicates {
            let (name, value) = PlexLibraryFilterSupport.duplicatesQuery
            query.append((name, value))
        }
        return query
    }

    var body: some View {
        let section = app.section(id: sectionID)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(section: section)
                controls
                content
            }
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: taskKey) {
            await reload()
        }
        .task(id: sectionID) {
            await loadFilterFields()
        }
        .onChange(of: showFilterPopover) { _, isOpen in
            // Retry the field list when the popover opens after a failed or
            // offline first attempt.
            if isOpen, filterFields.isEmpty {
                Task { await loadFilterFields() }
            }
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func header(section: PlexSection?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if inCollectionsBrowse {
                Button {
                    collection = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Collections")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            Text(collection?.title ?? section?.title ?? "Library")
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
        if inCollectionsBrowse {
            var text = "Showing \(items.count)"
            if totalSize > items.count { text += " of \(totalSize)" }
            if let title = collection?.title { text += " in \(title)" }
            return text
        }
        if inCollectionsGrid {
            return "\(items.count) collection\(items.count == 1 ? "" : "s")"
        }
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
            // Browse-mode + Phase 6 filter chips
            HStack(spacing: 6) {
                ForEach(PlexServerClient.LibraryFilter.allCases) { option in
                    chipButton(label: option.label,
                               selected: !isCollectionsFeed && itemFilter == option) {
                        collection = nil
                        mode = .items(option)
                    }
                }
                chipButton(label: "Collections", selected: isCollectionsFeed) {
                    collection = nil
                    mode = .collections
                }
                if !isCollectionsFeed {
                    chipButton(label: "Available Offline", selected: offlineOnly) {
                        offlineOnly.toggle()
                    }
                    .help("Show only items downloaded on this Mac")
                }
            }

            // Step 3: server-driven filters (item feeds only).
            if !isCollectionsFeed {
                filtersButton
            }

            Spacer()

            if !isCollectionsFeed {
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

                // Step 3 view types: grid vs list (user-approved #6).
                HStack(spacing: 2) {
                    viewStyleButton(style: "grid", symbol: "square.grid.2x2")
                    viewStyleButton(style: "list", symbol: "list.bullet")
                }
                .padding(3)
                .background(Capsule(style: .continuous).fill(theme.chip))

                // Grid-size slider — the Watchlist control (user request
                // 2026-12-30), same metrics and trailing placement; grid
                // style only.
                if viewStyle == "grid" {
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
        }
    }

    private func chipButton(label: String, selected: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? theme.chipSelectedText : theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule(style: .continuous)
                        .fill(selected ? theme.chipSelected : theme.chip)
                )
        }
        .buttonStyle(.plain)
    }

    private func viewStyleButton(style: String, symbol: String) -> some View {
        Button {
            viewStyle = style
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(viewStyle == style ? theme.chipSelectedText : theme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(viewStyle == style ? theme.chipSelected : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(style == "grid" ? "Grid view" : "List view")
    }

    // MARK: - Filter popover (Step 3)

    private var filtersButton: some View {
        Button {
            showFilterPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 12, weight: .semibold))
                Text("Filters")
                    .font(.system(size: 12.5, weight: .medium))
                if activeFilterCount > 0 {
                    Text("\(activeFilterCount)")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(theme.chipSelectedText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule(style: .continuous).fill(theme.accent))
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(theme.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule(style: .continuous).fill(theme.chip))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showFilterPopover, arrowEdge: .bottom) {
            LibraryFilterPopover(
                fields: popoverFields,
                selections: $selections,
                duplicates: $duplicates,
                allowsDuplicates: allowsDuplicates,
                onClearAll: clearFilters)
        }
    }

    private var activeFilterCount: Int {
        selections.values.filter(\.enabled).count + (duplicates ? 1 : 0)
    }

    /// Fields the popover offers: the All/Unwatched chips already own the
    /// watch-state booleans (the shows chip maps to `unwatchedLeaves`), so
    /// those rows are suppressed here.
    private var popoverFields: [PlexLibraryFilterField] {
        filterFields.filter { !["unwatched", "unwatchedLeaves"].contains($0.filter) }
    }

    /// `duplicate=1` is probe-verified on the Movies and TV sections only
    /// (2026-12-31); other section types don't offer the row.
    private var allowsDuplicates: Bool {
        guard let type = app.section(id: sectionID)?.type else { return false }
        return type == "movie" || type == "show"
    }

    private func clearFilters() {
        selections = [:]
        duplicates = false
    }

    /// Server-driven field list, fetched once per section. Failure is
    /// silent: the popover still offers the built-in Duplicates row (and
    /// retries when it next opens).
    private func loadFilterFields() async {
        guard filterFields.isEmpty else { return }
        let fields = try? await app.serverRequest({
            try await $0.libraryFilterFields(sectionID: sectionID)
        })
        if let fields {
            filterFields = fields
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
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
            emptyState
        } else if inCollectionsGrid && !inCollectionsBrowse {
            // Collections browse: poster cards; tap drills into members.
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(displayedItems) { row in
                    CollectionCard(item: row) {
                        collection = row
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if viewStyle == "list" {
            listContent
        } else {
            posterGrid
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: emptySymbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(theme.textTertiary)
            Text(emptyTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            if let emptyHint {
                Text(emptyHint)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    private var emptySymbol: String {
        if inCollectionsBrowse { return "tray" }
        if inCollectionsGrid { return "rectangle.stack" }
        return "film.stack"
    }

    private var emptyTitle: String {
        if inCollectionsBrowse { return "Empty collection" }
        if inCollectionsGrid { return "No collections yet" }
        return "Nothing here yet"
    }

    private var emptyHint: String? {
        if inCollectionsGrid {
            return "Automatic collections appear after a library metadata refresh; collections created in Plex show up here."
        }
        if inCollectionsBrowse { return nil }
        if offlineOnly && itemFilter == .all && filterSignature.isEmpty {
            return "Nothing in this section is downloaded on this Mac yet."
        }
        if itemFilter != .all || offlineOnly || !filterSignature.isEmpty {
            return "No items match the current filter."
        }
        return nil
    }

    /// Poster grid (item feeds and collection members).
    @ViewBuilder
    private var posterGrid: some View {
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

    /// Compact list rows (Step 3 view types): same feed, paging, tap and
    /// context-menu behavior as the poster grid.
    @ViewBuilder
    private var listContent: some View {
        LazyVStack(spacing: 2) {
            ForEach(displayedItems) { item in
                LibraryListRow(item: item,
                               downloaded: app.downloads.isDownloaded(ratingKey: item.ratingKey)) {
                    app.push(.item(ratingKey: item.ratingKey))
                }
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
        reloadRequestID += 1
        let request = reloadRequestID
        // A reload supersedes any older pagination response.
        pageRequestID += 1
        loadingMore = false
        let requestKey = taskKey
        let collectionKey = collection?.ratingKey
        let collectionsGrid = inCollectionsGrid
        loading = true
        error = nil
        defer {
            if request == reloadRequestID { loading = false }
        }
        do {
            if let collectionKey {
                let page = try await app.serverRequest {
                    try await $0.collectionItems(ratingKey: collectionKey,
                                                 start: 0, size: pageSize)
                }
                guard !Task.isCancelled, request == reloadRequestID,
                      requestKey == taskKey, collection?.ratingKey == collectionKey else { return }
                items = page.items
                totalSize = page.totalSize
                return
            }
            if collectionsGrid {
                let rows = try await app.serverRequest {
                    try await $0.sectionCollections(sectionID: sectionID)
                }
                guard !Task.isCancelled, request == reloadRequestID,
                      requestKey == taskKey, inCollectionsGrid == collectionsGrid else { return }
                items = rows
                totalSize = rows.count
                return
            }
            let sectionType = app.section(id: sectionID)?.type
            let extra = appliedFilterQuery
            let page = try await app.serverRequest {
                try await $0.sectionItems(sectionID: sectionID, start: 0, size: pageSize,
                                          sort: sort, filter: itemFilter,
                                          sectionType: sectionType, extraQuery: extra)
            }
            guard !Task.isCancelled, request == reloadRequestID, requestKey == taskKey else { return }
            items = page.items
            totalSize = page.totalSize
        } catch {
            guard !Task.isCancelled, request == reloadRequestID, requestKey == taskKey else { return }
            // Phase 6 (offline): the SQLite mirror of downloaded items
            // keeps this section browsable without the server. Multiple
            // parts of one item collapse to a single card (deduped by
            // ratingKey); paging is meaningless offline, so the feed is
            // whatever the mirror holds. Collections have no mirror.
            if app.isOffline, !isCollectionsFeed {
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
        // The collections grid fetches in one page; members and item feeds
        // page like before.
        guard collection != nil || !inCollectionsGrid else { return }
        pageRequestID += 1
        let request = pageRequestID
        let requestKey = taskKey
        let collectionKey = collection?.ratingKey
        let start = items.count
        loadingMore = true
        defer {
            if request == pageRequestID { loadingMore = false }
        }
        do {
            if let collectionKey {
                let page = try await app.serverRequest {
                    try await $0.collectionItems(ratingKey: collectionKey,
                                                 start: start, size: pageSize)
                }
                guard !Task.isCancelled, request == pageRequestID,
                      requestKey == taskKey, collection?.ratingKey == collectionKey else { return }
                appendPage(page.items, serverTotal: page.totalSize)
            } else {
                let sectionType = app.section(id: sectionID)?.type
                let extra = appliedFilterQuery
                let page = try await app.serverRequest {
                    try await $0.sectionItems(sectionID: sectionID, start: start,
                                              size: pageSize, sort: sort,
                                              filter: itemFilter, sectionType: sectionType,
                                              extraQuery: extra)
                }
                guard !Task.isCancelled, request == pageRequestID, requestKey == taskKey else { return }
                appendPage(page.items, serverTotal: page.totalSize)
            }
        } catch {
            // Paging failures are non-fatal; the grid keeps what it has.
        }
    }

    private func appendPage(_ newItems: [PlexMetadata], serverTotal: Int) {
        let known = Set(items.map(\.ratingKey))
        items.append(contentsOf: newItems.filter { !known.contains($0.ratingKey) })
        if serverTotal > 0 { totalSize = serverTotal }
    }
}

/// Compact list row (Step 3 view types, user-approved #6): poster thumb,
/// title and meta line — same tap and context-menu behavior as
/// `PosterCard`.
private struct LibraryListRow: View {
    let item: PlexMetadata
    var downloaded: Bool = false
    var onOpen: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                RemoteImage(path: item.thumb, maxPixel: 140)
                    .frame(width: 36, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.title ?? "Untitled")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                        if downloaded {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    if let meta = Format.metaLine(item) {
                        Text(meta)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(hovering ? theme.chip : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .itemContextMenu(item, onOpen: onOpen)
        .help(item.title ?? "")
    }
}

/// Poster card for a collection row (Step 3 collections browse): 2:3
/// artwork, title and member count; tap drills into members.
private struct CollectionCard: View {
    let item: PlexMetadata
    var onOpen: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                RemoteImage(path: item.thumb, maxPixel: 570)
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .scaleEffect(hovering ? 1.012 : 1)
                Text(item.title ?? "Untitled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                if let count = item.childCount {
                    Text("\(count) item\(count == 1 ? "" : "s")")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .onHover { hovering = $0 }
        .help(item.title ?? "")
    }
}