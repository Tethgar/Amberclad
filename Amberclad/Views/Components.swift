import AppKit
import SwiftUI
import Foundation
import PlexKit

/// Display formatting helpers shared across views.
enum Format {
    /// "2h 18m" / "48m" from milliseconds.
    static func duration(_ milliseconds: Int?) -> String? {
        guard let ms = milliseconds, ms > 0 else { return nil }
        let totalMinutes = ms / 60_000
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    /// "Show · S2 E4 · 42m" for episodes; "2024 · PG-13 · 2h 18m" for movies.
    static func metaLine(_ item: PlexMetadata) -> String? {
        var parts: [String] = []
        switch item.type {
        case "episode":
            if let show = item.grandparentTitle { parts.append(show) }
            if let code = item.episodeCode { parts.append(code) }
        default:
            if let year = item.year { parts.append(String(year)) }
            if let rating = item.contentRating, !rating.isEmpty { parts.append(rating) }
        }
        if let text = duration(item.duration) { parts.append(text) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func resolutionChip(_ media: PlexMedia?) -> String? {
        guard let height = media?.height else { return nil }
        if height >= 2160 { return "4K" }
        if height >= 1440 { return "1440p" }
        if height >= 1080 { return "1080p" }
        if height >= 720 { return "720p" }
        return nil
    }

    static func dynamicRangeChip(_ media: PlexMedia?) -> String? {
        let raw = (media?.videoDynamicRangeType ?? media?.videoDynamicRange ?? "").lowercased()
        if raw.contains("dolby") { return "Dolby Vision" }
        if raw.contains("hlg") { return "HLG" }
        if raw.contains("hdr") { return "HDR10" }
        return nil
    }

    static func audioChip(_ media: PlexMedia?) -> String? {
        guard let codec = media?.audioCodec, !codec.isEmpty else { return nil }
        var text = codec.uppercased()
        if let channels = media?.audioChannels, channels > 0 {
            text += " · \(channels)"
        }
        return text
    }

    static func fileSize(_ bytes: Int64?) -> String? {
        guard let bytes, bytes > 0 else { return nil }
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }

    static func starRating(_ item: PlexMetadata) -> Double? {
        item.audienceRating ?? item.userRating ?? item.rating
    }
}

/// Section header used by Home shelves.
struct HubSection<Content: View>: View {
    let title: String
    var titleLeadingInset: CGFloat = 0
    var titleTrailingInset: CGFloat = 0
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(theme.textPrimary)
                .padding(.leading, titleLeadingInset)
                .padding(.trailing, titleTrailingInset)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Artwork view fed by the token-header image loader (no token in URLs).
struct RemoteImage: View {
    let path: String?
    /// `.posterSafe` never fill-crops portrait artwork (2:3 posters) into a
    /// landscape frame — that produces the zoomed-slice rendering ruled out
    /// in Phase 1. Portrait sources instead get the poster fitted over a
    /// blurred, enlarged copy of itself; landscape/square sources are
    /// cover-cropped as usual. Default `false` keeps poster frames cropping.
    var posterSafe: Bool = false
    /// Pixel budget (perf option 1, 2026-12-30): callers pass ≈2–3× the
    /// cell's point size; the loader size-qualifies server URLs and
    /// downsamples locally, so grid cells never fetch full-resolution
    /// originals. Nil keeps the legacy full-size path (player, avatars).
    var maxPixel: Int? = nil
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var data: Data?

    private var taskKey: String {
        "\(path ?? "")|\(app.activeServer?.id ?? "")|\(app.activeProfileID ?? "")|\(app.activeBaseURL?.absoluteString ?? "")|\(maxPixel ?? 0)"
    }

    var body: some View {
        Group {
            if let data, let image = NSImage(data: data) {
                let size = image.size
                if posterSafe, size.width > 0, size.height > size.width * 1.15 {
                    // GeometryReader pins this branch to exactly the proposed
                    // size. The fill (cover) layer's own size for a portrait
                    // source in a landscape frame exceeds the proposal in
                    // height (225×338 poster → 300×450.67 in a 300-wide 16:9
                    // frame), and `.clipped()` clips drawing but not layout —
                    // that oversized report stretched the card's ZStack and
                    // pushed the title/progress overlay out of the visible
                    // card. posterSafe is only used inside fixed-frame cards
                    // (ContinueCard), so the proposal is always bounded.
                    GeometryReader { proxy in
                        ZStack {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .clipped()
                                .scaleEffect(1.2)
                                .blur(radius: 22)
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .clipped()
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            } else {
                placeholder("photo")
            }
        }
        .task(id: taskKey) {
            let requestKey = taskKey
            data = nil
            let loaded = await app.artworkData(path: path, maxPixel: maxPixel)
            guard !Task.isCancelled, requestKey == taskKey else { return }
            data = loaded
        }
    }

    private func placeholder(_ symbol: String) -> some View {
        Rectangle()
            .fill(theme.elevated)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(theme.textTertiary)
            )
    }
}

/// Thin accent progress bar used on cards and episode rows.
struct ProgressBar: View {
    var fraction: Double
    var height: CGFloat = 3
    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.textTertiary.opacity(0.35))
                Capsule().fill(theme.accent).frame(width: proxy.size.width * fraction)
            }
        }
        .frame(height: height)
    }
}

/// 2:3 poster card for library grids and Home shelves. Pass `width: nil` to
/// fill the available width (adaptive grid cells).
struct PosterCard: View {
    let item: PlexMetadata
    var width: CGFloat? = 150
    /// Optional meta-line override for shelves whose card item is a series
    /// container summarizing a child (Home's Recently Added in TV Shows);
    /// nil keeps the item's own meta line.
    var displayMeta: String? = nil
    /// Phase 6 (offline): corner chip when the item has a completed,
    /// playable download on this Mac. Callers (Library/Detail) pass the
    /// coordinator's `isDownloaded(ratingKey:)`.
    var downloadedBadge: Bool = false
    var onOpen: () -> Void = {}
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        if let width {
            card.frame(width: width)
        } else {
            card.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var card: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: onOpen) {
                ZStack {
                    RemoteImage(path: item.thumb,
                                maxPixel: Int(Double(width ?? 190) * 3))
                        .aspectRatio(2 / 3, contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(theme.hairline, lineWidth: 1)
                        )
                    if let fraction = app.progressFraction(item) {
                        VStack {
                            Spacer()
                            ProgressBar(fraction: fraction)
                        }
                        .padding(6)
                    }
                    if downloadedBadge {
                        VStack {
                            HStack {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 11))
                                    Text("Offline")
                                        .font(.system(size: 9.5, weight: .semibold))
                                }
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2.5)
                                .background(
                                    Capsule().fill(.black.opacity(0.55))
                                )
                                .padding(5)
                                Spacer()
                            }
                            Spacer()
                        }
                    }
                    if app.isWatched(item) {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(theme.success)
                                    .shadow(color: .black.opacity(0.5), radius: 3)
                                    .padding(6)
                            }
                            Spacer()
                        }
                    }
                    if hovering {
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
                .scaleEffect(hovering ? 1.012 : 1)
                .animation(.easeOut(duration: 0.16), value: hovering)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title ?? "Untitled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                if let meta = displayMeta ?? Format.metaLine(item) {
                    Text(meta)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .contentShape(Rectangle())
        .itemContextMenu(item, onOpen: onOpen)
        .help(item.title ?? "")
    }
}

