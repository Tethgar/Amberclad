import AppKit
import PlaybackKit
import SwiftUI

/// Shared bottom-chrome geometry. `SkipOverlayView` uses the same metrics to
/// keep its pill and undo banner clear of the scrub rail in every mode.
enum PlayerChromeMetrics {
    static let bottomInset: CGFloat = 14
    static let rowSpacing: CGFloat = 4
    static let capsuleVerticalPadding: CGFloat = 4
    static let controlHeight: CGFloat = 32
    static let scrubBarHeight: CGFloat = 20
    /// Gap between the top of the scrub rail and the skip overlay's lower edge.
    static let skipOverlayGap: CGFloat = 12

    /// Distance from the bottom of the stage to the top of the scrub rail.
    static var scrubBarTopFromBottom: CGFloat {
        bottomInset + capsuleVerticalPadding * 2 + controlHeight + rowSpacing + scrubBarHeight
    }

    /// Minimum distance from the stage bottom for skip pill / undo banner.
    static var skipOverlayBottomClearance: CGFloat {
        scrubBarTopFromBottom + skipOverlayGap
    }
}

/// Bottom player chrome styled after SwiftTube's `PlayerChrome` /
/// `PlayerControlsBar` / `PlayerScrubBar` (reference:
/// `SwifTube/Player/PlayerSurface.swift`): a full-width scrub rail directly
/// above a single 17pt-radius Liquid Glass control capsule (8pt horizontal /
/// 4pt vertical padding, 4pt row spacing), 32×32 icon buttons with 15pt
/// semibold glyphs (17pt for play/pause) and glyph-brightening hover (no gray
/// hover tile), 30pt menu labels, outer 14pt horizontal/bottom + 26pt top
/// insets.
///
/// Amberclad's control set — Play/Pause, back/forward 10s, time, subtitles,
/// audio, version/quality, PiP, Dynamic Theater aspect lock (when enabled),
/// full-screen stage (full-screen modes only), native full screen, More
/// (Playback Info / Copy Diagnostics / Stop & Back). The mini-player chrome
/// button is intentionally omitted (functionality remains on `I`); SwiftTube-
/// only controls (mute/volume slider, speed, text CC/Auto/1x labels, theater)
/// are not ported.
struct PlayerChrome: View {
    let playback: PlaybackCoordinator
    /// Native window full screen (F) — unchanged from Phase 2.
    let isFullScreen: Bool
    /// In-window full-screen stage (⇧⌘F).
    let isStageFullscreen: Bool
    let onShowInfo: () -> Void
    let onToggleStageFullscreen: () -> Void
    let onToggleFullScreen: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    /// Volume popover visibility (gap increment #3).
    @State private var showVolumePopover = false
    /// Pre-mute volume remembered by the Mute toggle; Unmute restores it.
    @State private var preMuteVolume: Float = 1.0
    /// Subtitle search panel visibility (gap increment #1).
    @State private var showSubtitleSearch = false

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

    private var displayedTime: Double {
        min(max(playback.currentTime, 0), max(playback.duration, 0))
    }

