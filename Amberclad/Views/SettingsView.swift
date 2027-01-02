import SwiftUI
import AppKit
import PlexKit
import PlaybackKit
import SyncKit
import DownloadsKit

/// Settings (PLAN.md §2.3 Settings): account/server, appearance (scheme,
/// seven accents, sidebar density), about. Playback, sync, and downloads
/// sections; no dead UI.
struct SettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    /// Phase 6: the downloads card's "Clear finished" confirmation gate.
    @State private var clearConfirming = false
    /// Runtime server switch (gap increment #4, 2026-12-31): a tapped
    /// non-active server awaits confirmation while playback is live —
    /// selectServer stops playback and flushes unsynced watch state first.
    @State private var pendingServerSwitch: PlexServer?
    /// Disk-cache cap in MB (disk-cache increment, 2026-12-30). The loader
    /// reads the same key at launch; the picker pushes live changes.
    @AppStorage(PlexImageLoader.diskLimitDefaultsKey)
    private var artworkCacheLimitMB: Int = PlexImageLoader.defaultDiskLimitMB
    /// Disk-tier usage for the Artwork Cache card's "On disk" caption.
    @State private var artworkCacheUsageBytes: Int? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Settings")
                    .font(.system(size: 26, weight: .heavy))
                    .foregroundStyle(theme.textPrimary)

                accountCard
                appearanceCard
                playbackCard
                syncCard
                downloadsCard
                artworkCacheCard
                updatesCard
                aboutCard
            }
            .frame(maxWidth: 840, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task { await app.refreshHomeProfiles() }
        .alert("Clear finished downloads?", isPresented: $clearConfirming) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task { await clearFinishedDownloads() }
            }
        } message: {
            Text("This removes every completed download's file from this Mac and its row. Active downloads are not touched. Plex watch state is not changed.")
        }
    }

    // MARK: - Account

    private var accountCard: some View {
        settingsCard(title: "Account") {
            HStack(spacing: 14) {
                let title = app.account?.title ?? app.account?.friendlyName ?? "?"
                ProfileAvatar(title: title, urlString: app.activeAvatarURL, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    if let email = app.account?.email, !email.isEmpty {
                        Text(email)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                Spacer()
            }

            // Runtime server switching (gap increment #4, 2026-12-31): the
            // account's full server list replaces the static active-server
            // row. Tapping another server re-runs the existing selectServer
            // orchestration; Refresh re-fetches from plex.tv (it auto-selects
            // only when a lone result is not already active). The card stays
            // visible while a server is active even if a refresh momentarily
            // returns no resources, so the active server + Refresh never
            // vanish mid-session (verifier minor 2026-12-31).
            if !app.servers.isEmpty || app.activeServer != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Servers")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(theme.textTertiary)
                        Spacer()
                        Button {
                            app.refreshServers()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.textSecondary)
                        .help("Refresh the server list from plex.tv")
                    }
                    .padding(.top, 4)
                    ForEach(app.servers) { server in
                        ServerSwitchRow(
                            server: server,
                            isActive: server.id == app.activeServer?.id
                        ) {
                            if app.playback?.active == true {
                                pendingServerSwitch = server
                            } else {
                                Task { await app.selectServer(server) }
                            }
                        }
                    }
                    if let error = app.serverListError {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.danger)
                            .lineLimit(2)
                    }
                }
                .confirmationDialog(
                    pendingServerSwitch != nil
                        ? "Switch to \(pendingServerSwitch?.name ?? "server")?" : "",
                    isPresented: Binding(
                        get: { pendingServerSwitch != nil },
                        set: { if !$0 { pendingServerSwitch = nil } }
                    ),
                    titleVisibility: .visible
                ) {
                    Button("Switch", role: .destructive) {
                        if let server = pendingServerSwitch {
                            Task { await app.selectServer(server) }
                        }
                        pendingServerSwitch = nil
                    }
                    Button("Cancel", role: .cancel) { pendingServerSwitch = nil }
                } message: {
                    Text("Playback stops and any unsynced watch state is flushed to the server before switching.")
                }
            }

            if !app.homeUsers.isEmpty {
                Divider()
                    .overlay(theme.hairline)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Plex Home profiles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textTertiary)
                    ProfileSwitcherList()
                }
            }

            Button(role: .destructive) {
                app.signOut()
            } label: {
                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(HoverButtonStyle(theme: theme, radius: 9, hoverFill: theme.danger.opacity(0.16)))
            .foregroundStyle(theme.danger)
            .padding(.top, 6)
        }
    }

    // MARK: - Appearance

    private var appearanceCard: some View {
        settingsCard(title: "Appearance") {
            HStack {
                Text("Color scheme")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Picker("", selection: Binding(
                    get: { app.appearanceMode },
                    set: { app.appearanceMode = $0 }
                )) {
                    ForEach(AppState.AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                .labelsHidden()
            }

            HStack {
                Text("Accent color")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                HStack(spacing: 8) {
                    ForEach(AccentOption.all) { option in
                        Button {
                            app.accentHex = option.hex
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color(hex: option.hex))
                                    .frame(width: 22, height: 22)
                                if app.accentHex == option.hex {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.4), radius: 2)
                                }
                            }
                            .overlay(
                                Circle()
                                    .strokeBorder(app.accentHex == option.hex
                                                  ? theme.textPrimary : theme.hairline,
                                                  lineWidth: app.accentHex == option.hex ? 2 : 1)
                                    .frame(width: 28, height: 28)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(option.name)
                    }
                }
            }

            Toggle(isOn: Binding(
                get: { app.sidebarIconsOnly },
                set: { app.sidebarIconsOnly = $0 }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Icons-only sidebar")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Compact 80 pt rail; expanded shows library names.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            .toggleStyle(.switch)
        }
    }

    // MARK: - Playback

    private var playbackCard: some View {
        settingsCard(title: "Playback") {
            HStack {
                Text("Source selection")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Picker("", selection: Binding(
                    get: { app.playbackSourcePolicy },
                    set: { app.playbackSourcePolicy = $0 }
                )) {
                    Text("Original file only").tag(SourcePolicy.originalOnly)
                    Text("Allow Plex HLS conversion (experimental)").tag(SourcePolicy.allowPlexConversion)
                }
                .pickerStyle(.menu)
                .frame(width: 280)
                .labelsHidden()
            }
            Text("Amberclad always plays your original file through the engine by default. Plex HLS conversion is experimental, never applied to Dolby Vision, and remains off until live-verified. Dolby Vision P7 plays as P8.1 (MEL lossless; FEL residual dropped).")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .overlay(theme.hairline)

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Dynamic Theater")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Shrinks the window's bottom edge to the video as soon as inline playback starts. The collapsed window ignores the pointer; it re-expands when playback leaves inline (minimize, full screen, the info sheet), when the toggle is turned off, or at the next launch. Windowed inline playback only; the collapsed size is never saved. While shrunk, resizing the window preserves the video aspect ratio (toggle Aspect Ratio Lock in the player chrome).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Toggle("", isOn: preferenceBinding(\.dynamicTheaterEnabled))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            Divider()
                .overlay(theme.hairline)

            subtitleSliderRow(
                title: "Subtitle size",
                detail: "Overlay text scale · \(Self.percent(app.playerPreferences.subtitleScale))",
                value: subtitlePreferenceBinding(\.subtitleScale,
                                                range: PlayerPreferences.subtitleScaleRange),
                range: PlayerPreferences.subtitleScaleRange
            )
            subtitleSliderRow(
                title: "Subtitle background",
                detail: "Overlay pill opacity · \(Self.percent(app.playerPreferences.subtitleBackground))",
                value: subtitlePreferenceBinding(\.subtitleBackground,
                                                range: PlayerPreferences.subtitleBackgroundRange),
                range: PlayerPreferences.subtitleBackgroundRange
            )
            Text("Applies to Amberclad's overlay subtitles (decoded cues drawn over the video). Engine-native captions keep the backend's own styling; no material or blur is drawn behind subtitles.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Preferred subtitle language")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Auto-selects the first matching subtitle track when playback starts; an in-player choice always wins")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                Picker("", selection: preferenceBinding(\.preferredSubtitleLanguage)) {
                    Text("None").tag(String?.none)
                    ForEach(SubtitleLanguageOptions.all, id: \.code) { option in
                        Text(option.name).tag(Optional(option.code))
                    }
                }
                .pickerStyle(.menu)
                .frame(width: 220)
                .labelsHidden()
            }

            Divider()
                .overlay(theme.hairline)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Skip intro")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Ask shows a Skip Intro pill during intro markers; Auto skips each marker once")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                Picker("", selection: preferenceBinding(\.skipIntro)) {
                    Text("Off").tag(SkipIntroPolicy.off)
                    Text("Ask").tag(SkipIntroPolicy.ask)
                    Text("Auto").tag(SkipIntroPolicy.auto)
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
                .labelsHidden()
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Skip credits")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Ask shows a Skip Credits pill; Ask + Next offers Next Episode when one is resolved")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                Picker("", selection: preferenceBinding(\.skipCredits)) {
                    Text("Off").tag(SkipCreditsPolicy.off)
                    Text("Ask").tag(SkipCreditsPolicy.ask)
                    Text("Ask + Next").tag(SkipCreditsPolicy.askAndNext)
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
                .labelsHidden()
            }
            Text(skipNote)
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
                .overlay(theme.hairline)

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Autoplay next episode")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Starts the next episode automatically 10 seconds after one ends. The Finished card shows the countdown and a cancel; turning this off leaves the card manual.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Toggle("", isOn: preferenceBinding(\.upNextAutoplayEnabled))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
        }
    }

    /// Plex Pass gating for skip markers (Q5): availability is only confirmed
    /// when the signed-in Plex account reports Plex Pass (`roles` /
    /// `subscription.active`). Unknown or absent → skips stay off and this
    /// note explains why instead of offering dead buttons. There is no
    /// Chapters & Markers surface in the player (Q13), so the note lives here
    /// in Settings → Playback and in Playback Info diagnostics.
    private var skipNote: String {
        let base = "Skip actions are ordinary seeks past the marker — they never change Plex watch state or complete an episode by themselves. Auto skips each marker once; Undo seeks back to where you were before the skip (the same marker is not skipped again automatically). Markers come from the item's Plex intro/credits markers."
        switch app.account?.plexPass {
        case .some(true):
            return "Skipping uses your Plex Pass skip capability. " + base
        case .some(false):
            return "Skip intro/credits are a Plex Pass feature and this Plex account does not report Plex Pass, so skip pills and auto-skip stay off (no dead buttons). " + base
        case .none:
            return "Amberclad could not confirm Plex Pass for this account, so skip pills and auto-skip stay off (no dead buttons). Skipping intro/credits is a Plex Pass feature. " + base
        }
    }

    /// Persisted `PlayerPreferences` binding for enum policy fields.
    private func preferenceBinding<Value>(
        _ keyPath: WritableKeyPath<PlayerPreferences, Value>
    ) -> Binding<Value> {
        Binding(
            get: { app.playerPreferences[keyPath: keyPath] },
            set: { newValue in
                var preferences = app.playerPreferences
                preferences[keyPath: keyPath] = newValue
                app.playerPreferences = preferences
            }
        )
    }

    private func subtitleSliderRow(title: String, detail: String,
                                   value: Binding<Double>,
                                   range: ClosedRange<Double>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
            Slider(value: value, in: range)
                .frame(width: 220)
        }
    }

    /// Persisted `PlayerPreferences` binding that clamps to the field's
    /// published range before writing (the `didSet` persists the JSON).
    private func subtitlePreferenceBinding(
        _ keyPath: WritableKeyPath<PlayerPreferences, Double>,
        range: ClosedRange<Double>
    ) -> Binding<Double> {
        Binding(
            get: { app.playerPreferences[keyPath: keyPath] },
            set: { newValue in
                let value = newValue.isFinite ? newValue : range.lowerBound
                let clamped = min(max(value, range.lowerBound), range.upperBound)
                var preferences = app.playerPreferences
                preferences[keyPath: keyPath] = clamped
                app.playerPreferences = preferences
            }
        )
    }

    private static func percent(_ value: Double) -> String {
        let safe = value.isFinite ? max(value, 0) : 0
        return "\(Int((safe * 100).rounded()))%"
    }

    // MARK: - Sync (Step 13)

    @ViewBuilder
    private var syncCard: some View {
        settingsCard(title: "Sync") {
            let model = app.syncStatusModel
            if let storeError = model.storeErrorText {
                disabledSyncContent(error: storeError)
            } else {
                enabledSyncContent(model: model)
            }
        }
    }

    private func enabledSyncContent(model: SyncStatusModel) -> some View {
        let issues = model.issueRows
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(syncStatusColor(model))
                    .frame(width: 8, height: 8)
                Text(model.statusLine)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
            }
            Text(model.countSummary)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)

            HStack(alignment: .top, spacing: 22) {
                syncFact("Connection", model.connectivityLabel)
                syncFact("Remote changes", model.remoteModeLabel)
                syncFact("Last confirmed", model.lastConfirmedRelative)
                Spacer(minLength: 0)
            }

            if let error = model.lastErrorText {
                Text("Last error: \(error)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Needs attention")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                        Spacer(minLength: 0)
                        if issues.count > 1 {
                            Button("Retry all") {
                                Task { await app.retryAllFailedSyncRows() }
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                        }
                    }
                    ForEach(issues) { row in
                        syncIssueRow(row)
                    }
                }
                .padding(.top, 2)
            }

            HStack(spacing: 10) {
                Button {
                    Task { await app.refreshSyncNow() }
                } label: {
                    Label("Refresh now", systemImage: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))

                Button {
                    Task { await app.clearLocalHistory() }
                } label: {
                    Label("Clear local history", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))

                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            Text("Does not change Plex watch state.")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
        }
    }

    // MARK: - Downloads (Phase 6 Step 12)

    private var downloadsCard: some View {
        settingsCard(title: "Downloads") {
            locationRow
            storageRow
            variantRow

            HStack(spacing: 10) {
                Button {
                    revealDownloadsFolder()
                } label: {
                    Label("Reveal folder", systemImage: "folder")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                .disabled(locationRoot == nil)

                Button {
                    clearConfirming = true
                } label: {
                    Label("Clear finished", systemImage: "trash")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9,
                                             hoverFill: theme.danger.opacity(0.16)))
                .foregroundStyle(theme.danger)

                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            Text("Downloads play offline from this Mac and never change Plex watch state.")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
        }
    }

    /// The resolved downloads root for display/reveal (nil only when a
    /// custom bookmark cannot be resolved — the row surfaces the message).
    private var locationRoot: URL? {
        app.downloads.location.resolveRoot(
            kind: app.downloads.location.hasCustomBookmark ? .custom : .container)
    }

    private var locationRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Location")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Button("Change…") {
                    if app.downloads.location.pickFolder() != nil {
                        Task { await app.downloads.updateLocation() }
                    }
                }
                .font(.system(size: 12.5, weight: .semibold))
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))

                if app.downloads.location.hasCustomBookmark {
                    Button("Reset") {
                        app.downloads.location.reset()
                        Task { await app.downloads.updateLocation() }
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                }
            }
            switch app.downloads.locationState {
            case .container:
                Text(locationRoot?.path ?? "App application-support folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
                    .textSelection(.enabled)
            case .custom:
                Text(locationRoot?.path ?? "Chosen folder (unresolved)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
                    .textSelection(.enabled)
            case .unavailable(let message):
                Text(message + " Choose a new folder or reset to the app folder.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var storageRow: some View {
        let summary = app.downloads.storageSummary
        return HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
            Text(storageText(summary))
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private func storageText(_ summary: DownloadsStorageSummary) -> String {
        var parts: [String] = []
        parts.append("Using \(Format.fileSize(summary.usedBytes) ?? "0 bytes")")
        if let available = summary.availableBytes {
            parts.append("\(Format.fileSize(available) ?? "0 bytes") free")
        }
        return parts.joined(separator: " · ")
    }

    /// Default variant picker + the Compatible (Beta) toggle. Selecting
    /// Compatible as the default switches the toggle on (the two controls
    /// never disagree); switching the toggle off resets the default to
    /// Original. The toggle defaults OFF — the `/downloadQueue` API shapes
    /// are provisional until the live probe captures fixtures (PLAN §9).
    private var variantRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Default variant")
                    .font(.system(size: 13.5))
                    .foregroundStyle(theme.textPrimary)
                Spacer()
                Picker("", selection: defaultVariantBinding) {
                    Text("Original file").tag(DownloadVariant.original)
                    Text("Server-transcoded (Compatible)").tag(DownloadVariant.compatible)
                }
                .pickerStyle(.menu)
                .frame(width: 280)
                .labelsHidden()
            }
            Toggle("Allow Compatible (transcoded) downloads (Beta)", isOn: compatibleBinding)
                .font(.system(size: 13))
                .foregroundStyle(theme.textPrimary)
            Text(compatibleEnabledDescription)
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var defaultVariantBinding: Binding<DownloadVariant> {
        Binding(
            get: { app.downloads.preferences.defaultVariant },
            set: { newValue in
                var preferences = app.downloads.preferences
                preferences.defaultVariant = newValue
                // Keeping the toggle in sync avoids a dead "default is
                // Compatible but it's disabled" state.
                if newValue == .compatible { preferences.compatibleEnabled = true }
                app.downloads.preferences = preferences
            }
        )
    }

    private var compatibleBinding: Binding<Bool> {
        Binding(
            get: { app.downloads.preferences.compatibleEnabled },
            set: { newValue in
                var preferences = app.downloads.preferences
                preferences.compatibleEnabled = newValue
                if !newValue && preferences.defaultVariant == .compatible {
                    preferences.defaultVariant = .original
                }
                app.downloads.preferences = preferences
            }
        )
    }

    private var compatibleEnabledDescription: String {
        if app.downloads.preferences.compatibleEnabled {
            return "Compatible downloads ask the server to transcode a playable copy. "
                 + "Dolby Vision Profile 5 items are never offered. The queue API is "
                 + "provisional until verified against a live server."
        }
        return "Off (default). Turn on to offer server-transcoded downloads for items "
             + "that cannot play the original file directly."
    }

    private func revealDownloadsFolder() {
        guard let root = locationRoot else { return }
        NSWorkspace.shared.open(root)
    }

    private func clearFinishedDownloads() async {
        do {
            try await app.downloads.clearFinished()
            app.showToast("Finished downloads cleared.", style: .success)
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }

    private func disabledSyncContent(error: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.warning)
                Text("Sync is disabled")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
            }
            Text(error)
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text("Browsing and playback keep working; Plex remains authoritative. Resetting deletes this Mac's shared local database (pending sync activity, cached watch state, local history, download rows and watchlist cache) and starts a fresh one. Downloaded media files are not deleted. Your Plex watch state is not changed.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                // Q14: explicit user-tapped reset only — never automatic.
                Task { await app.resetSyncDatabase() }
            } label: {
                Label("Reset local database", systemImage: "trash")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(HoverButtonStyle(theme: theme, radius: 9, hoverFill: theme.danger.opacity(0.16)))
            .foregroundStyle(theme.danger)
        }
    }

    private func syncFact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(theme.textTertiary)
            Text(value)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.textPrimary)
        }
    }

    private func syncStatusColor(_ model: SyncStatusModel) -> Color {
        if model.hasIssues { return theme.danger }
        if model.pending + model.sending + model.unconfirmed > 0 { return theme.accent }
        switch model.connectivity {
        case .offline, .needsAuth: return theme.warning
        case .unknown, .online: return theme.success
        }
    }

    private func syncIssueRow(_ row: SyncRowSummary) -> some View {
        let kind = SyncStatusModel.kindLabel(row.kind)
        let status = SyncStatusModel.statusLabel(row.status)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(kind) · \(row.ratingKey)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text("\(status) · \(row.attempts) attempt\(row.attempts == 1 ? "" : "s")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textSecondary)
                if let error = row.lastError {
                    Text(PlexRedactor.redact(error))
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Button("Retry") {
                    Task { await app.retrySyncRow(row) }
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                Button("Discard") {
                    Task { await app.discardSyncRow(row) }
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                .foregroundStyle(theme.danger)
            }
            .font(.system(size: 11.5, weight: .semibold))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(theme.chip)
        )
    }

    // MARK: - Artwork Cache

    private var artworkCacheCard: some View {
        settingsCard(title: "Artwork Cache") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Disk cache limit")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Downsampled poster artwork kept on this Mac so pages render without refetching. Off disables the disk tier; lowering evicts the least-recently-used artwork first.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Picker("", selection: Binding(
                        get: { artworkCacheLimitMB },
                        set: { newValue in
                            artworkCacheLimitMB = newValue
                            Task {
                                await PlexImageLoader.shared.updateDiskLimit(megabytes: newValue)
                                artworkCacheUsageBytes =
                                    await PlexImageLoader.shared.diskUsageBytes()
                            }
                        }
                    )) {
                        Text("Off").tag(0)
                        Text("128 MB").tag(128)
                        Text("256 MB").tag(256)
                        Text("512 MB").tag(512)
                        Text("1 GB").tag(1024)
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    Text(artworkCacheUsageText)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            .task {
                artworkCacheUsageBytes = await PlexImageLoader.shared.diskUsageBytes()
            }
        }
    }

    private var artworkCacheUsageText: String {
        guard let bytes = artworkCacheUsageBytes else { return "—" }
        return String(format: "On disk: %.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: - Updates (Sparkle)

    private var updatesCard: some View {
        settingsCard(title: "Updates") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Check for updates automatically")
                        .font(.system(size: 13.5))
                        .foregroundStyle(theme.textPrimary)
                    Text("Looks for a new release about once a day while Amberclad is running.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { app.updater.automaticallyChecksForUpdates },
                    set: { app.updater.setAutomaticallyChecksForUpdates($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }

            Divider()
                .overlay(theme.hairline)

            HStack {
                Text("Updates are verified with a signed EdDSA appcast before they install.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button {
                    app.updater.checkForUpdates()
                } label: {
                    Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                .disabled(!app.updater.canCheckForUpdates)
                .opacity(app.updater.canCheckForUpdates ? 1 : 0.5)
            }
        }
    }

    // MARK: - About

    private var aboutCard: some View {
        settingsCard(title: "About") {
            infoRow("Version", "\(AppState.productVersion) (build \(AppState.productBuild))")
            infoRow("Bundle", "com.amberclad.app")
            infoRow("Platform", "macOS 26.4+ · Apple silicon · Swift 6")
            Text("Playback, watch-state sync and Downloads & offline land across phases.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .padding(.top, 2)
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.textTertiary)
                .textSelection(.enabled)
        }
    }

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(theme, radius: 13)
    }
}

/// One account server row in the Settings Servers card (gap increment #4):
/// the active server shows a check + "Active"; others are tappable to
/// switch. Mirrors the ServerPickerView row language, denser for Settings.
private struct ServerSwitchRow: View {
    let server: PlexServer
    let isActive: Bool
    let onSwitch: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onSwitch) {
            HStack(spacing: 10) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                    .font(.system(size: 13))
                    .foregroundStyle(isActive ? theme.accent : theme.textSecondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text(server.owned ? "Owned server" : "Shared server")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
                if isActive {
                    Text("Active")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }
                if server.presence {
                    Circle().fill(theme.success).frame(width: 7, height: 7)
                        .help("Online")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovering && !isActive ? theme.hover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isActive)
        .onHover { hovering = $0 }
    }
}