import SwiftUI
import PlexKit
import DownloadsKit

/// Movie / Show / Episode page (PLAN.md §2.3): backdrop banner, overlapping
/// poster, metadata line, format chips, action row, synopsis, credits,
/// technical details — plus season chips and episode rows for shows.
struct DetailView: View {
    let ratingKey: String
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    @State private var item: PlexMetadata?
    @State private var seasons: [PlexMetadata] = []
    @State private var selectedSeasonKey: String?
    @State private var episodes: [PlexMetadata] = []
    @State private var episodesLoading = false
    @State private var episodesError: String?
    @State private var seasonRequestID = 0
    @State private var loadRequestID = 0
    @State private var loading = true
    @State private var error: String?
    @State private var summaryExpanded = false
    /// Playable trailers/extras for this item (gap increment #7,
    /// 2026-12-31). Empty when the server has none or the fetch failed —
    /// extras are best effort and never fail the page.
    @State private var extras: [PlexExtraClip] = []

    var body: some View {
        ScrollView {
            if loading && item == nil {
                VStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(theme.elevated)
                        .frame(height: 300)
                    HStack(spacing: 18) {
                        RoundedRectangle(cornerRadius: 11).fill(theme.elevated)
                            .frame(width: 170, height: 255)
                        VStack(alignment: .leading, spacing: 10) {
                            RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 260, height: 26)
                            RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 180, height: 14)
                            RoundedRectangle(cornerRadius: 8).fill(theme.elevated).frame(width: 320, height: 14)
                        }
                        Spacer()
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .redacted(reason: .placeholder)
            } else if let error, item == nil {
                ErrorStateView(message: error) { Task { await load() } }
                    .frame(maxWidth: .infinity, minHeight: 400)
            } else if let item {
                page(item)
            }
        }
        .task(id: "\(ratingKey)-\(app.watchStateRevision)") {
            await load()
        }
    }

    // MARK: - Page

    @ViewBuilder
    private func page(_ item: PlexMetadata) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            backdrop(item)

            HStack(alignment: .top, spacing: 22) {
                poster(item)
                VStack(alignment: .leading, spacing: 14) {
                    infoColumn(item)
                }
                .padding(.top, 6)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)

            castCrewSection(item)

            if item.type == "show" {
                seasonsSection
                    .padding(.horizontal, 28)
                    .padding(.top, 26)
            }

            if !extras.isEmpty {
                trailersExtrasSection
                    .padding(.horizontal, 28)
                    .padding(.top, 26)
            }

            extrasSection(item)
                .padding(.horizontal, 28)
                .padding(.top, 24)
                .padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Header pieces

    private func backdrop(_ item: PlexMetadata) -> some View {
        // Backdrops render up to ~1900 pt wide in a maximized window; 1920
        // px is the ceiling budget (perf option 1).
        RemoteImage(path: item.art ?? item.thumb, maxPixel: 1920)
            .aspectRatio(16 / 9, contentMode: .fill)
            .frame(maxHeight: 340)
            .frame(maxWidth: .infinity)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.55),
                        .init(color: theme.background.opacity(0.85), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .padding(.horizontal, 20)
            .padding(.top, 16)
    }

    /// Movies/shows use the 2:3 poster; episodes use their 16:9 still
    /// (user decision 2026-12-28).
    private func poster(_ item: PlexMetadata) -> some View {
        Group {
            if item.type == "episode" {
                RemoteImage(path: item.thumb ?? item.art, maxPixel: 600)
                    .aspectRatio(16 / 9, contentMode: .fill)
                    .frame(width: 300, height: 300 * 9 / 16)
            } else {
                RemoteImage(path: item.thumb, maxPixel: 510)
                    .aspectRatio(2 / 3, contentMode: .fill)
                    .frame(width: 170)
            }
        }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.hairline, lineWidth: 1)
            )
            // Phase 6: downloaded-copy badge (same corner chip as PosterCard).
            .overlay(alignment: .bottomTrailing) {
                if app.downloads.isDownloaded(ratingKey: item.ratingKey) {
                    DownloadedBadgeChip()
                }
            }
            .shadow(color: theme.shadow, radius: 18, y: 8)
            .offset(y: -70)
            .padding(.bottom, -58)
            .contextMenu {
                if item.type == "show" {
                    Button {
                        app.setWatched(container: item, watched: true) {
                            await load()
                        }
                    } label: {
                        Label("Mark Show Watched", systemImage: "checkmark.circle")
                    }
                    Button {
                        app.setWatched(container: item, watched: false) {
                            await load()
                        }
                    } label: {
                        Label("Mark Show Unwatched", systemImage: "arrow.counterclockwise")
                    }
                }
            }
    }

    @ViewBuilder
    private func infoColumn(_ item: PlexMetadata) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let code = item.episodeCode {
                Text(code)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.accent)
            }
            Text(item.title ?? "Untitled")
                .font(.system(size: 28, weight: .heavy))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
            if let meta = Format.metaLine(item), item.type != "episode" {
                Text(meta)
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textSecondary)
            } else if item.type == "episode", let show = item.grandparentTitle {
                Text("\(show) · \(Format.duration(item.duration) ?? "")")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textSecondary)
            }
            if let star = Format.starRating(item) {
                HStack(spacing: 4) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.warning)
                    Text(String(format: "%.1f", star))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                }
            }
        }

        formatChips(item)

        if let genres = item.genre, !genres.isEmpty {
            Text(genres.compactMap(\.tag).joined(separator: "  ·  "))
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
        }

        actionsRow(item)

        synopsisCard(item)
    }

    @ViewBuilder
    private func formatChips(_ item: PlexMetadata) -> some View {
        let media = item.firstMedia
        let chips: [String] = [
            Format.resolutionChip(media),
            Format.dynamicRangeChip(media),
            media?.videoCodec?.uppercased(),
            Format.audioChip(media),
            media?.container?.uppercased(),
        ].compactMap { $0 }
        if !chips.isEmpty {
            HStack(spacing: 6) {
                ForEach(chips, id: \.self) { chip in
                    Text(chip)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(theme.chip))
                }
            }
        }
    }

    private func actionsRow(_ item: PlexMetadata) -> some View {
        let effective = app.effectiveWatchState(for: item)
        let watched = effective.watched
        let inProgress = app.progressFraction(item) != nil
        // Only surface the local-only resume label when this Mac holds a
        // pending short-stop position the server does not know yet.
        let localOnlyResume = effective.isLocalOnlyPosition && inProgress
        // User decision 2026-12-28: keep the full text pills while the whole
        // row fits unwrapped; otherwise collapse them to round icon-only
        // Liquid Glass pills. The round download control is always icon-only.
        return Group {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    actionButtons(item: item, watched: watched, inProgress: inProgress,
                                  localOnlyResume: localOnlyResume, compact: false)
                }
                .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 8) {
                    actionButtons(item: item, watched: watched, inProgress: inProgress,
                                  localOnlyResume: localOnlyResume, compact: true)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.vertical, 4)
        .task(id: item.ratingKey) {
            await app.watchlist.loadIfNeeded()
        }
    }

    @ViewBuilder
    private func actionButtons(item: PlexMetadata, watched: Bool, inProgress: Bool,
                               localOnlyResume: Bool, compact: Bool) -> some View {
        // Shows have no playable media of their own: Play lives on episode
        // rows / episode pages; mark-watched leaf traversal lands with SyncKit.
        if item.type != "show" {
            let playTitle = inProgress ? (localOnlyResume ? "Resume from this Mac" : "Resume") : "Play"
            if compact {
                Button {
                    app.play(ratingKey: item.ratingKey)
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(RoundGlassButtonStyle(theme: theme, accent: true))
                .help(playTitle)
                .accessibilityLabel(playTitle)
            } else {
                Button {
                    app.play(ratingKey: item.ratingKey)
                } label: {
                    Label(playTitle, systemImage: "play.fill")
                }
                .buttonStyle(AccentGlassCapsuleButtonStyle(theme: theme))
                .help(playTitle)
            }

            if inProgress {
                if compact {
                    Button {
                        app.play(ratingKey: item.ratingKey, startFromBeginning: true)
                    } label: {
                        Image(systemName: "backward.end.fill")
                    }
                    .buttonStyle(RoundGlassButtonStyle(theme: theme))
                    .help("From Beginning")
                    .accessibilityLabel("From Beginning")
                } else {
                    Button {
                        app.play(ratingKey: item.ratingKey, startFromBeginning: true)
                    } label: {
                        Label("From Beginning", systemImage: "backward.end.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(PillButtonStyle(theme: theme))
                    .help("From Beginning")
                }
            }

            let markTitle = watched ? "Mark Unwatched" : "Mark Watched"
            let markSymbol = watched ? "arrow.counterclockwise" : "checkmark.circle"
            if compact {
                Button {
                    app.setWatched(ratingKey: item.ratingKey, watched: !watched, item: item) {
                        Task { await load() }
                    }
                } label: {
                    Image(systemName: markSymbol)
                }
                .buttonStyle(RoundGlassButtonStyle(theme: theme))
                .help(markTitle)
                .accessibilityLabel(markTitle)
            } else {
                Button {
                    app.setWatched(ratingKey: item.ratingKey, watched: !watched, item: item) {
                        Task { await load() }
                    }
                } label: {
                    Label(markTitle, systemImage: markSymbol)
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(PillButtonStyle(theme: theme))
                .help(markTitle)
            }

            // Phase 6: offline surfaces — Play Offline when a completed copy
            // exists.
            if app.downloads.isDownloaded(ratingKey: item.ratingKey) {
                if compact {
                    Button {
                        DownloadActions.playOffline(app: app, item: item)
                    } label: {
                        Image(systemName: "play.circle.fill")
                    }
                    .buttonStyle(RoundGlassButtonStyle(theme: theme))
                    .help("Play the downloaded copy from this Mac")
                    .accessibilityLabel("Play Offline")
                } else {
                    Button {
                        DownloadActions.playOffline(app: app, item: item)
                    } label: {
                        Label("Play Offline", systemImage: "arrow.down.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .buttonStyle(PillButtonStyle(theme: theme))
                    .help("Play the downloaded copy from this Mac")
                }
            }
        }

        // Account watchlist toggle (movies and shows; Plex watchlist does not
        // accept episodes/seasons).
        if item.type == "movie" || item.type == "show",
           PlexWatchlistClient.discoverKey(for: item) != nil {
            let inWatchlist = app.watchlist.isInWatchlist(item)
            let watchlistTitle = inWatchlist ? "Remove from Watchlist" : "Add to Watchlist"
            let watchlistSymbol = inWatchlist ? "bookmark.fill" : "bookmark"
            if compact {
                Button {
                    Task { await app.watchlist.toggle(item: item) }
                } label: {
                    Image(systemName: watchlistSymbol)
                }
                .buttonStyle(RoundGlassButtonStyle(theme: theme))
                .help(watchlistTitle)
                .accessibilityLabel(watchlistTitle)
            } else {
                Button {
                    Task { await app.watchlist.toggle(item: item) }
                } label: {
                    Label(watchlistTitle, systemImage: watchlistSymbol)
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(PillButtonStyle(theme: theme))
                .help(watchlistTitle)
            }
        }

        if item.type != "show" {
            // Round Download control (its flyout holds the Compatible option,
            // gated by the preference).
            DownloadControls(item: item)
        }
    }

    @ViewBuilder
    private func synopsisCard(_ item: PlexMetadata) -> some View {
        if let summary = item.summary, !summary.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(summary)
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(summaryExpanded ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { summaryExpanded.toggle() }
                } label: {
                    Text(summaryExpanded ? "Show less" : "Show more")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(theme, radius: 12)
        }
    }

    // MARK: - Seasons & episodes

    @ViewBuilder
    private var seasonsSection: some View {
        if !seasons.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(seasons) { season in
                        let selected = season.ratingKey == selectedSeasonKey
                        Button {
                            selectedSeasonKey = season.ratingKey
                            Task { await loadSeason(season.ratingKey) }
                        } label: {
                            Text(season.title ?? "Season")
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
                        .contextMenu {
                            Button {
                                app.setWatched(container: season, watched: true) {
                                    await loadSeason(season.ratingKey)
                                }
                            } label: {
                                Label("Mark Season Watched", systemImage: "checkmark.circle")
                            }
                            Button {
                                app.setWatched(container: season, watched: false) {
                                    await loadSeason(season.ratingKey)
                                }
                            } label: {
                                Label("Mark Season Unwatched", systemImage: "arrow.counterclockwise")
                            }
                        }
                    }
                }

                if episodesLoading {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Loading episodes…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 80)
                } else if let episodesError {
                    ErrorStateView(message: episodesError) {
                        if let key = selectedSeasonKey {
                            Task { await loadSeason(key) }
                        }
                    }
                } else if episodes.isEmpty {
                    Text("No episodes listed for this season.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.textTertiary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    LazyVStack(spacing: 6) {
                        ForEach(episodes) { episode in
                            EpisodeRow(episode: episode, onOpen: {
                                app.push(.item(ratingKey: episode.ratingKey))
                            }, onWatchStateChanged: {
                                if let key = selectedSeasonKey {
                                    await loadSeason(key)
                                }
                            })
                        }
                    }
                }
            }
        }
    }

    private func loadSeason(_ seasonKey: String) async {
        seasonRequestID += 1
        let request = seasonRequestID
        episodesLoading = true
        episodesError = nil
        defer {
            if request == seasonRequestID { episodesLoading = false }
        }
        do {
            let (children, _) = try await app.serverRequest { try await $0.children(ratingKey: seasonKey) }
            guard !Task.isCancelled, request == seasonRequestID, selectedSeasonKey == seasonKey else { return }
            episodes = children
                .filter { $0.type == "episode" }
                .sorted { ($0.index ?? 0) < ($1.index ?? 0) }
        } catch {
            guard !Task.isCancelled, request == seasonRequestID, selectedSeasonKey == seasonKey else { return }
            episodes = []
            episodesError = error.localizedDescription
        }
    }

    // MARK: - Credits / technical

    @ViewBuilder
    private func extrasSection(_ item: PlexMetadata) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let credits = creditsCard(item), !credits.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Credits")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(credits, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(theme, radius: 12)
            }

            if let details = technicalDetails(item), !details.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Technical Details")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(details, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardSurface(theme, radius: 12)
            }
        }
    }

    /// Trailers & extras strip (gap increment #7): 16:9 stills, tap to play
    /// through the normal item path (extras ratingKeys resolve like any
    /// metadata). Clips never write watch state — PlaybackCoordinator
    /// suppresses the sync session for `type == "clip"` (user decision
    /// 2026-12-31).
    private var trailersExtrasSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Trailers & Extras")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(extras) { clip in
                        ExtraCard(clip: clip) {
                            app.play(ratingKey: clip.ratingKey)
                        }
                    }
                }
                .padding(.bottom, 2)
            }
        }
    }

    /// Cast & Crew strip (user-approved increment 2026-12-31): the metadata
    /// people arrays composed like the official client — cast first, then
    /// Director → Writer → Producer, deduped on the person name
    /// (`PlexCreditsSupport`). Computed from the loaded item, so offline
    /// snapshots (which carry captured credits) render it too. Headshots are
    /// absolute public URLs fetched token-free through the remote-artwork
    /// branch; a missing photo falls back to initials. Tapping a card opens
    /// the person page (person-page increment 2026-12-31); cards without a
    /// hex `tagKey` stay static.
    @ViewBuilder
    private func castCrewSection(_ item: PlexMetadata) -> some View {
        let people = PlexCreditsSupport.merged(from: item)
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Cast & Crew")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 18) {
                        ForEach(people) { person in
                            CastCrewCard(person: person) {
                                if let tagKey = person.credit.tagKey, !tagKey.isEmpty {
                                    app.push(.person(tagKey: tagKey,
                                                     name: person.credit.displayName ?? ""))
                                }
                            }
                        }
                    }
                    .padding(.bottom, 2)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 26)
        }
    }

    private func creditsCard(_ item: PlexMetadata) -> [String]? {
        // Directed by / Written by / Starring moved into the visual Cast &
        // Crew strip (2026-12-31); the text card keeps the studio line.
        var lines: [String] = []
        if let studio = item.studio, !studio.isEmpty {
            lines.append("Studio · \(studio)")
        }
        return lines.isEmpty ? nil : lines
    }

    private func technicalDetails(_ item: PlexMetadata) -> [String]? {
        guard let media = item.firstMedia else { return nil }
        var lines: [String] = []
        var video: [String] = []
        if let codec = media.videoCodec { video.append(codec.uppercased()) }
        if let profile = media.videoProfile { video.append(profile) }
        if let res = Format.resolutionChip(media) { video.append(res) }
        if let dr = Format.dynamicRangeChip(media) { video.append(dr) }
        if let fps = media.videoFrameRate, let value = Double(fps) { video.append(String(format: "%.2f fps", value)) }
        if let bitDepth = media.videoBitDepth { video.append("\(bitDepth)-bit") }
        if !video.isEmpty { lines.append("Video · " + video.joined(separator: " · ")) }

        var audio: [String] = []
        if let codec = media.audioCodec { audio.append(codec.uppercased()) }
        if let channels = media.audioChannels { audio.append("\(channels) ch") }
        if let profile = media.audioProfile { audio.append(profile) }
        if !audio.isEmpty { lines.append("Audio · " + audio.joined(separator: " · ")) }

        if let container = media.container { lines.append("Container · \(container)") }
        if let bitrate = media.bitrate, bitrate > 0 {
            lines.append(String(format: "Bitrate · %.1f Mbps", Double(bitrate) / 1000))
        }
        if let size = Format.fileSize(media.parts?.first?.size) {
            lines.append("File size · \(size)")
        }
        return lines.isEmpty ? nil : lines
    }

    // MARK: - Loading

    private func load() async {
        loadRequestID += 1
        let request = loadRequestID
        // Invalidate any older season request before replacing the season list.
        // Clear its loading flag immediately: empty-season, error, and offline
        // branches do not start a replacement season request.
        seasonRequestID += 1
        episodesLoading = false
        loading = true
        episodesError = nil
        defer {
            if request == loadRequestID { loading = false }
        }
        do {
            let fetched = try await app.serverRequest { try await $0.item(ratingKey: ratingKey) }
            guard !Task.isCancelled, request == loadRequestID else { return }
            item = fetched
            error = nil
            summaryExpanded = false
            let freshExtras = await loadExtras(ratingKey: ratingKey)
            guard !Task.isCancelled, request == loadRequestID else { return }
            extras = freshExtras
            if fetched.type == "show" {
                let (children, _) = try await app.serverRequest { try await $0.children(ratingKey: ratingKey) }
                guard !Task.isCancelled, request == loadRequestID else { return }
                let previousSeasonKey = selectedSeasonKey
                seasons = children.filter { $0.type == "season" }
                if let selected = previousSeasonKey,
                   seasons.contains(where: { $0.ratingKey == selected }) {
                    // Watch-state refreshes must not reset the user's season.
                    selectedSeasonKey = selected
                    await loadSeason(selected)
                } else if let first = seasons.first {
                    selectedSeasonKey = first.ratingKey
                    await loadSeason(first.ratingKey)
                } else {
                    selectedSeasonKey = nil
                    episodes = []
                }
            } else {
                seasons = []
                selectedSeasonKey = nil
                episodes = []
                episodesLoading = false
            }
        } catch {
            guard !Task.isCancelled, request == loadRequestID else { return }
            // Phase 6 (offline): a downloaded snapshot keeps this page
            // usable without the server — metadata, synopsis, and artwork
            // paths come from the capture-time copy. Season/episode lists
            // need the server, so they stay empty with their empty state.
            if let snapshot = app.downloads.snapshotItem(ratingKey: ratingKey) {
                item = snapshot
                self.error = nil
                summaryExpanded = false
                seasons = []
                selectedSeasonKey = nil
                episodes = []
                // Offline snapshots carry no live extras list.
                extras = []
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    /// Trailers & extras, filtered to what the server can actually play and
    /// ordered trailers-first (gap increment #7, 2026-12-31). Best effort:
    /// any failure degrades to an empty list, never a page error.
    private func loadExtras(ratingKey: String) async -> [PlexExtraClip] {
        guard let fetched = try? await app.serverRequest({
            try await $0.metadataExtras(ratingKey: ratingKey)
        }) else { return [] }
        return PlexExtrasSupport.ordered(PlexExtrasSupport.playable(fetched))
    }
}

/// Trailer/extras card: 16:9 still with a hover play badge, title, and a
/// kind + duration meta line (gap increment #7, 2026-12-31).
private struct ExtraCard: View {
    let clip: PlexExtraClip
    let onOpen: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RemoteImage(path: clip.thumb, maxPixel: 480)
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .frame(width: 240, height: 135)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(theme.hairline, lineWidth: 1)
                        )
                    if hovering {
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 36, height: 36)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            )
                    }
                }
                Text(clip.title ?? "Extra")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .frame(width: 240, alignment: .leading)
                HStack(spacing: 5) {
                    Text(PlexExtrasSupport.label(for: clip))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textTertiary)
                    if let duration = Format.duration(clip.duration) {
                        Text("· \(duration)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
                .frame(width: 240, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(PlexExtrasSupport.label(for: clip)) — plays as a preview clip; not added to watch history")
    }
}

/// One Cast & Crew card: circular headshot (initials fallback when the
/// entry carries no photo), name, and the character/job sub-label. Tappable
/// when the person has a non-empty tagKey for the person page.
private struct CastCrewCard: View {
    let person: PlexCreditedPerson
    var onOpen: () -> Void = {}
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var initials: String {
        let words = (person.credit.displayName ?? "").split(separator: " ")
        let combined = [words.first, words.count > 1 ? words[1] : nil]
            .compactMap { $0?.first }
            .prefix(2)
            .map(String.init)
            .joined()
        let upper = combined.uppercased()
        return upper.isEmpty ? "?" : upper
    }

    /// Tappable only with a non-empty tagKey — the stable navigation identity
    /// (hex person id on the wire; numeric person ids are role-specific and never navigate).
    private var isTappable: Bool {
        guard let tagKey = person.credit.tagKey else { return false }
        return !tagKey.isEmpty
    }

    var body: some View {
        Group {
            if isTappable {
                Button(action: onOpen) { content }
                    .buttonStyle(.plain)
                    .onHover { hovering = $0 }
            } else {
                content
            }
        }
        .frame(width: 88)
        .scaleEffect(hovering ? 1.04 : 1)
        .animation(.easeOut(duration: 0.16), value: hovering)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 6) {
            ZStack {
                if let thumb = person.credit.thumb, !thumb.isEmpty {
                    // Absolute metadata-static.plex.tv URL — the remote
                    // branch fetches it token-free; 64 pt × 3 px budget.
                    RemoteImage(path: thumb, maxPixel: 192)
                        .frame(width: 64, height: 64)
                } else {
                    Text(initials)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: 64, height: 64)
                        .background(Circle().fill(theme.chip))
                }
            }
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(theme.hairline, lineWidth: 1))

            Text(person.credit.displayName ?? "")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let label = PlexCreditsSupport.label(for: person) {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
            }
        }
    }
}

