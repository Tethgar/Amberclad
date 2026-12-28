import SwiftUI
import PlaybackKit

/// Floating chrome for the docked mini player, rendered by `PlayerStageOverlay`
/// over the mini hero rect (the persistent surface stays beneath; only glass
/// capsules/buttons sit over the video — never a full-rect material).
///
/// Controls:
///   • body click toggles play/pause (primary control; no hover needed)
///   • top-leading expand restores the player (`app.restorePlayer()`)
///   • top-trailing close stops playback and flushes the final `stopped`
///     timeline (`app.stopPlaybackAndBack()`, the regular stop path)
///   • bottom glass capsule: play/pause, title, elapsed/total
///   • thin accent progress line along the bottom edge; click or drag seeks
///
/// Play/pause + the capsule reveal on hover while playing (or immediately when
/// paused/buffering/failed/ended). When `showsCard` is true a failure/ended
/// card is docked over the surface: the card owns the body and its own
/// controls, so only expand and close stay rendered (always visible) on top.
struct MiniPlayerChrome: View {
    /// True when a failure/ended card is shown over the docked surface.
    let showsCard: Bool

    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false
    @State private var dragFraction: Double?

    private var playback: PlaybackCoordinator { app.playback }

    private var controlsVisible: Bool {
        showsCard || hovering || !playback.isPlaying || playback.isBuffering
            || playback.ended || playback.failure != nil
            || app.chromeActivity.isMenuTracking
    }

    private var playedFraction: Double {
        if let dragFraction { return dragFraction }
        guard playback.duration > 0 else { return 0 }
        return min(max(playback.currentTime / playback.duration, 0), 1)
    }

    private var displayedTime: Double {
        if let dragFraction { return dragFraction * max(playback.duration, 0) }
        return max(playback.currentTime, 0)
    }

    var body: some View {
        ZStack {
            if !showsCard {
                // Body click toggles play/pause. Controls later in the ZStack
                // are above this button and receive their own clicks.
                Button {
                    playback.togglePlayPause()
                } label: {
                    Color.clear
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(playback.isPlaying ? "Pause (Space)" : "Play (Space)")
                .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")
            }

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    glassButton("arrow.up.left.and.arrow.down.right",
                                help: "Open in player page") {
                        app.restorePlayer()
                    }
                    Spacer(minLength: 0)
                    glassButton("xmark", help: "Close mini player — stop playback") {
                        // Regular stop path: final `stopped` timeline flushes;
                        // also leaves the player route when the docked page is
                        // still the player route (pull-to-minimize keeps it).
                        app.stopPlaybackAndBack()
                    }
                }
                .padding(10)
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(controlsVisible)

                Spacer(minLength: 0)

                if !showsCard {
                    controlBar
                        .padding(.horizontal, 10)
                        .padding(.bottom, 12)
                        .opacity(controlsVisible ? 1 : 0)
                        .allowsHitTesting(controlsVisible)
                }
            }

            if !showsCard {
                progressLine
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: PlayerStageGeometry.miniCornerRadius,
                                    style: .continuous))
        .onHover { hovering = $0 }
        .tint(.white)
    }

    // MARK: - Control capsule

    private var controlBar: some View {
        HStack(spacing: 8) {
            Button {
                playback.togglePlayPause()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(playback.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(playback.isPlaying ? "Pause" : "Play")

            Text(playback.title.isEmpty ? "Now playing" : playback.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            if playback.availableVersions.count > 1
                || playback.canSwitchVersion || playback.canLowerQuality {
                Menu {
                    PlayerVersionMenuContent.items(playback: playback)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Version & Quality")
            }

            Text("\(PlayerTime.format(displayedTime)) / \(PlayerTime.format(playback.duration))")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .glassSurface(
            in: Capsule(style: .continuous),
            tint: Color.white.opacity(0.08),
            interactive: false,
            fallbackFill: Color.black.opacity(0.62),
            fallbackStroke: Color.white.opacity(0.18),
            fallbackShadow: Color.black.opacity(0.35),
            fallbackShadowRadius: 12,
            fallbackShadowY: 4
        )
    }

    private func glassButton(_ symbol: String, help: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .contentShape(Circle())
                .glassSurface(
                    in: Circle(),
                    tint: Color.white.opacity(0.10),
                    interactive: true,
                    fallbackFill: Color.black.opacity(0.55),
                    fallbackStroke: Color.white.opacity(0.20)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: - Mini progress line (click or drag to seek)

    private var progressLine: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let duration = max(playback.duration, 0)
            ZStack(alignment: .bottom) {
                Color.clear
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.24))
                    Rectangle()
                        .fill(theme.accent)
                        .frame(width: width * playedFraction)
                }
                .frame(height: 3)
            }
            .frame(width: width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        dragFraction = min(max(value.location.x / width, 0), 1)
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            dragFraction = nil
                            return
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        dragFraction = nil
                        playback.seek(to: fraction * duration)
                    }
            )
            .help("Seek")
            .accessibilityLabel("Seek")
        }
        .frame(height: 16)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }
}