/// Shared right-click menu for browse cards (`PosterCard` and the library
/// list rows): title navigation, watchlist toggle, play/resume and
/// watch-state marking. Extracted verbatim from PosterCard's inline menu
/// when the Step 3 list view needed the same actions (2026-12-31).
private struct ItemContextMenu: ViewModifier {
    let item: PlexMetadata
    let onOpen: () -> Void
    @Environment(AppState.self) private var app

    func body(content: Content) -> some View {
        content.contextMenu {
            Button {
                onOpen()
            } label: {
                Label("Go to Title", systemImage: "info.circle")
            }
            if item.type == "movie" || item.type == "show",
               PlexWatchlistClient.discoverKey(for: item) != nil {
                let inWatchlist = app.watchlist.isInWatchlist(item)
                Button {
                    Task { await app.watchlist.toggle(item: item) }
                } label: {
                    Label(inWatchlist ? "Remove from Watchlist" : "Add to Watchlist",
                          systemImage: inWatchlist ? "bookmark.fill" : "bookmark")
                }
            }
            if item.type != "show" && item.type != "season" {
                Button {
                    app.play(ratingKey: item.ratingKey)
                } label: {
                    Label(app.progressFraction(item) == nil ? "Play" : "Resume", systemImage: "play.fill")
                }
            }
            if item.type != "show" && item.type != "season" {
                Divider()
                Button {
                    app.setWatched(ratingKey: item.ratingKey, watched: !app.isWatched(item), item: item)
                } label: {
                    Label(app.isWatched(item) ? "Mark Unwatched" : "Mark Watched",
                          systemImage: app.isWatched(item) ? "arrow.counterclockwise" : "checkmark.circle")
                }
            }
            if item.type == "show" || item.type == "season" {
                let noun = item.type == "show" ? "Show" : "Season"
                Divider()
                Button {
                    app.setWatched(container: item, watched: true)
                } label: {
                    Label("Mark \(noun) Watched", systemImage: "checkmark.circle")
                }
                Button {
                    app.setWatched(container: item, watched: false)
                } label: {
                    Label("Mark \(noun) Unwatched", systemImage: "arrow.counterclockwise")
                }
            }
        }
    }
}