    var body: some View {
        VStack(spacing: PlayerChromeMetrics.rowSpacing) {
            ScrubBar(
                currentTime: playback.currentTime,
                duration: playback.duration,
                buffered: playback.bufferedPosition,
                markers: markers,
                chapters: chapterSpans,
                isEnabled: playback.failure == nil && playback.duration > 0,
                onScrubbingChanged: { active in
                    app.chromeActivity.setScrubbing(active)
                },
                onSeek: { seconds in playback.seek(to: seconds) },
                previewFrameProvider: { seconds in
                    await playback.scrubPreviewImage(at: seconds)
                },
                previewIdentity: playback.item?.ratingKey ?? "",
                previewEndProvider: {
                    await playback.endScrubPreview()
                }
            )

            HStack(spacing: 4) {
                PlayerIconButton(
                    symbol: playback.isPlaying ? "pause.fill" : "play.fill",
                    help: playback.isPlaying ? "Pause (Space)" : "Play (Space)",
                    size: 17,
                    showsTooltip: false
                ) {
                    playback.togglePlayPause()
                }

                PlayerIconButton(symbol: "gobackward.10", help: "Back 10 seconds (J)",
                                 showsTooltip: false) {
                    playback.skip(by: -10)
                }
                PlayerIconButton(symbol: "goforward.10", help: "Forward 10 seconds (L)",
                                 showsTooltip: false) {
                    playback.skip(by: 10)
                }

                // SwiftTube's PlayerTimeLabel: 12pt medium monospaced digits,
                // white 85%, with the call site's leading inset.
                Text("\(PlayerTime.format(displayedTime)) / \(PlayerTime.format(playback.duration))")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.85))
                    .lineLimit(1)
                    .padding(.leading, 8)

                Spacer(minLength: 8)

                subtitleMenu
                audioMenu
                versionMenu
                // Gap increment #3: speed + volume sit with the track menus.
                speedMenu
                volumeControl

                PlayerIconButton(
                    symbol: playback.isPiPActive ? "pip.exit" : "pip.enter",
                    help: playback.isPiPPossible
                        ? "Picture in Picture (⇧⌘P)"
                        : "Picture in Picture is not available yet",
                    disabled: !playback.isPiPPossible
                ) {
                    playback.togglePiP()
                }

                if app.playerPreferences.dynamicTheaterEnabled {
                    aspectLockButton
                }

                // Full-screen Stage is only offered in full-screen mode:
                // hidden while the player is windowed (user request 2026-12-29);
                // shown in native window full screen and while the stage itself
                // is active (as its exit control).
                if isFullScreen || isStageFullscreen {
                    PlayerIconButton(
                        symbol: isStageFullscreen ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                        help: isStageFullscreen
                            ? "Exit Full-screen Stage (Esc)"
                            : "Full-screen Stage (⇧⌘F)",
                        active: isStageFullscreen
                    ) {
                        onToggleStageFullscreen()
                    }
                }

                PlayerIconButton(
                    symbol: isFullScreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right",
                    help: isFullScreen ? "Exit Full Screen (Esc / F)" : "Full Screen (F)"
                ) {
                    onToggleFullScreen()
                }

                moreMenu
            }
            .padding(.horizontal, 8)
            .padding(.vertical, PlayerChromeMetrics.capsuleVerticalPadding)
            .glassSurface(
                in: RoundedRectangle(cornerRadius: 17, style: .continuous),
                interactive: false,
                fallbackFill: .clear
            )
        }
        .padding(.horizontal, 14)
        .padding(.bottom, PlayerChromeMetrics.bottomInset)
        // Clicks in the chrome's padding/capsule background belong to the
        // chrome (never fall through to the video click-to-pause surface).
        // The 26pt top inset is applied outside this hit shape so it stays
        // click-through: the skip pill sits 12pt above the scrub rail and
        // must not lose its lower edge to the chrome's transparent top pad.
        .contentShape(Rectangle())
        .onTapGesture {}
        .padding(.top, 26)
        // Keep every in-player control white regardless of the app accent or
        // light appearance (SwiftTube parity; borderless menus inherit this).
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .onDisappear {
            showVolumePopover = false
            showSubtitleSearch = false
        }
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

    private var subtitleHelp: String {
        activeSubtitleModeLabel.map { "Subtitles (C) — \($0)" }
            ?? "Subtitles (C) — Off"
    }

    @ViewBuilder
    private var subtitleMenu: some View {
        if !playback.subtitleTracks.isEmpty || playback.canSearchSubtitles {
            Menu {
                if !playback.subtitleTracks.isEmpty {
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
                }
                // Gap increment #1: remove a search-installed (external) track
                // when it is the active one.
                if let selected = playback.selectedSubtitleTrackIndex,
                   playback.subtitleTracks.contains(where: { $0.id == selected && $0.isExternal }) {
                    Divider()
                    Button {
                        playback.removeExternalSubtitle(id: selected)
                    } label: {
                        Text("Remove Subtitle")
                    }
                }
                if playback.canSearchSubtitles {
                    // No leading divider when the search row is the first item.
                    if !playback.subtitleTracks.isEmpty {
                        Divider()
                    }
                    Button {
                        showSubtitleSearch = true
                    } label: {
                        Text("Search subtitles…")
                    }
                }
            } label: {
                menuLabel("captions.bubble",
                          dimmed: playback.selectedSubtitleTrackIndex == nil)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(subtitleHelp)
            .chromeTooltip(subtitleHelp)
            .popover(isPresented: $showSubtitleSearch, arrowEdge: .bottom) {
                SubtitleSearchPanel(playback: playback)
            }
            // Keep the chrome awake while the panel is open: pointer moves
            // inside the popover window generate no main-window activity
            // events (same hold as the volume popover).
            .onChange(of: showSubtitleSearch) { _, active in
                app.chromeActivity.setMenuTracking(active)
            }
        }
    }

    // MARK: - Audio menu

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
            .accessibilityLabel("Audio track")
            .chromeTooltip("Audio track (A — cycles tracks)")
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
            .accessibilityLabel("Version & Quality")
            .chromeTooltip("Version & Quality")
        }
    }

    // MARK: - Playback speed menu (gap increment #3)

    /// Speed options sized to the engine's current per-session cap; the active
    /// rate carries the checkmark and the glyph dims at Normal (SwiftTube
    /// menu-label idiom). Per-session: the next load resets to Normal.
    @ViewBuilder
    private var speedMenu: some View {
        Menu {
            ForEach(playback.availableRates, id: \.self) { rate in
                Button {
                    playback.setPlaybackRate(rate)
                } label: {
                    if rate == playback.playbackRate {
                        Label(PlaybackRates.label(rate), systemImage: "checkmark")
                    } else {
                        Text(PlaybackRates.label(rate))
                    }
                }
            }
        } label: {
            menuLabel("speedometer", dimmed: playback.playbackRate == PlaybackRates.normal)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!playback.active || playback.ended)
        .accessibilityLabel("Playback speed")
        .chromeTooltip("Playback Speed — \(PlaybackRates.label(playback.playbackRate))")
    }

    // MARK: - Volume control (gap increment #3)

    /// Speaker glyph toggling a dark slider popover; the persisted volume is
    /// re-asserted at every load, Mute remembers the pre-mute level.
    @ViewBuilder
    private var volumeControl: some View {
        PlayerIconButton(
            symbol: playback.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.3.fill",
            help: "Volume",
            showsTooltip: false
        ) {
            showVolumePopover.toggle()
        }
        .popover(isPresented: $showVolumePopover, arrowEdge: .bottom) {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: playback.volume <= 0.001
                          ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Slider(value: Binding(
                        get: { Double(playback.volume) },
                        set: { playback.setVolume(Float($0)) }
                    ), in: 0...1)
                    .frame(width: 150)
                    Text("\(Int((playback.volume * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 34, alignment: .trailing)
                }
                Button {
                    toggleMute()
                } label: {
                    Text(playback.volume <= 0.001 ? "Unmute" : "Mute")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.85))
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(hex: 0x18181B).opacity(0.96))
            )
            .environment(\.colorScheme, .dark)
        }
        // Keep the chrome awake while the popover is open: pointer moves inside
        // the popover window generate no main-window activity events, so
        // without this hold the chrome (and its anchor button) would fade out
        // under the still-open popover (Step 1 verifier Minor 3).
        .onChange(of: showVolumePopover) { _, active in
            app.chromeActivity.setMenuTracking(active)
        }
    }

    /// Mute remembers the pre-mute volume so Unmute restores it (1.0 when
    /// nothing was remembered).
    private func toggleMute() {
        if playback.volume <= 0.001 {
            playback.setVolume(preMuteVolume > 0.001 ? preMuteVolume : 1.0)
        } else {
            preMuteVolume = playback.volume
            playback.setVolume(0)
        }
    }

    // MARK: - More menu

    private var moreMenu: some View {
        Menu {
            Button {
                onShowInfo()
            } label: {
                Label("Playback Info", systemImage: "info.circle")
            }
            Divider()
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
            ChromeMenuLabel(systemName: "ellipsis.circle", height: 32, width: 32)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .chromeTooltip("More")
    }

    /// SwiftTube `PlayerControlsBar.menuLabel` container (30pt high, 8pt
    /// horizontal padding, 8pt rounded hit shape) adapted to Amberclad's
    /// icon-only menus; no SwiftTube CC/Auto/1x text labels are added.
    /// Hover highlights the glyph in the app accent color.
    private func menuLabel(_ systemName: String, dimmed: Bool = false) -> some View {
        ChromeMenuLabel(systemName: systemName, dimmed: dimmed)
    }

    /// QuickTime-style aspect-ratio lock for the Dynamic Theater shrunk window
    /// (default on; persisted in `PlayerPreferences`). The constraint applies
    /// only while the window is shrunk; in full-screen modes it is disabled.
    /// User decision 2026-12-29: icon is white when On, accent orange when Off;
    /// hover tooltip says only "Aspect Ratio Lock: On" / "Off".
    private var aspectLockButton: some View {
        let locked = app.playerPreferences.aspectRatioLockEnabled
        let fullScreen = isStageFullscreen || isFullScreen
        return PlayerIconButton(
            symbol: "aspectratio",
            help: fullScreen
                ? "Aspect Ratio Lock is available inline while Dynamic Theater is shrunk"
                : (locked
                   ? "Aspect Ratio Lock: On — resizing the shrunk window keeps the video's shape"
                   : "Aspect Ratio Lock: Off — resizing the shrunk window is free"),
            active: locked,
            disabled: fullScreen,
            tooltip: locked ? "Aspect Ratio Lock: On" : "Aspect Ratio Lock: Off",
            colorOverride: locked ? Color.white : theme.accent
        ) {
            var preferences = app.playerPreferences
            preferences.aspectRatioLockEnabled.toggle()
            app.playerPreferences = preferences
        }
        .accessibilityLabel("Aspect Ratio Lock")
        .accessibilityValue(locked ? "On" : "Off")
    }
}