/// Episode row: 16:9 still, number + title, air date/duration, overview,
/// progress and watched state (PLAN.md §2.3 Show page).
private struct EpisodeRow: View {
    let episode: PlexMetadata
    let onOpen: () -> Void
    var onWatchStateChanged: () async -> Void = {}
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 13) {
                ZStack {
                    RemoteImage(path: episode.thumb ?? episode.art, maxPixel: 400)
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .frame(width: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(theme.hairline, lineWidth: 1)
                        )
                        // Phase 6: downloaded-copy badge.
                        .overlay(alignment: .bottomTrailing) {
                            if app.downloads.isDownloaded(ratingKey: episode.ratingKey) {
                                DownloadedBadgeChip()
                            }
                        }
                    if hovering {
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 36, height: 36)
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1)
                            )
                    }
                    if let fraction = app.progressFraction(episode) {
                        VStack {
                            Spacer()
                            ProgressBar(fraction: fraction)
                        }
                        .padding(5)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("E\(episode.index.map { String($0) } ?? "?") · \(episode.title ?? "Untitled")")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if app.isWatched(episode) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.success)
                        }
                    }
                    HStack(spacing: 6) {
                        if let air = episode.originallyAvailableAt {
                            Text(air)
                        }
                        if let duration = Format.duration(episode.duration) {
                            Text(duration)
                        }
                        if let remaining = app.remainingText(episode) {
                            Text(remaining).foregroundStyle(theme.accent)
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
                    if let summary = episode.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(hovering ? theme.hover : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .contextMenu {
            Button {
                app.play(ratingKey: episode.ratingKey)
            } label: {
                Label(app.progressFraction(episode) == nil ? "Play" : "Resume", systemImage: "play.fill")
            }
            Button {
                app.play(ratingKey: episode.ratingKey, startFromBeginning: true)
            } label: {
                Label("From Beginning", systemImage: "backward.end.fill")
            }
            Divider()
            // Phase 6 (Step 13): download management for the episode.
            if app.downloads.isDownloaded(ratingKey: episode.ratingKey) {
                Button {
                    DownloadActions.playOffline(app: app, item: episode)
                } label: {
                    Label("Play Offline", systemImage: "arrow.down.circle.fill")
                }
                Button(role: .destructive) {
                    Task { await DownloadActions.remove(app: app, ratingKey: episode.ratingKey) }
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            } else {
                Button {
                    Task { await DownloadActions.download(app: app, item: episode, variant: .original) }
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
                if app.downloads.preferences.compatibleEnabled
                    && !CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(episode, mediaIndex: 0) {
                    Button {
                        Task { await DownloadActions.download(app: app, item: episode, variant: .compatible) }
                    } label: {
                        Label("Download Compatible (Beta)", systemImage: "arrow.down.circle")
                    }
                }
            }
            Divider()
            Button {
                app.setWatched(ratingKey: episode.ratingKey, watched: !app.isWatched(episode), item: episode) {
                    await onWatchStateChanged()
                }
            } label: {
                Label(app.isWatched(episode) ? "Mark Unwatched" : "Mark Watched",
                      systemImage: "checkmark.circle")
            }
        }
    }
}

/// Secondary glass pill button for detail-page actions.
struct PillButtonStyle: ButtonStyle {
    var theme: Theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .glassSurface(
                in: Capsule(style: .continuous),
                interactive: true,
                fallbackFill: configuration.isPressed ? theme.hover : theme.chip,
                fallbackStroke: theme.hairline
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// Corner "Offline" chip shared by the Detail poster and episode rows
/// (Phase 6 Step 13); mirrors the PosterCard badge styling.
struct DownloadedBadgeChip: View {
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 11))
            Text("Offline")
                .font(.system(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 5)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(.black.opacity(0.55)))
        .padding(5)
    }
}