extension View {
    /// Attaches the shared browse-card context menu (see `ItemContextMenu`).
    func itemContextMenu(_ item: PlexMetadata, onOpen: @escaping () -> Void) -> some View {
        modifier(ItemContextMenu(item: item, onOpen: onOpen))
    }
}

/// 16:9 continue-watching card with progress, remaining time and episode code.
struct ContinueCard: View {
    let item: PlexMetadata
    var onOpen: () -> Void = {}
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .bottomLeading) {
                // posterSafe: items whose only artwork is a 2:3 poster (no
                // server `art`) get the poster fitted over a blurred copy —
                // never a fill-crop zoom slice (Phase 1 ruling; live case:
                // Ray Gunn, the CW fixture without backdrop art).
                RemoteImage(path: item.art ?? item.thumb, posterSafe: true, maxPixel: 600)
                    // `.fit` (not `.fill`): the card width is pinned below, so
                    // a width-driven ratio is proposal-height-proof. `.fill` is
                    // height-driven and blows up to any unbounded row proposal
                    // (the CW row proposes a viewport-sized height).
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.hairline, lineWidth: 1)
                    )

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.45),
                        .init(color: .black.opacity(0.72), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if hovering {
                    Circle()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: 46, height: 46)
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        )
                        .position(x: 150, y: 76)
                }

                if let remaining = app.remainingText(item) {
                    VStack {
                        HStack {
                            Spacer()
                            Text(remaining)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.black.opacity(0.7)))
                                .padding(8)
                        }
                        Spacer()
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title ?? "Untitled")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let line = item.episodeLine ?? item.year.map({ String($0) }) {
                        Text(line)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .padding(10)

                if let fraction = app.progressFraction(item) {
                    VStack {
                        Spacer()
                        ProgressBar(fraction: fraction, height: 3)
                    }
                }
            }
            // Keep the watched-status bar inside the card silhouette: the
            // progress overlay sits at the bottom edge and must follow the
            // rounded corners like the artwork and gradient do.
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        // Pin both dimensions: without the explicit height the ZStack inherits
        // the row's (unbounded) height proposal through the flexible Spacer in
        // the progress overlay and the posterSafe fit-image, producing
        // 800×450+ cards in the Continue Watching row.
        .frame(width: 300, height: 300 * 9 / 16)
        .scaleEffect(hovering ? 1.012 : 1)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .onHover { hovering = $0 }
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                app.play(ratingKey: item.ratingKey)
            } label: {
                Label("Resume", systemImage: "play.fill")
            }
            if item.type == "episode", let showKey = item.grandparentRatingKey {
                Button {
                    app.push(.item(ratingKey: showKey))
                } label: {
                    Label("Go to Show", systemImage: "tv")
                }
            }
            Divider()
            Button {
                app.setWatched(ratingKey: item.ratingKey, watched: true, item: item) {
                    // Perf option 7 (2026-12-30): patch this row out of the
                    // Continue Watching shelf instead of refetching every Home
                    // hub; the next loadHome reconciles with the server.
                    app.removeContinueWatching(ratingKey: item.ratingKey)
                }
            } label: {
                Label("Mark Watched", systemImage: "checkmark.circle")
            }
        }
        .help(item.title ?? "")
    }
}

/// Centered error state with retry (SwifTube ErrorStateView pattern).
struct ErrorStateView: View {
    let message: String
    var retry: () -> Void = {}
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(theme.warning)
            Text(message)
                .font(.system(size: 13.5))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
            Button(action: retry) {
                Label("Try Again", systemImage: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
        }
        .frame(maxWidth: 420)
        .padding(24)
    }
}

/// Card-shaped loading placeholders for Home.
struct HomeSkeleton: View {
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            skeletonRow(height: 169, count: 4)
            skeletonRow(height: 225, count: 6)
            skeletonRow(height: 225, count: 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .redacted(reason: .placeholder)
    }

    private func skeletonRow(height: CGFloat, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 6)
                .fill(theme.elevated)
                .frame(width: 160, height: 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(0..<count, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 11)
                            .fill(theme.elevated)
                            .frame(width: height > 200 ? 150 : 300, height: height)
                    }
                }
            }
        }
    }
}