import PlaybackKit
import SwiftUI

/// Live subtitle overlay drawn over the persistent video surface (Phase 5
/// Wave C Step 10).
///
/// Pure UI above the one persistent engine surface: it never touches the
/// engine/session, never dims, tints or tone-maps the video, and adds no
/// material or blur — only text (or bitmap cues) on a plain black pill with a
/// text shadow. Cues are selected with `SubtitleOverlaySelector` from the
/// pre-mapped `PlaybackCoordinator.subtitleOverlayCues` (formatted once per
/// engine cue change, never per tick) at the engine clock position.
///
/// Placement: `SubtitlePlacement` fractions of the hero rect (`horizontal`
/// 0 leading … 1 trailing, `vertical` 0 top … 1 bottom, `nil` = host default
/// bottom-centre with `SubtitleStyle.bottomInset`). Text scale follows
/// `PlayerPreferences.subtitleScale` via `SubtitleStyle.fontSize` relative to
/// a 720 pt-tall hero; pill opacity is `PlayerPreferences.subtitleBackground`.
/// Rich runs keep bold/italic (the engine mirror carries no colour data);
/// forced cues are emphasised in the accent colour (bold) / accent outline for
/// bitmaps. Bitmap cues draw at their normalized rect and degrade to a
/// bottom-centre fitted image when the engine supplies no usable rect.
struct SubtitleOverlayView: View {
    /// Overlay-model cues for the active subtitle track.
    let cues: [SubtitleCue]
    /// Bitmap payloads keyed by cue id (PGS / VobSub style cues).
    let images: [Int: EngineSubtitleImage]
    /// Playback position in seconds (engine clock).
    let currentTime: Double
    /// Resolved overlay style from `PlayerPreferences`.
    let style: SubtitleStyle
    /// Hero rect in stage (top-left) coordinates.
    let heroRect: CGRect
    /// Corner radius of the hero rect so cues clip to the video surface.
    let cornerRadius: CGFloat
    @Environment(\.theme) private var theme

    private var activeCues: [SubtitleCue] {
        SubtitleOverlaySelector.activeCues(
            atMs: SubtitleOverlayClock.timeMs(forSeconds: currentTime),
            in: cues
        )
    }

    /// 22 pt base size at a 720 pt-tall hero, scaled by subtitleScale.
    private var heightScale: CGFloat {
        min(max(heroRect.height / 720, 0.6), 3.0)
    }

    private var fontSize: CGFloat { CGFloat(style.fontSize) * heightScale }
    private var bottomInset: CGFloat { CGFloat(style.bottomInset) * heightScale }

