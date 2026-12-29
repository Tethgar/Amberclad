import AppKit
import PlaybackKit
import SwiftUI

/// Bottom glass capsule: scrub bar with marker ticks, transport controls,
/// elapsed/total time, subtitle / audio / version menus, PiP, Playback Info,
/// full-screen stage, native window full screen, mini player and a More menu
/// (Copy Diagnostics / Stop & Back).
struct PlayerChrome: View {
    let playback: PlaybackCoordinator
    /// Native window full screen (F) — unchanged from Phase 2.
    let isFullScreen: Bool
    /// In-window full-screen stage (⇧⌘F).
    let isStageFullscreen: Bool
    let onShowInfo: () -> Void
    let onToggleStageFullscreen: () -> Void
    let onToggleFullScreen: () -> Void
    let onMinimize: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    private var markers: [PlaybackMarker] {
        guard let item = playback.item else { return [] }
        return PlaybackMarkers.markers(from: item)
    }

    /// Chapter segments/ticks for the scrub bar: engine-reported chapters
    /// first, Plex `Chapter[]` rows only as the fallback; empty stays silent.
    private var chapterSpans: [ScrubberChapterSpan] {
        let plexChapters = playback.item.map { PlaybackMarkers.chapters(from: $0) } ?? []
        return ScrubberChapters.spans(engine: playback.chapters,
                                      plex: plexChapters,
                                      duration: playback.duration)
    }

    /// Engine-resident (seekable) ranges; empty when the engine mirror has
    /// reported none yet.
    private var residentSpans: [ScrubberFractionSpan] {
        ScrubberGeometry.residentSpans(ranges: playback.residentRanges,
                                       duration: playback.duration)
    }

    private var displayedTime: Double {
        min(max(playback.currentTime, 0), max(playback.duration, 0))
    }

