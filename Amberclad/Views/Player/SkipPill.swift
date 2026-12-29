import PlaybackKit
import SwiftUI

/// Glass skip pill drawn over the video surface (Phase 5 Wave C Step 11).
///
/// `PlaybackCoordinator` derives the `SkipDecision` from `SkipSession` on
/// throttled engine clock ticks; this view only renders the mapped
/// `SkipPillModel`: "Skip Intro" / "Skip Credits" (explicit seek to the
/// marker end) or "Next Episode" (credits marker + Ask + Next policy + a
/// resolved Up Next item). It never touches the engine or sync chain.
struct SkipPill: View {
    let model: SkipPillModel
    let onSkip: () -> Void
    let onNextEpisode: () -> Void

    var body: some View {
        Button {
            switch model.action {
            case .skip:
                onSkip()
            case .nextEpisode:
                onNextEpisode()
            }
        } label: {
            HStack(spacing: 6) {
                Text(model.title)
                Image(systemName: model.action == .nextEpisode ? "play.fill" : "forward.end.fill")
                    .font(.system(size: 11, weight: .bold))
            }
        }
        .buttonStyle(VideoOverlayButtonStyle())
        .help(helpText)
    }

    private var helpText: String {
        switch model.action {
        case .skip: return "Skip to the end of this marker (⇧S)"
        case .nextEpisode: return "Play the next episode"
        }
    }
}

/// Undo banner after a skip: "Skipped intro · Undo" (or credits).
///
/// Armed by `SkipSession` at most once per marker per session; the
/// coordinator auto-dismisses it after `SkipSession.defaultBannerDuration`.
/// Undo seeks back to the recorded pre-skip playhead (ordinary `seek(to:)`)
/// and the marker stays skipped so an auto policy never loops.
struct SkipBanner: View {
    let banner: SkipUndoBanner
    let onUndo: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Text(banner.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
            Text("·")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.5))
            Button(action: onUndo) {
                Text("Undo")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(theme.accent)
                    .padding(.vertical, 2)
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Seek back to where you were before the skip")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .glassSurface(
            in: Capsule(style: .continuous),
            tint: Color.white.opacity(0.06),
            fallbackFill: Color.black.opacity(0.58),
            fallbackStroke: Color.white.opacity(0.16),
            fallbackShadow: Color.black.opacity(0.35),
            fallbackShadowRadius: 16,
            fallbackShadowY: 6
        )
    }
}

/// Video-anchored skip layer mounted in `PlayerStageOverlay`: positions the
/// pill bottom-trailing and the undo banner bottom-leading inside the hero
/// rect (stage top-left coordinates), inset from the video edges. The lower
/// edge is clamped above the bottom chrome's scrub rail so neither is hidden
/// behind the control capsule (full window width / full-screen stage), while
/// tall letterboxed windows still anchor to the hero bottom. Both are drawn
/// above the persistent surface and subtitle overlay, below the
/// loading/ended/failure cards and the full-screen stage chrome.
///
/// Visibility follows `SkipOverlayVisibility` (inline / full-screen stage
/// only; hidden in mini, PiP, during transitions and under cards). Pure UI:
/// no engine/sync side effects and no material over the video outside the
/// glass capsules themselves.
struct SkipOverlayView: View {
    let heroRect: CGRect
    /// Full stage size in the same top-left coordinate space as `heroRect`.
    let stageSize: CGSize
    let phase: PlayerPresentationPhase
    let pipActive: Bool
    let hasCard: Bool
    let decision: SkipDecision
    let banner: SkipUndoBanner?
    let onSkip: () -> Void
    let onNextEpisode: () -> Void
    let onUndo: () -> Void

    /// Inset of the pill/banner from the video edges, in stage points.
    private static let inset: CGFloat = 22

    var body: some View {
        let shows = SkipOverlayVisibility.shows(phase: phase, pipActive: pipActive, hasCard: hasCard)
        let pill = SkipPillPresentation.model(for: decision)
        // Bottom edge clears the scrub rail (and its control capsule below)
        // in full-width/full-screen layouts, without leaving the hero rect in
        // tall letterboxed windows.
        let chromeClearanceY = stageSize.height - PlayerChromeMetrics.skipOverlayBottomClearance
        let bottomInset = max(Self.inset, heroRect.maxY - chromeClearanceY)
        ZStack(alignment: .topLeading) {
            if shows, heroRect.width > 1, heroRect.height > 1 {
                if let pill {
                    SkipPill(model: pill, onSkip: onSkip, onNextEpisode: onNextEpisode)
                        .padding(.horizontal, Self.inset)
                        .padding(.bottom, bottomInset)
                        .frame(width: heroRect.width, height: heroRect.height, alignment: .bottomTrailing)
                        .position(x: heroRect.midX, y: heroRect.midY)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                }
                if let banner {
                    SkipBanner(banner: banner, onUndo: onUndo)
                        .padding(.horizontal, Self.inset)
                        .padding(.bottom, bottomInset)
                        .frame(width: heroRect.width, height: heroRect.height, alignment: .bottomLeading)
                        .position(x: heroRect.midX, y: heroRect.midY)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(.easeOut(duration: 0.16), value: pill)
        .animation(.easeOut(duration: 0.16), value: banner)
    }
}
