import AppKit
import SwiftUI
import PlaybackKit

/// Player route content (Phase 5 Wave B Step 9; Q13 scope change): during
/// playback the player page shows **video + chrome only** — a 16:9 video
/// starting at the **top** of the window (user decision 2026-12-27:
/// top-anchored instead of vertically centered; black fill sits below when
/// the window is taller than 16:9) spanning the full window width (Q15:
/// zero side inset, so the video touches the window's rounded edges) over
/// pure black, with no
/// title/badges block, no Details / Chapters & Markers / Up Next sections and
/// no right column (episode info stays on the pre-play detail page). The 16:9
/// inline placeholder (`PlayerAnchorView`) reports its measured rect (inline
/// anchor) to the presentation controller; the single persistent
/// `AetherPlayerView` stays in the window-level `PlayerStageOverlay` and is
/// frame-driven to that rect.
///
/// The page's chrome (`PlayerPageChrome`: top bar + controls capsule) renders
/// in a RootView layer above the stage overlay and follows the model's inline
/// chrome curve + the shared auto-hide activity. Full-screen-stage chrome
/// lives in the overlay. A scroll toward the top while the page is at its top
/// drives pull-to-minimize (`PlayerPullGestureMonitor`; the fixed page has no
/// scroller, so it is always at its top); a committed pull docks the surface
/// to mini and pops this route (Q16), leaving the previous page beneath the
/// docked mini exactly like Back.
struct PlayerPage: View {
    let launch: PlaybackLaunch
    @Environment(AppState.self) private var app

    private var playback: PlaybackCoordinator { app.playback }

