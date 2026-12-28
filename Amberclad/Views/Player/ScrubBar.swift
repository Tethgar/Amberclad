import SwiftUI
import PlaybackKit

/// Custom scrub bar (Phase 5 Wave C Step 13, scrubber v2): played fraction,
/// buffered fill, engine-resident range underline, chapter segments/ticks
/// (engine chapters, Plex chapters as fallback; silent when absent),
/// intro/credits marker ticks, hover time bubble + hover chapter title
/// (also shown as the live scrub preview while dragging), a larger hit area,
/// and VoiceOver value/labels with an adjustable action. Dragging previews
/// locally and pins the shared chrome auto-hide (`onScrubbingChanged`); the
/// seek is issued on release through the existing `seek(to:)` path.
struct ScrubBar: View {
    let currentTime: Double
    let duration: Double
    let buffered: Double
    /// Engine-resident (seekable) ranges in fractions; empty = none reported.
    let residentSpans: [ScrubberFractionSpan]
    let markers: [PlaybackMarker]
    /// Chapter spans in fractions; empty = no chapter data (bar stays silent).
    let chapters: [ScrubberChapterSpan]
    let isEnabled: Bool
    let onScrubbingChanged: (Bool) -> Void
    let onSeek: (Double) -> Void

    @State private var dragFraction: Double?
    @State private var hoverX: Double?

    private static let trackHeight: CGFloat = 5
    private static let knobSize: CGFloat = 12
    private static let knobDragSize: CGFloat = 15
    /// Hit target height (generous for pointer + trackpad; visual bar stays
    /// 5 pt centered).
    private static let barHeight: CGFloat = 28
    /// Approximate hover/drag preview bubble width (pt) used for edge clamping.
    private static let bubbleWidth: CGFloat = 112

    private var safeDuration: Double { max(duration, 0) }

    private var displayedTime: Double {
        if let dragFraction { return dragFraction * safeDuration }
        return min(max(currentTime, 0), max(safeDuration, currentTime))
    }

    private var playedFraction: Double {
        guard safeDuration > 0 else { return 0 }
        return ScrubberGeometry.clampFraction(displayedTime / safeDuration)
    }

    private var bufferedFraction: Double {
        guard safeDuration > 0 else { return 0 }
        return ScrubberGeometry.clampFraction(buffered / safeDuration)
    }

