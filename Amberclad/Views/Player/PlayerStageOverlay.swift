import SwiftUI
import PlaybackKit

/// Root-level stage layer: inserted above page content and below the player's
/// page-chrome layer (`PlayerPageChrome`) and toasts.
///
/// Hosts the one persistent player surface (`PlayerStageView`, always mounted
/// so its NSView identity never changes) above the solid dark backdrop of the
/// full-screen stage (Q13), the video-anchored overlays that
/// belong on/over the hero rect (loading cover, failure/ended cards — full
/// window inline, scaled over the mini rect while docked), the floating
/// mini-player chrome (`MiniPlayerChrome`) and the full-screen-stage
/// chrome (Step 9), which follow the model's fullscreen chrome
/// opacity + hit-testing gate and the shared auto-hide activity. The mini
/// scroll-down restore monitor and the chrome activity monitor live in the
/// background.
struct PlayerStageOverlay: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let presentation = app.presentation
        let output = presentation.output
        let playback: PlaybackCoordinator = app.playback
        let preferences = app.playerPreferences
        let miniChromeOpacity = output.chromeOpacities.mini
        let fullscreenChromeOpacity = output.chromeOpacities.fullscreen
        // Solid dark backdrop (Q13): the full-screen stage renders the video
        // over pure black; its opacity follows the model's `backdropOpacity`.
        // Pure black (not a lifted dark) matches the black player page beneath.
        let backdropOpacity = min(max(output.backdropOpacity, 0), 1)
        let chromeVisible = app.chromeActivity.isChromeVisible(
            playback: playback, preferences: preferences
        )
        // Dynamic Theater (Step 16, default off): armed only once playback
        // has started (first frame ready), while the surface is steadily
        // inline on the player route with the preference on. PiP is NOT an
        // input (OQ2 user decision: the window stays shrunk during PiP,
        // SwifTube parity). Shrinking is immediate once armed (no dwell/pointer).
        let dynamicTheaterArmed = DynamicTheaterGate.isArmed(
            preferenceEnabled: preferences.dynamicTheaterEnabled,
            phase: output.phase,
            playerRouteOnTop: app.isPlayerOnTop,
            playbackStarted: playback.firstFrameReady
        )
        let cardPresented = playback.failure != nil || playback.ended
        // Live subtitle overlay (Step 10): pure UI above the persistent video
        // surface, below loading/ended/failure cards and every chrome layer.
        // Hidden while mini/hidden/closing, in PiP, or when the active track
        // is engine-native or burned in (no parallel overlay over native
        // captions). No overlay is mounted when no track is selected.
        let selectedSubtitleTrack = playback.selectedSubtitleTrackIndex.flatMap { id in
            playback.subtitleTracks.first { $0.id == id }
        }
        let hasSelectedSubtitleTrack = playback.selectedSubtitleTrackIndex != nil
        let showsSubtitleOverlay = hasSelectedSubtitleTrack && SubtitleOverlayVisibility.showsOverlay(
            phase: output.phase,
            pipActive: playback.isPiPActive,
            nativeTrackActive: selectedSubtitleTrack?.isNativelyRendered ?? false,
            burnInActive: playback.subtitlesBurnedIn
        )
        let subtitleCornerRadius: CGFloat = output.surfaceRect.map {
            let radii = $0.corners.clamped(to: $0.rect)
            // Uniform clip at the largest hero radius (SwiftUI rounded rects
            // are uniform; a non-uniform hero would need a custom shape).
            return max(radii.topLeading, radii.topTrailing,
                       radii.bottomLeading, radii.bottomTrailing)
        } ?? 0
        let subtitleStyle = SubtitleStyle(preferences: preferences)
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // 1. The solid dark backdrop sits BELOW the stage host (never
                // over the video): pure black for the full-screen stage
                // (inert: no click-to-exit intent in the model).
                if backdropOpacity > 0.001 {
                    Color.black
                        .opacity(backdropOpacity)
                        .allowsHitTesting(false)
                }

                // 2. The single persistent engine surface.
                PlayerStageView(host: playback.host, controller: presentation)
                    .frame(width: proxy.size.width, height: proxy.size.height)

                // 2b. Live subtitle overlay: above the persistent video
                // surface, below the cards and all chrome layers. Pure UI —
                // never dims/tints the video, no material/blur; hit-test
                // transparent. Tracks the hero rect in stage coordinates.
                if showsSubtitleOverlay, let surface = output.surfaceRect,
                   surface.rect.width > 1, surface.rect.height > 1 {
                    SubtitleOverlayView(
                        cues: playback.subtitleOverlayCues,
                        images: playback.subtitleCueImages,
                        currentTime: playback.currentTime,
                        style: subtitleStyle,
                        heroRect: surface.rect,
                        cornerRadius: subtitleCornerRadius
                    )
                }

                // 2c. Skip pill + undo banner (Step 11): video-anchored inside
                // the hero rect (bottom-trailing pill, bottom-leading banner),
                // lifted above the bottom chrome's scrub rail so controls never
                // cover them; above the persistent surface and subtitles,
                // below the cards and chrome. Pure UI driven by the
                // coordinator's throttled `SkipDecision` and once-per-marker
                // `SkipUndoBanner`.
                if let surface = output.surfaceRect,
                   surface.rect.width > 1, surface.rect.height > 1,
                   // The (opaque, hit-test-transparent) loading cover renders
                   // above this layer: never mount the pill/banner underneath
                   // it, or its button stays clickable through the cover.
                   !shouldShowLoadingCover(playback),
                   playback.skipBanner != nil
                    || SkipPillPresentation.model(for: playback.skipDecision) != nil {
                    SkipOverlayView(
                        heroRect: surface.rect,
                        stageSize: proxy.size,
                        phase: output.phase,
                        pipActive: playback.isPiPActive,
                        hasCard: cardPresented,
                        decision: playback.skipDecision,
                        banner: playback.skipBanner,
                        onSkip: { playback.skipActiveMarker() },
                        onNextEpisode: { playback.playNextEpisode() },
                        onUndo: { playback.undoSkip() }
                    )
                }

                // Page-level overlays that sit above the video while the player
                // route is showing (the page chrome layer and toasts stay above
                // this whole overlay).
                if app.isPlayerOnTop {
                    if let failure = playback.failure {
                        PlaybackFailureCard(failure: failure, playback: playback)
                            .padding(24)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    } else if playback.ended {
                        PlayerEndedCard(playback: playback)
                            .padding(24)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    } else if shouldShowLoadingCover(playback) {
                        loadingCover(playback)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .allowsHitTesting(false)
                    }
                } else if output.phase == .mini, let surface = output.surfaceRect {
                    // Failure/ended while docked in mini: the same cards,
                    // scaled and clipped to the mini hero rect. Expanding still
                    // works and shows the full-size card inline.
                    if let failure = playback.failure {
                        dockedCard(surface.rect) {
                            PlaybackFailureCard(failure: failure, playback: playback)
                        }
                    } else if playback.ended {
                        dockedCard(surface.rect) {
                            PlayerEndedCard(playback: playback)
                        }
                    }
                }

                // Mini player chrome (replaces the Step 7 tap-to-restore area).
                // Shown whenever the model's mini chrome opacity is live:
                // settled mini, fade-in late in a minimize flight, fade-out
                // early in a restore flight, and the mini close fade.
                if miniChromeOpacity > 0.001, let surface = output.surfaceRect {
                    miniChromeLayer(
                        presentation: presentation,
                        surface: surface,
                        opacity: miniChromeOpacity,
                        allowsHitTesting: output.hitTesting.isMiniHittable,
                        showsCard: cardPresented
                    )
                }

                // Full-screen-stage chrome lives here (never in
                // PlayerPageChrome, whose opacity follows inline). Opacity and
                // hit-testing follow the model output + shared auto-hide; no
                // phase-only shortcuts so chrome stays clickable during flights.
                if fullscreenChromeOpacity > 0.001 {
                    PlayerStageChrome(isStageFullscreen: true)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .opacity(chromeVisible ? fullscreenChromeOpacity : 0)
                        .allowsHitTesting(chromeVisible && output.hitTesting.isFullscreenChromeHittable)
                        .animation(.easeOut(duration: 0.18), value: chromeVisible)
                }
            }
        }
        .ignoresSafeArea()
        .background(MiniPlayerScrollMonitor(controller: presentation))
        .background(PlayerChromeActivityMonitor(
            activity: app.chromeActivity,
            autoHideDelay: app.playerPreferences.autoHideChromeDelay,
            app: app
        ))
        .background(DynamicTheaterWindowMonitor(
            controller: app.dynamicTheater,
            isEnabled: dynamicTheaterArmed
        ))
        .onChange(of: output.phase) { _, _ in
            // Entering/leaving the full-screen stage reveals chrome
            // for a full auto-hide delay window.
            app.chromeActivity.notePresentationChange()
        }
        .sheet(isPresented: Binding(
            get: { playback.infoSheetRequested },
            set: { playback.infoSheetRequested = $0 }
        )) {
            // Attached to the always-mounted stage overlay so Playback Info
            // (⌘I) works whether the player is inline or docked as mini.
            PlaybackInfoSheet(playback: playback)
                .environment(app)
                .environment(\.theme, theme)
        }
    }

    // MARK: - Mini chrome layer

    /// Positions the base-size mini chrome (360 pt max) over the surface rect,
    /// scaled to the current hero rect so it fades/scales with the morph.
    @ViewBuilder
    private func miniChromeLayer(presentation: PlayerPresentationController,
                                 surface: PlayerSurfaceRect,
                                 opacity: Double,
                                 allowsHitTesting: Bool,
                                 showsCard: Bool) -> some View {
        let stage = CGRect(origin: .zero, size: presentation.stageSize)
        let base = PlayerStageGeometry.miniRect(in: stage).rect
        if base.width > 1, base.height > 1 {
            let scaleX = max(0.01, surface.rect.width / base.width)
            let scaleY = max(0.01, surface.rect.height / base.height)
            MiniPlayerChrome(showsCard: showsCard)
                .frame(width: base.width, height: base.height)
                .scaleEffect(x: scaleX, y: scaleY, anchor: .topLeading)
                .position(x: surface.rect.minX + base.width / 2,
                          y: surface.rect.minY + base.height / 2)
                .opacity(opacity)
                .allowsHitTesting(allowsHitTesting)
        }
    }

    // MARK: - Docked cards (failure / ended while in mini)

    private func dockedCard<Content: View>(_ rect: CGRect,
                                           @ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Color.black.opacity(0.9)
            FitToRect { content() }
                .padding(8)
        }
        .frame(width: rect.width, height: rect.height)
        .clipShape(RoundedRectangle(cornerRadius: PlayerStageGeometry.miniCornerRadius,
                                    style: .continuous))
        .position(x: rect.midX, y: rect.midY)
    }

    // MARK: - Loading cover (moved from PlayerPage in Step 7)

    private func shouldShowLoadingCover(_ playback: PlaybackCoordinator) -> Bool {
        !playback.firstFrameReady && playback.failure == nil && !playback.ended
    }

    private func loadingCover(_ playback: PlaybackCoordinator) -> some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                if playback.active {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(Self.loadingStageLabel(playback))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                    if !playback.title.isEmpty {
                        Text([playback.title, playback.subtitle].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    if let progress = playback.startupProgress, progress > 0 {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(theme.accent)
                            .frame(width: 180)
                    }
                } else {
                    Text("Starting playback…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func loadingStageLabel(_ playback: PlaybackCoordinator) -> String {
        switch playback.startupStage ?? "" {
        case "connecting": return "Connecting to the server…"
        case "openingContainer": return "Opening the media…"
        case "analyzingStreams": return "Analyzing streams…"
        case "preparingDisplay": return "Preparing the display…"
        case "selectingRoute": return "Selecting playback route…"
        case "buildingSession": return "Building playback session…"
        case "preparingPlayback": return "Preparing playback…"
        case "awaitingFirstFrame": return "Waiting for the first frame…"
        case "presenting": return "Starting…"
        default:
            return playback.firstFrameReady ? "" : "Opening…"
        }
    }
}

/// Scales its content down to fit the proposed size (never up) and centers it.
/// Used to show the inline failure/ended cards over the docked mini rect.
private struct FitToRect<Content: View>: View {
    let content: Content
    @State private var naturalSize: CGSize = .zero

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            let scale = min(1,
                            proxy.size.width / max(naturalSize.width, 1),
                            proxy.size.height / max(naturalSize.height, 1))
            content
                .fixedSize()
                .background(
                    GeometryReader { inner in
                        Color.clear.preference(key: NaturalSizeKey.self, value: inner.size)
                    }
                )
                .onPreferenceChange(NaturalSizeKey.self) { size in
                    if size.width > 0, size.height > 0 {
                        naturalSize = size
                    }
                }
                .scaleEffect(scale)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

private struct NaturalSizeKey: PreferenceKey {
    static let defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = next
        }
    }
}

/// "Finished" card shown over the stage when the session ends on the player
/// route (moved from `PlayerPage` in Step 7; also docked over the mini rect).
///
/// Step 12 (slimmed Up Next, Q13): when a next episode was resolved for the
/// ended item (`playback.upNext != nil`), the card gains a **Next Episode**
/// action (same `playNextEpisode()` path as the credits pill and the `N` key)
/// in the same glass capsule style as Play Again / Back; the card is otherwise
/// unchanged (movies, last episodes, unresolved Up Next → no dead button).
private struct PlayerEndedCard: View {
    let playback: PlaybackCoordinator
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    /// One-shot latch for this card presentation (Step 12 verifier Minor 1):
    /// the first action wins; the card unmounts when the new session resets
    /// (`ended` clears), so the latch is fresh on every future ended card.
    @State private var actionTaken = false

    var body: some View {
        let next = playback.upNext
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(theme.success)
            Text("Finished")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
            if !playback.title.isEmpty {
                Text(playback.title)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            if let next, let caption = Self.nextEpisodeCaption(next) {
                Text(caption)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
            }
            // Gap increment #2: Up Next autoplay countdown (default on, 10 s;
            // user decision 2026-12-30). Cancel below keeps the card manual.
            if let countdown = playback.upNextAutoplayCountdown, next != nil {
                Text("Next episode in \(countdown) s")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.accent)
            }
            HStack(spacing: 8) {
                if next != nil {
                    // User request 2026-12-29: Back swapped into the leading
                    // slot, Next Episode into the trailing slot; all three use
                    // the same glass capsule style.
                    backButton

                    Button {
                        guard takeEndedCardAction() else { return }
                        playAgain()
                    } label: {
                        Label("Play Again", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(PlayerCardButtonStyle())
                    .disabled(actionTaken)

                    Button {
                        guard takeEndedCardAction() else { return }
                        playback.playNextEpisode()
                    } label: {
                        Label("Next Episode", systemImage: "forward.end.fill")
                    }
                    .buttonStyle(PlayerCardButtonStyle())
                    .disabled(actionTaken)
                } else {
                    Button {
                        guard takeEndedCardAction() else { return }
                        playAgain()
                    } label: {
                        Label("Play Again", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(AccentButtonStyle(theme: theme, radius: 10))
                    .disabled(actionTaken)

                    backButton
                }
            }
            if playback.upNextAutoplayCountdown != nil, next != nil {
                Button {
                    playback.cancelUpNextAutoplay()
                } label: {
                    Text("Cancel autoplay")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(26)
        .frame(maxWidth: 440)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(hex: 0x18181B).opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var backButton: some View {
        Button {
            backAction()
        } label: {
            Label("Back", systemImage: "chevron.left")
        }
        .buttonStyle(PlayerCardButtonStyle())
    }

    /// "Next: S1 · E2 · Title" caption for the resolved next episode; nil when
    /// the item carries neither code nor title.
    private static func nextEpisodeCaption(_ next: UpNextItem) -> String? {
        let parts = [next.episodeCode, next.episodeTitle].compactMap { part -> String? in
            guard let part, !part.isEmpty else { return nil }
            return part
        }
        return parts.isEmpty ? nil : "Next: " + parts.joined(separator: " · ")
    }

    private func playAgain() {
        guard let item = playback.item else { return }
        Task {
            await playback.start(PlaybackLaunch(
                ratingKey: item.ratingKey,
                startFromBeginning: true,
                mediaIndex: playback.activeMediaIndex,
                partIndex: playback.activePartIndex,
                downloadID: playback.launch?.downloadID))
        }
    }

    /// Claims the card's single action slot (Next Episode OR Play Again).
    /// `playNextEpisode()` nils `upNext` synchronously, which re-renders the
    /// card into the no-next layout where Play Again slides into the leading
    /// slot — without the latch, the second click of a normal double-click
    /// could hit Play Again and race a second `start` against the in-flight
    /// replacement. Back stays always available.
    private func takeEndedCardAction() -> Bool {
        guard !actionTaken else { return false }
        actionTaken = true
        return true
    }

    /// Inline (player route on top): `pop()` stops the ended session, flushes
    /// the final `stopped` and leaves the route. Docked over the mini while
    /// browsing elsewhere: stop + close the mini without popping the browse
    /// stack underneath.
    private func backAction() {
        if app.isPlayerOnTop {
            app.pop()
        } else {
            app.stopPlaybackAndBack()
        }
    }
}
