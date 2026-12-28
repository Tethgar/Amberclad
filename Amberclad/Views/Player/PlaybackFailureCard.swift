import SwiftUI
import PlaybackKit
import PlexKit

/// Failure card with engine-classified error, warnings, and recovery actions.
/// Never offers a Plex video transcode for Dolby Vision content.
struct PlaybackFailureCard: View {
    let failure: PlaybackFailure
    let playback: PlaybackCoordinator
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    private var planWarnings: [String] {
        guard let plan = playback.plan else { return [] }
        return plan.warnings.map(\.message)
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(theme.warning)

            Text(failure.headline)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text(PlexRedactor.redact(failure.message))
                .font(.system(size: 12.5))
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .textSelection(.enabled)

            if let plan = playback.plan, plan.expected.isDolbyVision, failure.kind != "engineUnavailable" {
                Text("Dolby Vision is never transcoded by Plex. Try the original file again or pick a non-Dolby Vision version.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.warning.opacity(0.95))
                    .multilineTextAlignment(.center)
            }

            if !planWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(planWarnings, id: \.self) { warning in
                        Text("• \(warning)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                Button {
                    playback.retry()
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(AccentButtonStyle(theme: theme, radius: 10))

                if playback.canSwitchVersion {
                    Button {
                        playback.switchToFallback()
                    } label: {
                        Label(playback.canLowerQuality ? (playback.isHLSPlan ? "Try Original" : "Lower Quality") : "Switch Version",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(PlayerCardButtonStyle())
                }

                Button {
                    playback.copyDiagnostics()
                } label: {
                    Label("Copy Diagnostics", systemImage: "doc.on.doc")
                }
                .buttonStyle(PlayerCardButtonStyle())

                Button {
                    backAction()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(PlayerCardButtonStyle())
            }
        }
        .padding(24)
        .frame(maxWidth: 540)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(hex: 0x18181B).opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 30, y: 12)
    }

    /// Inline (player route on top): `pop()` stops the failed session, flushes
    /// the final `stopped` and leaves the route. Docked over the mini while
    /// browsing elsewhere (m6): stop + close the mini without popping the
    /// browse stack underneath.
    private func backAction() {
        if app.isPlayerOnTop {
            app.pop()
        } else {
            app.stopPlaybackAndBack()
        }
    }
}

/// White-on-dark pill button used over the player / failure card so contrast
/// does not depend on the app's light/dark appearance.
struct PlayerCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.24 : 0.12))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}
