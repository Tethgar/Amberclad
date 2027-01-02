import CoreGraphics
import SwiftUI
import PlaybackKit

private struct ScrubTooltipWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Coalescing scrub-preview loader. A fetch already in flight is allowed to
/// finish while pointer movement keeps replacing `latestSeconds`; as soon as
/// it returns, the newest target is fetched immediately. That lets previews
/// keep updating while the mouse is moving instead of waiting for movement
/// to stop (no debounce reset loop and no cancellation on every bucket).
@MainActor
private final class ScrubPreviewLoader {
    private var drainTask: Task<Void, Never>?
    private var latestSeconds: Double?
    private var latestIdentity = ""
    private var completedSeconds: Double?
    private var completedIdentity = ""
    private var provider: ((Double) async -> CGImage?)?
    private var onImage: ((Double, String, CGImage) -> Void)?
    private var generation = 0

    func update(seconds: Double?,
                identity: String,
                provider: ((Double) async -> CGImage?)?,
                onImage: @escaping (Double, String, CGImage) -> Void) {
        if identity != latestIdentity {
            generation += 1
            latestIdentity = identity
            latestSeconds = nil
            completedIdentity = ""
            completedSeconds = nil
            // Drop any in-flight decode for the old item immediately so the
            // new item's first preview does not wait behind it.
            drainTask?.cancel()
            drainTask = nil
        }
        self.provider = provider
        self.onImage = onImage
        latestSeconds = seconds
        guard seconds != nil else {
            drainTask?.cancel()
            drainTask = nil
            completedSeconds = nil
            return
        }
        startDrainIfNeeded()
    }

    func cancel() {
        drainTask?.cancel()
        drainTask = nil
        latestSeconds = nil
    }

    private var needsFetch: Bool {
        guard let latestSeconds, provider != nil else { return false }
        return !(completedIdentity == latestIdentity && completedSeconds == latestSeconds)
    }

    private func startDrainIfNeeded() {
        guard drainTask == nil, needsFetch else { return }
        drainTask = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
    }

    private func drain() async {
        while !Task.isCancelled {
            guard let seconds = latestSeconds, let provider else { break }
            let identity = latestIdentity
            let gen = generation
            let image = await provider(seconds)
            guard !Task.isCancelled else { return }
            if gen == generation, identity == latestIdentity {
                completedSeconds = seconds
                completedIdentity = identity
                if let image {
                    onImage?(seconds, identity, image)
                }
            }
            if latestSeconds == seconds && latestIdentity == identity { break }
        }
        drainTask = nil
        if !Task.isCancelled { startDrainIfNeeded() }
    }
}

/// Scrub rail styled after SwiftTube's `PlayerScrubBar` (reference
/// `SwifTube/Player/PlayerSurface.swift`): 20pt hit height with a 12pt Liquid
/// Glass rail, 4pt/6pt progress track, 8pt white-tinted glass played capsule
/// with a gradient stroke, 11pt/14pt thumb, chapter ticks, and a hover/drag
/// tooltip. Amberclad extras: Plex intro/credits marker segments and
/// cache-backed video preview stills in the tooltip while hovering or
/// dragging. The buffered fill inside the rail is the single buffer line;
/// no extra seekable-range underline is drawn below or under the rail.
struct ScrubBar: View {
    let currentTime: Double
    let duration: Double
    let buffered: Double
    let markers: [PlaybackMarker]
    /// Chapter spans in fractions; empty = no chapter data (bar stays silent).
    let chapters: [ScrubberChapterSpan]
    let isEnabled: Bool
    let onScrubbingChanged: (Bool) -> Void
    let onSeek: (Double) -> Void
    /// Optional scrub preview still provider at an item-axis second.
    /// Nil means time/chapter tooltip only.
    var previewFrameProvider: ((Double) async -> CGImage?)? = nil
    /// Identifies the playing item/session so a preview from a previous item
    /// is never shown under the next item's timeline.
    var previewIdentity: String = ""
    /// Called when the hovered/dragged preview closes so scratch decoders can
    /// be released without waiting for idle cleanup.
    var previewEndProvider: (() async -> Void)? = nil