    var body: some View {
        VStack(spacing: 6) {
            ScrubBar(
                currentTime: playback.currentTime,
                duration: playback.duration,
                buffered: playback.bufferedPosition,
                residentSpans: residentSpans,
                markers: markers,
                chapters: chapterSpans,
                isEnabled: playback.failure == nil && playback.duration > 0,
                onScrubbingChanged: { active in
                    app.chromeActivity.setScrubbing(active)
                },
                onSeek: { seconds in playback.seek(to: seconds) }
            )

            HStack(spacing: 8) {
                iconButton(playback.isPlaying ? "pause.fill" : "play.fill",
                           help: playback.isPlaying ? "Pause (Space)" : "Play (Space)") {
                    playback.togglePlayPause()
                }
                .frame(width: 34, height: 34)

                iconButton("gobackward.10", help: "Back 10 seconds (J)") {
                    playback.skip(by: -10)
                }
                iconButton("goforward.10", help: "Forward 10 seconds (L)") {
                    playback.skip(by: 10)
                }

                Text("\(PlayerTime.format(displayedTime)) / \(PlayerTime.format(playback.duration))")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 6)

                subtitleMenu

                audioMenu

                versionMenu

                iconButton(playback.isPiPActive ? "pip.exit" : "pip.enter",
                           help: playback.isPiPPossible ? "Picture in Picture (⇧⌘P)" : "Picture in Picture is not available yet",
                           disabled: !playback.isPiPPossible) {
                    playback.togglePiP()
                }

                iconButton("info.circle", help: "Playback Info") {
                    onShowInfo()
                }

                if app.playerPreferences.dynamicTheaterEnabled {
                    aspectLockButton
                }

                iconButton(isStageFullscreen ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                           help: isStageFullscreen ? "Exit Full-screen Stage (Esc)" : "Full-screen Stage (⇧⌘F)",
                           active: isStageFullscreen) {
                    onToggleStageFullscreen()
                }

                iconButton("rectangle.bottomthird.inset.filled", help: "Mini Player") {
                    onMinimize()
                }

                iconButton(isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           help: isFullScreen ? "Exit Full Screen (Esc / F)" : "Full Screen (F)") {
                    onToggleFullScreen()
                }

                moreMenu
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassSurface(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: Color.white.opacity(0.06),
            fallbackFill: Color.black.opacity(0.58),
            fallbackStroke: Color.white.opacity(0.16),
            fallbackShadow: Color.black.opacity(0.35),
            fallbackShadowRadius: 16,
            fallbackShadowY: 6
        )
    }

    // MARK: - Subtitles menu (Step 6 bridge data already exposed)

    /// Active track's delivery mode label ("Engine native" / "Overlay" /
    /// "Burn-in") for the menu tooltip; nil when subtitles are off.
    private var activeSubtitleModeLabel: String? {
        guard let id = playback.selectedSubtitleTrackIndex,
              let track = playback.subtitleTracks.first(where: { $0.id == id }) else { return nil }
        if playback.subtitlesBurnedIn { return SubtitleTrackPresentation.burnInModeLabel }
        return track.modeLabel
    }

    @ViewBuilder
    private var subtitleMenu: some View {
        if !playback.subtitleTracks.isEmpty {
            Menu {
                Button {
                    playback.clearSubtitles()
                } label: {
                    if playback.selectedSubtitleTrackIndex == nil {
                        Label("Off", systemImage: "checkmark")
                    } else {
                        Text("Off")
                    }
                }
                Divider()
                ForEach(playback.subtitleTracks) { track in
                    Button {
                        playback.selectSubtitleTrack(id: track.id)
                    } label: {
                        // `track.title` ends with the honest delivery-mode
                        // label: "Engine native", "Overlay" or "Burn-in".
                        if track.id == playback.selectedSubtitleTrackIndex {
                            Label(track.title, systemImage: "checkmark")
                        } else {
                            Text(track.title)
                        }
                    }
                }
            } label: {
                menuLabel("captions.bubble")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(activeSubtitleModeLabel.map { "Subtitles (C) — \($0)" }
                  ?? "Subtitles (C) — Off")
        }
    }

    // MARK: - Audio menu (unchanged)

    @ViewBuilder
    private var audioMenu: some View {
        if playback.audioTracks.isEmpty {
            EmptyView()
        } else {
            Menu {
                ForEach(playback.audioTracks) { track in
                    Button {
                        playback.selectAudioTrack(id: track.id)
                    } label: {
                        if track.id == playback.selectedAudioTrackIndex {
                            Label(track.title, systemImage: "checkmark")
                        } else {
                            Text(track.title)
                        }
                    }
                }
            } label: {
                menuLabel("waveform.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Audio track (A — cycles tracks)")
        }
    }

    // MARK: - Version menu (Step 9)

    @ViewBuilder
    private var versionMenu: some View {
        if !playback.availableVersions.isEmpty
            || playback.canSwitchVersion || playback.canLowerQuality {
            Menu {
                PlayerVersionMenuContent.items(playback: playback)
            } label: {
                menuLabel("slider.horizontal.3")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Version & Quality")
        }
    }

    // MARK: - More menu

    private var moreMenu: some View {
        Menu {
            Button {
                playback.copyDiagnostics()
            } label: {
                Label("Copy Diagnostics", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                app.stopPlaybackAndBack()
            } label: {
                Label("Stop & Back", systemImage: "xmark.circle")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }

    private func menuLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 28, height: 28)
            .contentShape(Circle())
    }

    /// QuickTime-style aspect-ratio lock for the Dynamic Theater shrunk window
    /// (default on; persisted in `PlayerPreferences`). The constraint applies
    /// only while the window is shrunk; in full-screen modes it is disabled.
    private var aspectLockButton: some View {
        let locked = app.playerPreferences.aspectRatioLockEnabled
        let fullScreen = isStageFullscreen || isFullScreen
        return iconButton(
            "aspectratio",
            help: fullScreen
                ? "Aspect Ratio Lock is available inline while Dynamic Theater is shrunk"
                : (locked
                   ? "Aspect Ratio Lock: On — resizing the shrunk window keeps the video's shape"
                   : "Aspect Ratio Lock: Off — resizing the shrunk window is free"),
            active: locked,
            disabled: fullScreen
        ) {
            var preferences = app.playerPreferences
            preferences.aspectRatioLockEnabled.toggle()
            app.playerPreferences = preferences
        }
        .accessibilityLabel("Aspect Ratio Lock")
        .accessibilityValue(locked ? "On" : "Off")
    }

    private func iconButton(_ systemName: String, help: String, active: Bool = false,
                            disabled: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(disabled ? 0.35 : 0.92))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(active ? 0.18 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }
}

/// Version menu items shared by the full player chrome and the docked mini
/// capsule: available media versions/parts (checkmark on the active one) plus
/// Switch Version / Lower Quality gated on the coordinator's ladder hooks.
/// A `@ViewBuilder` helper (not a wrapper View) so `Menu` flattens the
/// buttons directly into menu items.
@MainActor
enum PlayerVersionMenuContent {
    @ViewBuilder
    static func items(playback: PlaybackCoordinator) -> some View {
        ForEach(playback.availableVersions) { option in
            Button {
                playback.switchToVersion(mediaIndex: option.mediaIndex,
                                         partIndex: option.partIndex)
            } label: {
                if option.isCurrent {
                    Label(option.title, systemImage: "checkmark")
                } else {
                    Text(option.title)
                }
            }
            .disabled(!playback.active || playback.ended)
        }
        if playback.canSwitchVersion {
            Divider()
            Button {
                playback.switchToFallback()
            } label: {
                Label("Switch Version", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(!playback.active)
        }
        if playback.canLowerQuality {
            Button {
                playback.switchToFallback()
            } label: {
                Label("Lower Quality", systemImage: "arrow.down.circle")
            }
            .disabled(!playback.active)
        }
    }
}

/// Player page top bar: back, title, subtitle and format badges. Shared by
/// the inline page chrome and the overlay full-screen-stage chrome.
struct PlayerTopBar: View {
    @Environment(AppState.self) private var app

    private var playback: PlaybackCoordinator { app.playback }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                app.pop()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(Color.black.opacity(0.45))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
            .help(playback.active && playback.failure == nil && !playback.ended
                  ? "Back — minimize to mini player (⌘[)"
                  : "Back (⌘[)")

            VStack(alignment: .leading, spacing: 5) {
                if !playback.title.isEmpty {
                    Text(playback.title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                }
                if !playback.subtitle.isEmpty {
                    Text(playback.subtitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                }
                if !playback.badges.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(playback.badges, id: \.self) { badge in
                                Text(badge)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule(style: .continuous).fill(Color.black.opacity(0.5)))
                                    .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                                    .fixedSize()
                            }
                        }
                    }
                    .frame(maxWidth: 520, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                }
                // Phase 6: local-file playback chip — this session plays a
                // downloaded file from this Mac (no server stream). Badge
                // styling matches the format badges above.
                if playback.isLocalPlayback {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("Offline · Downloaded")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule(style: .continuous).fill(Color.black.opacity(0.5)))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                    .fixedSize()
                }
            }
            Spacer(minLength: 0)
            // Step 14: single status chip for active advisories (warnings
            // first). Lives in the top bar, so it follows the chrome
            // auto-hide curve + hit-test gate of whichever chrome hosts this
            // bar (inline page chrome or full-screen stage chrome) and never
            // sits over the video's center. Hidden in mini (too small; ⌘I
            // still opens Playback Info there).
            if let chip = AdvisoryStatusChip.summary(from: playback.advisories) {
                AdvisoryChipButton(summary: chip) {
                    playback.infoSheetRequested = true
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }
}

/// The player chrome's single advisory status chip: one capsule for any
/// number of active advisories — the highest-severity / first row's compact
/// label plus "+N" for the remaining rows, with every active row's full text
/// in the tooltip (`.help`) and VoiceOver value. Clicking opens Playback
/// Info. Severity tint: warning = theme accent warning, info = white.
private struct AdvisoryChipButton: View {
    let summary: AdvisoryChipSummary
    let action: () -> Void
    @Environment(\.theme) private var theme

    private var tint: Color {
        summary.primary.severity == .warning ? theme.warning : Color.white.opacity(0.88)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: summary.systemImage)
                    .font(.system(size: 10.5, weight: .bold))
                Text(summary.label)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if summary.additionalCount > 0 {
                    Text("+\(summary.additionalCount)")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.58)))
            .overlay(Capsule(style: .continuous).strokeBorder(tint.opacity(0.5), lineWidth: 1))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(summary.help + "\nClick for Playback Info (⌘I).")
        .accessibilityLabel("Playback advisory")
        .accessibilityValue(summary.help)
    }
}

/// Full-screen-stage chrome rendered inside `PlayerStageOverlay`
/// (never `PlayerPageChrome`, whose opacity follows the inline family). The
/// overlay drives its opacity and hit-testing from the presentation output's
/// fullscreen chrome opacity and hit-testing gate.
struct PlayerStageChrome: View {
    let isStageFullscreen: Bool
    @Environment(AppState.self) private var app
    @State private var isNativeFullScreen = false

    private var playback: PlaybackCoordinator { app.playback }

    var body: some View {
        VStack(spacing: 0) {
            PlayerTopBar()
            Spacer(minLength: 0)
            if playback.failure == nil && !playback.ended {
                PlayerChrome(
                    playback: playback,
                    isFullScreen: isNativeFullScreen,
                    isStageFullscreen: isStageFullscreen,
                    onShowInfo: { playback.infoSheetRequested = true },
                    onToggleStageFullscreen: { app.presentation.toggleFullscreenStage() },
                    onToggleFullScreen: toggleFullScreen,
                    onMinimize: { app.minimizePlayer() }
                )
                .frame(maxWidth: 980)
                .padding(.horizontal, 20)
                .padding(.bottom, isNativeFullScreen ? 20 : 14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isNativeFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isNativeFullScreen = false
        }
    }

    private func toggleFullScreen() {
        (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil)
    }
}
