import SwiftUI
import PlexKit

/// Activity feed (Activity increment Step 2, user-approved plan 2026-12-27):
/// **Watching now** (live `GET /status/sessions`, light-poled while visible)
/// plus **Recently watched** (per-user history, newest first, Load more),
/// across the users of the signed-in account's server. Replaces the local
/// history log (user decision 2026-12-27, Option A): the local recording
/// machinery stays dormant and untouched — nothing here writes sync state.
///
/// Wire shapes, attribution rules and the `.you`/`.unknown` resolver
/// semantics live in `PlexKit`'s `PlexActivity.swift` and
/// `docs/activity/fixtures/README.md`. Rows deep-link to the item page;
/// user chips show the Plex profile picture when available with the
/// initials chip as fallback (avatar fetch verified 2026-12-28).
struct ActivityView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    /// v1 feed window: newest ~100 rows with Load more (approved plan).
    private static let pageSize = 100
    /// Watching-now poll cadence while the page is visible.
    private static let pollNanoseconds: UInt64 = 15_000_000_000

    @State private var sessions: [PlexActivitySession] = []
    @State private var sessionsError: String?
    /// Accumulated history in **wire order (ascending)**; rendered newest
    /// first via `PlexActivityHistoryPage.newestFirst`.
    @State private var historyRows: [PlexActivityHistoryRow] = []
    @State private var historyTotal = 0
    /// Oldest history offset currently loaded; `0` means the container's
    /// beginning is loaded and Load more is done. Stepped by the requested
    /// page size (never by the accumulated count) so dedupe or server-side
    /// arrivals can't strand the button re-fetching a loaded window.
    @State private var oldestStart = 0
    @State private var historyError: String?
    @State private var loading = true
    @State private var loadingMore = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if app.isOffline { offlineBanner }
                if loading && sessions.isEmpty && historyRows.isEmpty {
                    loadingState
                } else {
                    watchingNow
                    recentlyWatched
                }
            }
            .frame(maxWidth: 840, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task {
            await load()
            // Light poll while visible: sessions appear and disappear as
            // devices start/stop playback (DownloadsView's poll pattern).
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollNanoseconds)
                guard !Task.isCancelled else { return }
                await refreshSessions()
            }
        }
    }

    // MARK: - Shell

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Activity")
                    .font(.system(size: 26, weight: .heavy))
                    .foregroundStyle(theme.textPrimary)
                Text("Live sessions and recent watching across the users of your server.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button {
                Task { await load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(HoverButtonStyle(theme: theme, radius: 9, hoverFill: theme.hover))
            .foregroundStyle(theme.textSecondary)
            .disabled(loading || loadingMore)
        }
    }

    private var offlineBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.warning)
            Text("Offline — the activity feed needs the server. Rows shown are the last loaded.")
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
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.warning.opacity(0.4), lineWidth: 1)
        )
    }

    private var loadingState: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Loading activity…")
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            Text("\(count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.chip))
            Spacer(minLength: 0)
        }
    }

    private func emptyHint(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(theme.textTertiary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, minHeight: 110)
    }

    private func errorRow(_ message: String, retryLabel: String = "Retry",
                          retry: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 13))
                .foregroundStyle(theme.warning)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button(retryLabel, action: retry)
                .font(.system(size: 12, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(theme.chip.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.hairline, lineWidth: 1)
        )
    }

    // MARK: - Watching now

    private var watchingNow: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Watching now", count: sessions.count)
            if sessions.isEmpty, let sessionsError {
                errorRow(sessionsError) { Task { await refreshSessions() } }
            } else if sessions.isEmpty {
                emptyHint(symbol: "person.crop.circle",
                          title: "Nobody is streaming right now",
                          detail: "Live sessions appear here as devices on this server start playback.")
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(sessions) { session in
                        SessionRow(session: session,
                                   userName: sessionUserName(session),
                                   userThumb: sessionUserThumb(session)) {
                            app.push(.item(ratingKey: session.ratingKey))
                        }
                    }
                }
                // Stale-data affordance: a failed poll/refetch must surface
                // even while the previous rows stay on screen (verifier M1).
                if let sessionsError {
                    errorRow(sessionsError) { Task { await refreshSessions() } }
                }
            }
        }
    }

    // MARK: - Recently watched

    private var recentlyWatched: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Recently watched", count: historyTotal)
            if historyRows.isEmpty, let historyError {
                errorRow(historyError) { Task { await load() } }
            } else if historyRows.isEmpty {
                emptyHint(symbol: "clock.arrow.circlepath",
                          title: "No watching history yet",
                          detail: "Recent watches from your server's users appear here, newest first.")
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(feedPage.newestFirst.rows) { row in
                        HistoryActivityRow(row: row,
                                           userName: historyUserName(row),
                                           userThumb: historyUserThumb(row)) {
                            app.push(.item(ratingKey: row.ratingKey))
                        }
                    }
                }
                if oldestStart > 0 {
                    loadMoreButton
                }
                // Stale-data affordance: Load-more/refresh failures surface
                // next to the rows they failed to replace (verifier M1).
                // The action is a full reload, so it is labeled honestly.
                if let historyError {
                    errorRow(historyError, retryLabel: "Refresh") { Task { await refreshHistory() } }
                }
            }
        }
    }

    /// Newest-first render of the accumulated wire-ascending slice.
    private var feedPage: PlexActivityHistoryPage {
        PlexActivityHistoryPage(rows: historyRows, totalSize: historyTotal)
    }

    private var loadMoreButton: some View {
        Button {
            Task { await loadMore() }
        } label: {
            HStack(spacing: 8) {
                if loadingMore {
                    ProgressView().controlSize(.small)
                }
                Text(loadingMore ? "Loading older…" : "Load more")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(HoverButtonStyle(theme: theme, radius: 10, hoverFill: theme.hover))
        .foregroundStyle(theme.textSecondary)
        .disabled(loadingMore)
    }

    // MARK: - Data

    private func load() async {
        loading = true
        defer { loading = false }
        await app.refreshHomeProfiles()
        await refreshSessions()
        await refreshHistory()
    }

    private func refreshSessions() async {
        do {
            sessions = try await app.serverRequest { try await $0.activitySessions() }
            sessionsError = nil
        } catch {
            sessionsError = Self.describe(error)
        }
    }

    private func refreshHistory() async {
        do {
            let page = try await app.serverRequest { try await $0.recentActivityHistory(size: Self.pageSize) }
            historyRows = page.rows
            historyTotal = page.totalSize
            oldestStart = max(0, page.totalSize - page.rows.count)
            historyError = nil
        } catch {
            historyError = Self.describe(error)
        }
    }

    /// Fetches the window before what is loaded and prepends it, keeping the
    /// accumulation in wire order (ascending). The window steps by exactly
    /// `size` offset rows, so a partial first page near the container's
    /// start never over-fetches. v1 limitation: rows landing on the server
    /// between loads can leave a small gap until the next full refresh;
    /// dedupe by `historyKey` keeps list identity stable.
    private func loadMore() async {
        guard !loadingMore, oldestStart > 0 else { return }
        loadingMore = true
        defer { loadingMore = false }
        let size = min(Self.pageSize, oldestStart)
        do {
            let older = try await app.serverRequest {
                try await $0.activityHistory(start: oldestStart - size, size: size)
            }
            let known = Set(historyRows.map(\.id))
            historyRows = older.rows.filter { !known.contains($0.id) } + historyRows
            historyTotal = older.totalSize
            oldestStart -= size
            historyError = nil
        } catch {
            historyError = Self.describe(error)
        }
    }

    private static func describe(_ error: any Error) -> String {
        let message = error.localizedDescription
        return message.isEmpty ? "Couldn't reach the server." : message
    }

    // MARK: - Attribution

    /// Sessions embed the viewing account (`User.title`); the resolver is the
    /// fallback when the embedded name is missing.
    private func sessionUserName(_ session: PlexActivitySession) -> String {
        if let title = session.user?.title, !title.isEmpty { return title }
        return resolvedName(session.user?.id ?? session.player?.userID)
    }

    private func sessionUserThumb(_ session: PlexActivitySession) -> String? {
        if let thumb = session.user?.thumb, !thumb.isEmpty { return thumb }
        let userID = session.user?.id ?? session.player?.userID
        return app.homeUsers.first { $0.id == userID }?.thumb
    }

    private func historyUserName(_ row: PlexActivityHistoryRow) -> String {
        resolvedName(row.accountID)
    }

    private func historyUserThumb(_ row: PlexActivityHistoryRow) -> String? {
        if let match = app.homeUsers.first(where: { $0.id == row.accountID }),
           let thumb = match.thumb, !thumb.isEmpty {
            return thumb
        }
        if case .you = PlexActivityResolver.attribute(accountID: row.accountID,
                                                      homeUsers: app.homeUsers) {
            return app.activeAvatarURL
        }
        return nil
    }

    private func resolvedName(_ accountID: String?) -> String {
        switch PlexActivityResolver.attribute(accountID: accountID, homeUsers: app.homeUsers) {
        case .homeUser(let name): return name
        case .you: return "You"
        case .unknown: return "Unknown user"
        }
    }
}

// MARK: - Rows

/// One watching-now session: poster, title/episode, play state + device,
/// progress, and the viewing user's byline. Tapping opens the item page.
private struct SessionRow: View {
    let session: PlexActivitySession
    let userName: String
    let userThumb: String?
    let onOpen: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var stateSymbol: String {
        session.player?.state == "paused" ? "pause.fill" : "play.fill"
    }

    private var stateColor: Color {
        session.player?.state == "paused" ? theme.warning : theme.accent
    }

    private var playerLine: String {
        var parts: [String] = []
        if let state = session.player?.state, !state.isEmpty {
            parts.append(state.capitalized)
        }
        if let device = session.player?.device, !device.isEmpty { parts.append(device) }
        if let product = session.player?.product, !product.isEmpty { parts.append(product) }
        return parts.isEmpty ? "Session active" : parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 12) {
                RemoteImage(path: session.thumb, maxPixel: 140)
                    .frame(width: 46, height: 69)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title ?? session.ratingKey)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    if let episodeLine = session.episodeLine {
                        Text(episodeLine)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 6) {
                        Image(systemName: stateSymbol)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(stateColor)
                        Text(playerLine)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(1)
                    }
                    if let fraction = session.progressFraction,
                       let position = Format.duration(session.viewOffset),
                       let duration = Format.duration(session.duration) {
                        HStack(spacing: 8) {
                            ProgressBar(fraction: fraction)
                            Text("\(position) of \(duration)")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.textTertiary)
                                .fixedSize()
                        }
                    }
                }

                Spacer(minLength: 8)

                // Byline matches HistoryActivityRow: the name text carries
                // the attribution for sighted users AND VoiceOver (the chip
                // stays decorative/hidden — verifier minor m2).
                HStack(spacing: 6) {
                    Text(userName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                    UserChip(name: userName, thumb: userThumb)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(hovering ? theme.hover : theme.chip.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(theme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// One recently-watched history row: poster, title/episode, attributed user
/// and relative time. Tapping opens the item page.
private struct HistoryActivityRow: View {
    let row: PlexActivityHistoryRow
    let userName: String
    let userThumb: String?
    let onOpen: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 12) {
                RemoteImage(path: row.thumb, maxPixel: 140)
                    .frame(width: 46, height: 69)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title ?? row.ratingKey)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    if let episodeLine = row.episodeLine {
                        Text(episodeLine)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(userName)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                        UserChip(name: userName, thumb: userThumb)
                    }
                    Text(activityRelativeTime(row.viewedAt))
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                        .fixedSize()
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(hovering ? theme.hover : theme.chip.opacity(0.55))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(theme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Avatar chip: the user's Plex profile picture when available, otherwise
/// the initials fallback. The name text sits beside it.
private struct UserChip: View {
    let name: String
    var thumb: String? = nil
    @Environment(\.theme) private var theme

    private var initials: String {
        let words = name.split(separator: " ")
        let combined = [words.first, words.count > 1 ? words[1] : nil]
            .compactMap { $0?.first }
            .prefix(2)
            .map(String.init)
            .joined()
        let upper = combined.uppercased()
        return upper.isEmpty ? "?" : upper
    }

    @ViewBuilder
    var body: some View {
        if let thumb, !thumb.isEmpty {
            ProfileAvatar(title: name, urlString: thumb, size: 22)
                .overlay(Circle().strokeBorder(theme.hairline, lineWidth: 1))
                .accessibilityHidden(true)
        } else {
            Text(initials)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(theme.chip))
                .overlay(Circle().strokeBorder(theme.hairline, lineWidth: 1))
                .accessibilityHidden(true)
        }
    }
}

/// "2 hr ago" / "Yesterday" for an epoch-seconds stamp.
private func activityRelativeTime(_ viewedAt: Int?) -> String {
    guard let viewedAt else { return "" }
    let formatter = RelativeDateTimeFormatter()
    formatter.unitsStyle = .abbreviated
    return formatter.localizedString(for: Date(timeIntervalSince1970: TimeInterval(viewedAt)),
                                     relativeTo: Date())
}