    /// Horizontal inset per side of the inline player fit. `0` = the video
    /// spans the full window width (user decision 2026-12-26: no black side
    /// borders); the page fill behind it is pure black.
    private static let horizontalInset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            // Step 16 (Dynamic Theater): while the window's bottom edge is
            // animating (shrinking / expanding), lay the page out against the
            // frozen pre-shrink stage height so the top-anchored hero keeps
            // the exact expanded position and size (the window's own bottom
            // edge does the clipping). Once settled shrunk, lay out against
            // the actual window size so aspect-locked or free user resizing
            // scales the video with the window (with the same 1 pt crop
            // tolerance the shrunk window uses when unlocked).
            let phase = app.dynamicTheater.phase
            let animatingWindow = phase == .shrinking || phase == .expanding
            let pinnedHeight = animatingWindow ? app.dynamicTheater.pinnedInlineHeight : nil
            let layoutHeight = pinnedHeight ?? proxy.size.height
            let fitted = fittedPlayerSize(
                in: CGSize(width: proxy.size.width, height: layoutHeight),
                allowBottomCrop: phase == .shrunk
            )
            ZStack {
                Color.black
                PlayerAnchorView(controller: app.presentation)
                    .frame(width: fitted.width, height: fitted.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                // Standard player behaviour: click anywhere in the video
                // viewport to pause/resume. Chrome, skip pills and cards sit
                // in layers above and consume their own clicks first.
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: fitted.width, height: fitted.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .onTapGesture {
                        guard playback.active, playback.failure == nil, !playback.ended else { return }
                        playback.togglePlayPause()
                    }
                    .accessibilityHidden(true)

                keyboardShortcuts
            }
            .frame(width: proxy.size.width, height: layoutHeight, alignment: .top)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(PlayerPullGestureMonitor(controller: app.presentation))
        }
        .ignoresSafeArea()
        .background(Color.black)
        .onAppear {
            // Idempotent: hidden -> waits for the measured inline anchor;
            // mini -> measured restore toward this page's anchor. `play()` and
            // `restorePlayer()` also call this before the page lays out.
            app.presentation.activate()
        }
    }

    // MARK: - Inline fit

    /// 16:9 size fitted inside the full page width (no side inset): full
    /// width when the window is wide enough, else height-limited and
    /// centered horizontally. The fit is laid out **top-anchored** (video at
    /// the window top, black fill below); pure black surrounds it.
    private func fittedPlayerSize(in size: CGSize, allowBottomCrop: Bool = false) -> CGSize {
        let pageWidth = max(size.width, 1)
        let pageHeight = max(size.height, 1)
        let contentWidth = max(pageWidth - Self.horizontalInset * 2, 1)
        let fullWidthHeight = contentWidth * 9.0 / 16.0
        // The collapsed window intentionally crops the video bottom by 1 pt
        // when unlocked; treat that as a full-width fit so settling into
        // `.shrunk` does not narrow the video by ~2 px.
        let idealWidth = allowBottomCrop && pageHeight >= fullWidthHeight - DynamicTheaterGeometry.bottomPixelCrop
            ? contentWidth
            : min(contentWidth, pageHeight * 16.0 / 9.0)
        let fittedWidth = max(idealWidth, 1)
        return CGSize(width: fittedWidth, height: fittedWidth * 9.0 / 16.0)
    }

    // MARK: - Keyboard (F native window full screen, Esc cascade only)
    //
    // All transport keys (Space/K/P, ←/→, J/L, C, A, ⇧S, N) and the mini
    // toggle (`I`) are hoisted to `PlayerKeyboardShortcuts` at RootView so
    // they work while docked as mini too; they are deliberately NOT repeated
    // here so each key fires exactly once (Step 13). This page keeps the two
    // route-scoped keys: `F` = native window full screen (`⇧⌘F` full-screen
    // stage stays a View-menu shortcut) and `Esc` = the Step 9 cascade
    // (`PlayerEscapeCascade`: stage fullscreen → native full screen →
    // Back/minimize). No theater key exists (Q14).

    private var keyboardShortcuts: some View {
        ZStack {
            Button("") { toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [])
            Button("") { escapeAction() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }

    // MARK: - Window / Esc helpers

    private func toggleFullScreen() {
        (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil)
    }

    /// Esc cascade (Step 9): stage-fullscreen → exit stage-fullscreen; otherwise
    /// existing behavior (native window full-screen exit, otherwise
    /// Back/minimize via `app.pop()`).
    private func escapeAction() {
        switch PlayerEscapeCascade.action(for: app.presentation.output.phase) {
        case .exitStageFullscreen:
            app.presentation.toggleFullscreenStage()
        case .existing:
            let window = NSApp.keyWindow ?? NSApp.mainWindow
            if window?.styleMask.contains(.fullScreen) == true {
                window?.toggleFullScreen(nil)
            } else {
                app.pop()
            }
        }
    }
}

/// Page-level player chrome (top bar + controls capsule) rendered in a
/// RootView layer ABOVE `PlayerStageOverlay`. Same chrome the Player page
/// drew before; keeping it above the stage lets the persistent video surface
/// render beneath all controls. Always mounted in RootView; renders nothing
/// unless the player route is on top and the inline chrome family is active.
/// Opacity follows `chromeOpacities.inline` and the shared auto-hide activity;
/// hit-testing follows the model's inline chrome gate.
struct PlayerPageChrome: View {
    @Environment(AppState.self) private var app
    @State private var isFullScreen = false

    private var playback: PlaybackCoordinator { app.playback }

    var body: some View {
        let output = app.presentation.output
        let inlineOpacity = output.chromeOpacities.inline
        let baseVisible = app.phase == .ready && app.isPlayerOnTop && inlineOpacity > 0.001
        let chromeVisible = baseVisible
            && app.chromeActivity.isChromeVisible(playback: playback,
                                                  preferences: app.playerPreferences)
        Group {
            if baseVisible {
                chromeContent
                    .opacity(chromeVisible ? inlineOpacity : 0)
                    .allowsHitTesting(chromeVisible && output.hitTesting.isInlineChromeHittable)
                    .animation(.easeOut(duration: 0.18), value: chromeVisible)
            } else {
                EmptyView()
            }
        }
        .task {
            let window = NSApp.keyWindow ?? NSApp.mainWindow
            isFullScreen = window?.styleMask.contains(.fullScreen) == true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
    }

    private var chromeContent: some View {
        ZStack {
            if playback.failure == nil && !playback.ended {
                VStack(spacing: 0) {
                    PlayerTopBar()
                    Spacer(minLength: 0)
                    PlayerChrome(
                        playback: playback,
                        isFullScreen: isFullScreen,
                        isStageFullscreen: false,
                        onShowInfo: { playback.infoSheetRequested = true },
                        onToggleStageFullscreen: { app.presentation.toggleFullscreenStage() },
                        onToggleFullScreen: toggleFullScreen
                    )
                }
            } else {
                VStack {
                    PlayerTopBar()
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func toggleFullScreen() {
        (NSApp.keyWindow ?? NSApp.mainWindow)?.toggleFullScreen(nil)
    }
}
