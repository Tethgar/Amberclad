import AppKit
import SwiftUI

@main
struct AmbercladApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .onAppear {
                    // Quit-time bounded flush + sleep/wake/activation hooks.
                    appDelegate.attach(app: app)
                }
        }
        .defaultSize(width: 1440, height: 900)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            UpdateCommands(app: app)
            PlaybackCommands(app: app)
            ViewPresentationCommands(app: app)
        }
    }
}

/// App-menu update entry point (Sparkle): manual check for updates. The
/// schedule and automatic checks live in `AppUpdater` / Info.plist; this only
/// exposes the standard `Check for Updates…` action.
struct UpdateCommands: Commands {
    let app: AppState

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                app.updater.checkForUpdates()
            }
            .disabled(!app.updater.canCheckForUpdates)
        }
    }
}

/// Playback menu: transport, PiP, Next Episode, Subtitles/Audio track menus
/// (same lists + honest mode labels as the chrome menus; `C`/`A` cycle),
/// Playback Info (⌘I) and explicit Stop (⌘.). Every item has an honest
/// disabled state. No theater item exists (Q14); full-screen stage stays on
/// the View menu (⇧⌘F).
struct PlaybackCommands: Commands {
    let app: AppState

    private var playback: PlaybackCoordinator { app.playback }

    var body: some Commands {
        CommandMenu("Playback") {
            Button(playback.isPlaying ? "Pause" : "Play") {
                playback.togglePlayPause()
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(!playback.active || playback.failure != nil)

            Button(playback.isPiPActive ? "Exit Picture in Picture" : "Picture in Picture") {
                playback.togglePiP()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!playback.isPiPPossible)

            Divider()

            Button("Next Episode") {
                playback.playNextEpisode()
            }
            .disabled(!playback.canPlayNextEpisode)

            Menu("Subtitles") {
                playbackMenuSubtitleItems
            }
            .disabled(!playback.active || playback.failure != nil
                || playback.subtitleTracks.isEmpty)

            Menu("Audio") {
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
            }
            .disabled(!playback.active || playback.failure != nil
                || playback.audioTracks.isEmpty)

            Divider()

            Button("Playback Info…") {
                playback.infoSheetRequested = true
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(!playback.active)

            Button("Stop Playback") {
                // Explicit stop: flushes the final `stopped` timeline and, when
                // the player route is on top, returns to the previous route.
                // (Back/⌘[ alone minimizes to the mini player while active.)
                app.stopPlaybackAndBack()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!playback.active)
        }
    }

    /// Off + every engine subtitle track, each row carrying the same honest
    /// delivery-mode label the chrome menu shows.
    @ViewBuilder
    private var playbackMenuSubtitleItems: some View {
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
                if track.id == playback.selectedSubtitleTrackIndex {
                    Label(track.title, systemImage: "checkmark")
                } else {
                    Text(track.title)
                }
            }
        }
    }
}

/// View-menu presentation items: Mini Player (minimize ⇄ restore) and the
/// in-window Full-screen Stage (⇧⌘F). Native window full screen stays on the
/// Window menu / green button (`F`). No theater item (Q14).
struct ViewPresentationCommands: Commands {
    let app: AppState

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            Button(app.miniPlayerToggleTitle) {
                app.toggleMiniPlayer()
            }
            .disabled(!app.canToggleMiniPlayer)

            Button("Full-screen Stage") {
                app.presentation.toggleFullscreenStage()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            // Full-screen-mode-only presentation (user decisions 2026-12-29):
            // inert while the player is windowed; offered in native full
            // screen and as the stage's exit control while the stage is up.
            .disabled(!app.canToggleStageFromMenu)
        }
    }
}