/// SwiftTube `PlayerIconButton` geometry: 32×32 hit target, 15pt semibold
/// glyph (17pt for play/pause), white 94% (active = white). Hover brightens
/// the glyph to white instead of drawing a gray rounded hover tile — the
/// tile's left extension read as a gray glow beside the play button on the
/// dark glass capsule (user report 2026-12-29); disabled stays white 35%.
private struct PlayerIconButton: View {
    let symbol: String
    var help: String = ""
    var size: CGFloat = 15
    var active = false
    var disabled = false
    var showsTooltip = true
    var tooltip: String? = nil
    var colorOverride: Color? = nil
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.theme) private var theme

    private var iconColor: Color {
        let base = colorOverride
            ?? ((active || hovering) ? theme.accent : Color.white.opacity(0.94))
        return disabled ? base.opacity(0.35) : base
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: PlayerChromeMetrics.controlHeight,
                       height: PlayerChromeMetrics.controlHeight)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .accessibilityLabel(help)
        .accessibilityValue(disabled ? "Unavailable" : "")
        .chromeTooltip(tooltip ?? help, enabled: showsTooltip && !help.isEmpty)
    }
}

/// Chrome menu label with the SwiftTube 30pt/8pt-padding/rounded-8 container;
/// glyph brightens to the app accent color on hover. Optional fixed width for
/// the More menu's 32×32 target.
private struct ChromeMenuLabel: View {
    let systemName: String
    var dimmed = false
    var height: CGFloat = 30
    var width: CGFloat? = nil
    @State private var hovering = false
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(hovering
                ? theme.accent
                : (dimmed ? Color.white.opacity(0.6) : Color.white.opacity(0.95)))
            .padding(.horizontal, 8)
            .frame(width: width, height: height)
            .background(Color.white.opacity(0.001),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovering = $0 }
    }
}