    private var currentChapterTitle: String? {
        guard safeDuration > 0 else { return nil }
        let fraction = ScrubberGeometry.clampFraction(displayedTime / safeDuration)
        return ScrubberChapters.activeSpan(atFraction: fraction, in: chapters)?.title
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let height = max(proxy.size.height, 1)
            let hoverFraction = hoverX.map { ScrubberGeometry.fraction(atX: $0, width: Double(width)) }
            // Preview follows the finger while dragging, else the hovered
            // position. Nil while idle (no bubble).
            let previewFraction = dragFraction ?? hoverFraction
            let preview = previewFraction.flatMap {
                ScrubberGeometry.hoverPreview(fraction: $0, duration: safeDuration, chapters: chapters)
            }
            ZStack(alignment: .leading) {
                track(width: width)

                if let preview, let previewFraction {
                    previewBubble(preview, fraction: previewFraction, width: width)
                }
            }
            .frame(width: width, height: height, alignment: .leading)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverX = Double(location.x)
                case .ended:
                    hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled, safeDuration > 0 else { return }
                        if dragFraction == nil { onScrubbingChanged(true) }
                        dragFraction = ScrubberGeometry.fraction(atX: Double(value.location.x),
                                                                 width: Double(width))
                    }
                    .onEnded { value in
                        guard isEnabled, safeDuration > 0 else {
                            if dragFraction != nil {
                                dragFraction = nil
                                onScrubbingChanged(false)
                            }
                            return
                        }
                        let fraction = ScrubberGeometry.fraction(atX: Double(value.location.x),
                                                                 width: Double(width))
                        dragFraction = nil
                        onSeek(ScrubberGeometry.seconds(atFraction: fraction, duration: safeDuration))
                        onScrubbingChanged(false)
                    }
            )
        }
        .frame(height: Self.barHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Drag to seek")
        .accessibilityAdjustableAction { direction in
            guard isEnabled, safeDuration > 0 else { return }
            // `displayedTime` is the already-clamped playhead: a stale mirror
            // past duration can never push a VoiceOver seek beyond the track.
            switch direction {
            case .increment:
                onSeek(min(displayedTime + 5, safeDuration))
            case .decrement:
                onSeek(max(displayedTime - 5, 0))
            @unknown default:
                break
            }
        }
    }

    // MARK: - Track

    private func track(width: CGFloat) -> some View {
        let knobSize = dragFraction != nil ? Self.knobDragSize : Self.knobSize
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.18))
                .frame(height: Self.trackHeight)
            Capsule()
                .fill(Color.white.opacity(0.32))
                .frame(width: width * bufferedFraction, height: Self.trackHeight)

            // Engine-resident (seekable) ranges: thin underline under the
            // buffered fill; nothing drawn when the engine reported none.
            ForEach(Array(residentSpans.enumerated()), id: \.offset) { _, span in
                Capsule()
                    .fill(Color.white.opacity(0.42))
                    .frame(width: max(1, width * (span.endFraction - span.startFraction)), height: 2)
                    .offset(x: width * span.startFraction,
                            y: Self.trackHeight / 2 + 3)
            }

            // Chapter segment boundaries: subtle notches where chapters start.
            // Keyed by offset, not `ScrubberChapterSpan.id`: Plex fallback
            // rows can carry colliding ids (id ?? index ?? start).
            ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                if chapter.startFraction > 0.001 {
                    Rectangle()
                        .fill(Color.white.opacity(0.42))
                        .frame(width: 1, height: Self.trackHeight + 3)
                        .offset(x: max(0, min(width - 1, width * chapter.startFraction)))
                }
            }

            ForEach(markers) { marker in
                if safeDuration > 0 {
                    let fraction = min(max(Double(marker.startMs) / 1000 / safeDuration, 0), 1)
                    Rectangle()
                        .fill(marker.kind == .credits ? Color.white.opacity(0.55) : Color(hex: 0xF59E0B))
                        .frame(width: 2, height: 9)
                        .offset(x: max(0, min(width - 2, width * fraction - 1)))
                }
            }

            Capsule()
                .fill(Color.white)
                .frame(width: width * playedFraction, height: Self.trackHeight)

            Circle()
                .fill(Color.white)
                .frame(width: knobSize, height: knobSize)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                .offset(x: max(0, min(width - knobSize, width * playedFraction - knobSize / 2)))
        }
        .frame(width: width, height: Self.barHeight, alignment: .leading)
    }

    // MARK: - Hover / drag preview bubble

    private func previewBubble(_ preview: ScrubberHoverPreview,
                               fraction: Double,
                               width: CGFloat) -> some View {
        VStack(spacing: 1) {
            Text(PlayerTime.format(preview.timeSeconds))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
            if let title = preview.chapterTitle, !title.isEmpty {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 150)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.black.opacity(0.82))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .fixedSize(horizontal: true, vertical: true)
        // Keep the fixed-width bubble inside the track when the track is at
        // least as wide as the bubble; on narrower tracks (not reachable in
        // the chrome, but honest) center the overflow instead of pinning it
        // to one edge.
        .offset(x: width >= Self.bubbleWidth
                ? min(max(0, width * fraction - Self.bubbleWidth / 2),
                      width - Self.bubbleWidth)
                : (width - Self.bubbleWidth) / 2,
                y: -36)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - VoiceOver

    /// Current position + duration, plus the active chapter when chapters
    /// exist (so VoiceOver announces "2:15 of 45:00, Opening").
    private var accessibilityValue: String {
        let position = "\(PlayerTime.format(displayedTime)) of \(PlayerTime.format(safeDuration))"
        if let chapter = currentChapterTitle, !chapter.isEmpty {
            return "\(position), \(chapter)"
        }
        return position
    }
}

enum PlayerTime {
    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }
}