    @State private var dragFraction: Double?
    @State private var hoverFraction: Double?
    @State private var tooltipWidth: CGFloat = 0
    @State private var hovering = false
    @State private var previewImage: CGImage?
    @State private var previewImageSeconds: Double?
    @State private var previewImageIdentity = ""
    @State private var previewLoader = ScrubPreviewLoader()
    @State private var previewWasActive = false
    @State private var previewEndTask: Task<Void, Never>?

    private var safeDuration: Double { max(duration, 0) }

    private var previewFraction: Double? {
        dragFraction ?? hoverFraction
    }

    /// Quantized 0.5s request bucket so pointer movement does not hammer the
    /// engine decoder; the preview follows the pointer when the bucket moves.
    private var previewRequestSeconds: Double? {
        guard let previewFraction, safeDuration > 0 else { return nil }
        let target = ScrubberGeometry.clampFraction(previewFraction) * safeDuration
        return (target * 2).rounded() / 2
    }

    private var previewTaskKey: String {
        guard let seconds = previewRequestSeconds else { return "none|\(previewIdentity)" }
        return "\(previewIdentity)|\(seconds)"
    }

    /// The still shown in the tooltip. The last decoded still for this item
    /// stays up while the next 0.5s bucket decodes (and across hover-exit so
    /// re-entering starts with a card immediately), so the preview card moves
    /// continuously with the pointer instead of disappearing and popping
    /// back when movement stops. A different item/session never reuses it.
    private var currentPreviewImage: CGImage? {
        guard previewImageIdentity == previewIdentity else { return nil }
        return previewImage
    }

    private var displayedTime: Double {
        if let dragFraction { return dragFraction * safeDuration }
        return min(max(currentTime, 0), max(safeDuration, currentTime))
    }