// MARK: - Immediate hover tooltips

private enum ChromeTooltipPlacement {
    case above
    case below
}

/// Immediate dark pill tooltip for player-chrome buttons (native `.help`
/// waits ~1s and the custom PlayerChrome overlay can suppress it). Drawn as
/// an overlay so it never changes control layout or hit-testing.
private struct ChromeTooltipModifier: ViewModifier {
    let text: String
    var placement: ChromeTooltipPlacement = .above
    var enabled: Bool = true
    var alignLeading: Bool = false
    @State private var hovering = false

    private var overlayAlignment: Alignment {
        switch (placement, alignLeading) {
        case (.above, false): return .top
        case (.above, true): return .topLeading
        case (.below, false): return .bottom
        case (.below, true): return .bottomLeading
        }
    }

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 && enabled && !text.isEmpty }
            .overlay(alignment: overlayAlignment) {
                if hovering, enabled, !text.isEmpty {
                    Text(text)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.black.opacity(0.86))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                        .fixedSize()
                        // Above: clear the scrub rail (button top sits ~28pt
                        // below the rail top) so the tooltip floats above
                        // the whole chrome instead of covering the rail.
                        .offset(y: placement == .above ? -58 : 32)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .zIndex(hovering ? 50 : 0)
    }
}

private extension View {
    func chromeTooltip(_ text: String,
                       placement: ChromeTooltipPlacement = .above,
                       enabled: Bool = true,
                       alignLeading: Bool = false) -> some View {
        modifier(ChromeTooltipModifier(text: text, placement: placement, enabled: enabled,
                                       alignLeading: alignLeading))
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
    @Environment(\.theme) private var theme
    @State private var backHovering = false

    private var playback: PlaybackCoordinator { app.playback }

    private var backHelp: String {
        playback.active && playback.failure == nil && !playback.ended
            ? "Back — minimize to mini player (⌘[)"
            : "Back (⌘[)"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                app.pop()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(backHovering ? theme.accent : .white)
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(Color.black.opacity(0.45))
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                    )
            }
            .buttonStyle(.plain)
            .onHover { backHovering = $0 }
            .accessibilityLabel("Back")
            .chromeTooltip(backHelp, placement: .below, alignLeading: true)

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
        // Top-bar background clicks are chrome, not video click-to-pause.
        .contentShape(Rectangle())
        .onTapGesture {}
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
                    onToggleFullScreen: toggleFullScreen
                )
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