    var body: some View {
        let active = activeCues
        ZStack(alignment: .topLeading) {
            if !active.isEmpty, heroRect.width > 1, heroRect.height > 1 {
                ZStack(alignment: .topLeading) {
                    ForEach(active) { cue in
                        cueView(cue)
                    }
                }
                .frame(width: heroRect.width, height: heroRect.height, alignment: .topLeading)
                .clipShape(RoundedRectangle(cornerRadius: max(cornerRadius, 0), style: .continuous))
                .position(x: heroRect.midX, y: heroRect.midY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    // MARK: - Cue rendering

    @ViewBuilder
    private func cueView(_ cue: SubtitleCue) -> some View {
        let line = cue.line
        if line.isBitmap, let image = images[cue.id] {
            bitmapCue(image, isForced: line.isForced)
        } else if let runs = line.richRuns, !runs.isEmpty {
            placedCue(cue) {
                textStyle(
                    Text(attributedText(runs: runs, isForced: line.isForced)),
                    isForced: line.isForced
                )
            }
        } else if !line.text.isEmpty {
            placedCue(cue) {
                textStyle(
                    Text(verbatim: line.text),
                    isForced: line.isForced
                )
            }
        }
    }

    /// Plain black opacity pill + text shadow, never a material/blur.
    private func textStyle(_ text: Text, isForced: Bool) -> some View {
        text
            .font(.system(size: fontSize, weight: isForced ? .bold : staticWeight))
            .foregroundStyle(isForced ? theme.accent : Color.white)
            .multilineTextAlignment(.center)
            .lineSpacing(fontSize * 0.12)
            .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
            .padding(.horizontal, fontSize * 0.35)
            .padding(.vertical, fontSize * 0.12)
            .background(
                RoundedRectangle(cornerRadius: fontSize * 0.28, style: .continuous)
                    .fill(Color.black.opacity(style.backgroundOpacity))
            )
    }

    private var staticWeight: Font.Weight {
        switch style.weight {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }

    private func attributedText(runs: [SubtitleRichRun], isForced: Bool) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            let weight: Font.Weight = (isForced || run.isBold) ? .bold : staticWeight
            var font = Font.system(size: fontSize, weight: weight)
            if run.isItalic { font = font.italic() }
            part.font = font
            result.append(part)
        }
        return result
    }

    // MARK: - Placement

    @ViewBuilder
    private func placedCue<Content: View>(_ cue: SubtitleCue,
                                         @ViewBuilder content: () -> Content) -> some View {
        let placement = cue.line.placement
        let horizontal = CGFloat(min(max(placement?.horizontal ?? 0.5, 0), 1))
        let vertical = placement?.vertical.map { CGFloat(min(max($0, 0), 1)) }
        PlacedSubtitleCue(
            horizontal: horizontal,
            vertical: vertical,
            heroSize: heroRect.size,
            bottomInset: bottomInset,
            maxWidth: heroRect.width * 0.9,
            content: content()
        )
    }

    // MARK: - Bitmap cues

    private func bitmapCue(_ image: EngineSubtitleImage, isForced: Bool) -> some View {
        let frame = bitmapFrame(for: image)
        return bitmapImage(image, isForced: isForced)
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
    }

    /// Normalized bitmap rect within the hero, or (when the engine supplies
    /// no usable rect) a bottom-centre rect fitted within 60% of the hero
    /// height and 90% of its width.
    private func bitmapFrame(for image: EngineSubtitleImage) -> CGRect {
        let heroW = max(heroRect.width, 1)
        let heroH = max(heroRect.height, 1)
        let position = image.position
        let hasRect = position.minX.isFinite && position.minY.isFinite
            && position.width.isFinite && position.height.isFinite
            && position.width > 0 && position.height > 0
        if hasRect {
            return CGRect(x: position.minX * heroW, y: position.minY * heroH,
                          width: position.width * heroW, height: position.height * heroH)
        }
        let aspect = max(CGFloat(image.cgImage.width) / max(CGFloat(image.cgImage.height), 1), 0.01)
        var width = heroW * 0.9
        var height = width / aspect
        if height > heroH * 0.6 {
            height = heroH * 0.6
            width = height * aspect
        }
        return CGRect(x: (heroW - width) / 2, y: heroH - bottomInset - height,
                      width: width, height: height)
    }

    private func bitmapImage(_ image: EngineSubtitleImage, isForced: Bool) -> some View {
        Image(decorative: image.cgImage, scale: 1)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .overlay {
                if isForced {
                    // Forced bitmap caption emphasis: thin accent outline.
                    Rectangle().strokeBorder(theme.accent.opacity(0.9), lineWidth: 1.5)
                }
            }
    }
}

/// Positions one cue inside the hero rect using anchor semantics: a
/// `horizontal`/`vertical` fraction names the point of the cue that sits at
/// that fraction of the hero rect (`0` = leading/top edge of the cue at the
/// anchor, `1` = trailing/bottom edge), matching ASS `\an`/`\pos`. With
/// `vertical == nil` the bottom of the cue sits `bottomInset` above the hero
/// bottom edge (host default). Keeps the cue inside the visible hero rect.
private struct PlacedSubtitleCue<Content: View>: View {
    let horizontal: CGFloat
    let vertical: CGFloat?
    let heroSize: CGSize
    let bottomInset: CGFloat
    let maxWidth: CGFloat
    let content: Content
    @State private var size: CGSize = .zero

    var body: some View {
        content
            .frame(maxWidth: maxWidth)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: CueSizePreferenceKey.self, value: proxy.size)
                }
            )
            .onPreferenceChange(CueSizePreferenceKey.self) { newSize in
                if newSize.width > 0, newSize.height > 0, newSize != size {
                    size = newSize
                }
            }
            .position(x: centerX, y: centerY)
    }

    private var centerX: CGFloat {
        let anchor = horizontal * heroSize.width
        let proposed = anchor - (horizontal - 0.5) * size.width
        guard size.width > 0, size.width <= heroSize.width else { return proposed }
        return min(max(proposed, size.width / 2), heroSize.width - size.width / 2)
    }

    private var centerY: CGFloat {
        let fraction = vertical ?? 1
        // Bottom-row anchors (the nil default or an explicit bottom fraction
        // such as ASS `\an1..3` / `\pos` at the bottom edge) sit `bottomInset`
        // above the hero bottom edge so explicit bottom placements never
        // render flush with the frame edge.
        let anchor = (vertical == nil || fraction >= 0.999)
            ? heroSize.height - bottomInset
            : fraction * heroSize.height
        let proposed = anchor - (fraction - 0.5) * size.height
        guard size.height > 0, size.height <= heroSize.height else { return proposed }
        return min(max(proposed, size.height / 2), heroSize.height - size.height / 2)
    }
}

private struct CueSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 {
            value = next
        }
    }
}