    private var playedFraction: Double {
        if let dragFraction { return dragFraction }
        guard safeDuration > 0 else { return 0 }
        return ScrubberGeometry.clampFraction(currentTime / safeDuration)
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

    private static func scrubFraction(forX x: CGFloat, inset: CGFloat, trackWidth: CGFloat) -> Double {
        guard trackWidth > 0 else { return 0 }
        return Double(min(1, max(0, (x - inset) / trackWidth)))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width)
            let isActive = hovering || dragFraction != nil
            let railHeight: CGFloat = 12
            let barHeight: CGFloat = isActive ? 6 : 4
            let barInset = max(0, (railHeight - barHeight) / 2)
            let barTrackWidth = max(0, width - barInset * 2)
            let playedHeight: CGFloat = 8
            let playedInset = max(0, (railHeight - playedHeight) / 2)
            let playedTrackWidth = max(0, width - playedInset * 2)
            let playedWidth = playedTrackWidth * playedFraction
            let thumbCenterX = playedInset + playedWidth
            let thumbDiameter: CGFloat = dragFraction != nil ? 14 : 11

            ZStack(alignment: .leading) {
                // SwiftTube: Liquid Glass rail capsule behind progress,
                // buffered, marker and chapter marks. Everything on the
                // scrubber is drawn inside this 12pt rail.
                Capsule()
                    .fill(Color.clear)
                    .frame(width: width, height: railHeight)
                    .glassSurface(
                        in: Capsule(style: .continuous),
                        interactive: false,
                        fallbackFill: Color.white.opacity(0.16),
                        fallbackStroke: Color.white.opacity(0.15)
                    )

                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: barTrackWidth, height: barHeight)
                    .offset(x: barInset)

                Capsule()
                    .fill(Color.white.opacity(0.38))
                    .frame(width: barTrackWidth * bufferedFraction, height: barHeight)
                    .offset(x: barInset)

                // Amberclad-only: Plex intro/credits marker spans rendered as
                // SwiftTube-style colored capsule segments along the rail.
                ForEach(markers) { marker in
                    if safeDuration > 0 {
                        let startFraction = min(max(marker.startSeconds / safeDuration, 0), 1)
                        let endFraction = min(max(marker.endSeconds / safeDuration, 0), 1)
                        let startX = barInset + barTrackWidth * startFraction
                        let endX = barInset + barTrackWidth * endFraction
                        let availableWidth = max(0, (width - barInset) - startX)
                        let segmentWidth = min(availableWidth, max(barHeight, endX - startX))
                        if segmentWidth > 0 {
                            Capsule(style: .continuous)
                                .fill(marker.kind == .credits
                                      ? Color.white.opacity(0.55)
                                      : Color(hex: 0xF59E0B))
                                .frame(width: segmentWidth, height: barHeight)
                                .offset(x: startX)
                        }
                    }
                }

                if playedWidth > 0.5 {
                    Capsule()
                        .fill(Color.clear)
                        .frame(width: playedWidth, height: playedHeight)
                        .glassSurface(
                            in: Capsule(style: .continuous),
                            tint: Color.white.opacity(0.26),
                            interactive: false,
                            fallbackFill: Color.white.opacity(0.88)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [Color.white.opacity(0.85), Color.white.opacity(0.18)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 0.75
                                )
                                .allowsHitTesting(false)
                        )
                        .offset(x: playedInset)
                }

                ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                    let fraction = chapter.startFraction
                    // Chapters need not start at 0 (Amberclad engine/Plex
                    // spans can begin later); suppress only a boundary at 0,
                    // matching the old scrubber's `> 0.001` rule.
                    if fraction > 0.001 {
                        let passed = fraction <= playedFraction
                        Rectangle()
                            .fill(passed ? Color.black.opacity(0.4) : Color.white.opacity(0.58))
                            .frame(width: 1.5, height: barHeight + 3)
                            .offset(x: min(width - barInset - 1,
                                           max(barInset, barInset + barTrackWidth * fraction)))
                    }
                }

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .offset(x: min(width - playedInset, max(playedInset, thumbCenterX)) - thumbDiameter / 2)
                    .opacity(hovering || dragFraction != nil || safeDuration > 0 ? 1 : 0)
            }
            .frame(width: width, height: 20, alignment: .leading)
            .overlay(alignment: .topLeading) {
                if let previewFraction,
                   let preview = ScrubberGeometry.hoverPreview(fraction: previewFraction,
                                                               duration: safeDuration,
                                                               chapters: chapters),
                   playedTrackWidth > 0 {
                    let chapterTitle = preview.chapterTitle.map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    }.flatMap { $0.isEmpty ? nil : $0 }
                    if let previewImage = currentPreviewImage {
                        // Fixed 192×136 card (192×108 16:9 still + 28pt
                        // time/chapter strip), bottom edge 10pt above rail.
                        let cardWidth: CGFloat = 192
                        let cardHeight: CGFloat = 136
                        let half = cardWidth / 2
                        let minX = min(width / 2, half + 4)
                        let maxX = max(minX, width - half - 4)
                        let x = min(max(playedInset + playedTrackWidth * previewFraction, minX), maxX)
                        imagePreviewTooltip(preview, chapterTitle: chapterTitle,
                                            image: previewImage)
                            .frame(width: cardWidth, height: cardHeight)
                            .position(x: x, y: -cardHeight / 2 - 10)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    } else {
                        // Measure the pill's capped frame (constant 260pt
                        // inner cap — never the bar width, which would pin the
                        // centred frame to the bar centre instead of the
                        // pointer). Position clamps at the bar edges.
                        let measured = tooltipWidth > 0 ? tooltipWidth : 150
                        let clampedWidth = min(measured, max(60, width - 8))
                        let half = clampedWidth / 2
                        let minX = min(width / 2, half + 4)
                        let maxX = max(minX, width - half - 4)
                        let x = min(max(playedInset + playedTrackWidth * previewFraction, minX), maxX)
                        textPreviewTooltip(preview, chapterTitle: chapterTitle)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(key: ScrubTooltipWidthKey.self,
                                                           value: proxy.size.width)
                                }
                            )
                            .onPreferenceChange(ScrubTooltipWidthKey.self) { tooltipWidth = $0 }
                            .position(x: x, y: -16)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
            }
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if !inside { hoverFraction = nil }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoverFraction = playedTrackWidth > 0
                        ? Self.scrubFraction(forX: location.x, inset: playedInset,
                                             trackWidth: playedTrackWidth)
                        : nil
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled, safeDuration > 0 else { return }
                        if dragFraction == nil { onScrubbingChanged(true) }
                        dragFraction = Self.scrubFraction(forX: value.location.x,
                                                          inset: playedInset,
                                                          trackWidth: playedTrackWidth)
                    }
                    .onEnded { value in
                        guard isEnabled, safeDuration > 0 else {
                            if dragFraction != nil {
                                dragFraction = nil
                                onScrubbingChanged(false)
                            }
                            return
                        }
                        let fraction = Self.scrubFraction(forX: value.location.x,
                                                          inset: playedInset,
                                                          trackWidth: playedTrackWidth)
                        dragFraction = nil
                        onSeek(ScrubberGeometry.seconds(atFraction: fraction,
                                                        duration: safeDuration))
                        onScrubbingChanged(false)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: hovering)
        }
        .frame(height: PlayerChromeMetrics.scrubBarHeight)
        .onChange(of: previewTaskKey, initial: true) { _, _ in
            syncPreviewLoader()
        }
        .onDisappear {
            previewLoader.cancel()
            previewEndTask?.cancel()
            previewEndTask = nil
            if dragFraction != nil {
                dragFraction = nil
                onScrubbingChanged(false)
            }
            if previewWasActive {
                previewWasActive = false
                let end = previewEndProvider
                Task { await end?() }
            }
        }
        .opacity(safeDuration > 0 ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Drag to seek")
        .accessibilityAdjustableAction { direction in
            guard isEnabled, safeDuration > 0 else { return }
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

    // MARK: - Preview tooltip

    private func imagePreviewTooltip(_ preview: ScrubberHoverPreview,
                                     chapterTitle: String?,
                                     image: CGImage) -> some View {
        VStack(spacing: 0) {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .aspectRatio(16 / 9, contentMode: .fill)
                .frame(width: 192, height: 108)
                .clipped()
            previewLabel(preview, chapterTitle: chapterTitle)
                .frame(width: 192, height: 28, alignment: .leading)
        }
        .background(Color.black.opacity(0.86))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }

    private func textPreviewTooltip(_ preview: ScrubberHoverPreview,
                                    chapterTitle: String?) -> some View {
        previewLabel(preview, chapterTitle: chapterTitle)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.82))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
            .frame(maxWidth: 260)
    }

    private func previewLabel(_ preview: ScrubberHoverPreview,
                              chapterTitle: String?) -> some View {
        HStack(spacing: 5) {
            Text(PlayerTime.format(preview.timeSeconds))
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
            if let chapterTitle {
                Text("·")
                    .foregroundStyle(Color.white.opacity(0.45))
                Text(chapterTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
    }

    /// Feeds the coalescing preview loader whenever the target bucket/item
    /// changes. The loader starts immediately (no debounce wait) and keeps a
    /// single fetch in flight so rapid mouse movement updates the card as fast
    /// as decodes complete; the newest target runs right after each result.
    private func syncPreviewLoader() {
        let identity = previewIdentity
        // Never carry a still across an item/session change.
        if previewImageIdentity != identity {
            previewImage = nil
            previewImageSeconds = nil
            previewImageIdentity = ""
        }
        guard let seconds = previewRequestSeconds,
              let previewFrameProvider,
              safeDuration > 0 else {
            previewLoader.update(seconds: nil, identity: identity, provider: nil,
                                 onImage: { _, _, _ in })
            if previewWasActive {
                previewWasActive = false
                if let previewEndProvider {
                    // Small grace period + cancellation check: a quick
                    // hover-exit → re-enter cancels the teardown instead of
                    // racing the next fetch's fresh extractor.
                    previewEndTask?.cancel()
                    previewEndTask = Task {
                        try? await Task.sleep(for: .milliseconds(60))
                        guard !Task.isCancelled else { return }
                        await previewEndProvider()
                    }
                }
            }
            return
        }
        previewWasActive = true
        previewEndTask?.cancel()
        previewEndTask = nil
        previewLoader.update(seconds: seconds, identity: identity,
                             provider: previewFrameProvider) { seconds, identity, image in
            previewImage = image
            previewImageSeconds = seconds
            previewImageIdentity = identity
        }
    }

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
