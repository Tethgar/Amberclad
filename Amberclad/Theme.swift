import SwiftUI

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

struct AccentOption: Identifiable, Hashable {
    var name: String
    var hex: UInt32
    var id: UInt32 { hex }

    /// Amberclad's identity is amber (PLAN.md §2.1); the rest of the palette
    /// matches SwifTube's seven accents.
    static let all: [AccentOption] = [
        .init(name: "Amber", hex: 0xF59E0B),
        .init(name: "Stream Red", hex: 0xFF1744),
        .init(name: "Pink", hex: 0xFF3B8D),
        .init(name: "Purple", hex: 0xA855F7),
        .init(name: "Blue", hex: 0x3B82F6),
        .init(name: "Teal", hex: 0x14B8A6),
        .init(name: "Green", hex: 0x22C55E),
    ]

    static let defaultHex: UInt32 = 0xF59E0B
}

/// Resolved palette for the current appearance and accent color.
/// Ported from SwifTube's Theme (design reference, PLAN.md §2.1).
struct Theme {
    var colorScheme: ColorScheme
    var accent: Color
    var accentHex: UInt32

    var isDark: Bool { colorScheme == .dark }

    // Dark palette is OLED-friendly: surfaces sit on true black so pixels
    // switch off, with hairline borders keeping cards legible.
    var background: Color { isDark ? .black : Color(hex: 0xFFFFFF) }
    var sidebar: Color { isDark ? .black : Color(hex: 0xFFFFFF) }
    var card: Color { isDark ? .black : Color(hex: 0xFFFFFF) }
    var elevated: Color { isDark ? Color(hex: 0x1C1C21) : Color(hex: 0xEFEFF2) }
    var field: Color { isDark ? .black : Color(hex: 0xFFFFFF) }
    var selected: Color { isDark ? Color(hex: 0x1C1C21) : Color(hex: 0xECECF0) }
    var border: Color { isDark ? Color(hex: 0x26262B) : Color(hex: 0xE2E2E7) }
    var hairline: Color { isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07) }
    var textPrimary: Color { isDark ? Color(hex: 0xF5F5F7) : Color(hex: 0x18181B) }
    var textSecondary: Color { isDark ? Color(hex: 0xA1A1AA) : Color(hex: 0x52525B) }
    var textTertiary: Color { isDark ? Color(hex: 0x71717A) : Color(hex: 0x71717A) }
    var chip: Color { isDark ? Color(hex: 0x151519) : Color(hex: 0xECECF0) }
    var chipSelected: Color { isDark ? Color(hex: 0xF5F5F7) : Color(hex: 0x18181B) }
    var chipSelectedText: Color { isDark ? .black : Color.white }
    var hover: Color { isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045) }
    var danger: Color { Color(hex: 0xFF453A) }
    var success: Color { Color(hex: 0x30D158) }
    var warning: Color { Color(hex: 0xFFD60A) }
    var shadow: Color { Color.black.opacity(isDark ? 0.45 : 0.12) }
    /// Neutral white/black tint used on neutral Liquid Glass selections.
    var neutralGlassTint: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.07)
    }
    /// Amberclad brand gradient for the app mark.
    var logoGradient: LinearGradient {
        LinearGradient(colors: [Color(hex: 0xFFC64B), accent, Color(hex: 0xD97706)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

private struct ThemeKey: EnvironmentKey {
    static let defaultValue = Theme(colorScheme: .dark, accent: Color(hex: AccentOption.defaultHex),
                                    accentHex: AccentOption.defaultHex)
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeKey.self] }
        set { self[ThemeKey.self] = newValue }
    }
}

extension View {
    /// Standard rounded card surface used across the app.
    func cardSurface(_ theme: Theme, radius: CGFloat = 14) -> some View {
        self
            .background(theme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
    }

    /// Applies a Liquid Glass material on macOS 26+ within `shape`, keeping the
    /// supplied fallback fill/stroke/shadow on older systems. Pass `active` to
    /// opt unselected controls out of creating a glass effect at all.
    @ViewBuilder
    func glassSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        active: Bool = true,
        fallbackFill: Color = .clear,
        fallbackStroke: Color? = nil,
        fallbackStrokeWidth: CGFloat = 1,
        fallbackShadow: Color? = nil,
        fallbackShadowRadius: CGFloat = 0,
        fallbackShadowY: CGFloat = 0
    ) -> some View {
        if #available(macOS 26.0, *) {
            if active {
                glassEffect(glassMaterial(tint: tint, interactive: interactive), in: shape)
            } else {
                self
            }
        } else if active {
            background(shape.fill(fallbackFill))
                .overlay(
                    shape.strokeBorder(
                        fallbackStroke ?? Color.clear,
                        lineWidth: fallbackStroke == nil ? 0 : fallbackStrokeWidth
                    )
                )
                .shadow(color: fallbackShadow ?? Color.clear, radius: fallbackShadowRadius, y: fallbackShadowY)
        } else {
            self
        }
    }
}

/// Groups nearby Liquid Glass shapes on macOS 26+; a plain container on older
/// systems or single-shape surfaces.
@MainActor
@ViewBuilder
func glassContainer<Content: View>(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) -> some View {
    if #available(macOS 26.0, *) {
        GlassEffectContainer(spacing: spacing, content: content)
    } else {
        content()
    }
}

@available(macOS 26.0, *)
private func glassMaterial(tint: Color?, interactive: Bool) -> Glass {
    var glass = Glass.regular
    if let tint { glass = glass.tint(tint) }
    if interactive { glass = glass.interactive() }
    return glass
}

/// Which edges of a horizontally scrolling viewport currently have content
/// scrolled past them.
struct HorizontalScrollEdgeFade: Equatable {
    var leading: Bool
    var trailing: Bool
}

enum SoftScrollEdges {
    static let defaultFadeWidth: CGFloat = 28
    static let scrollTolerance: CGFloat = 0.5

    static func state(contentOffsetX: CGFloat, contentInsetLeading: CGFloat,
                      contentSizeWidth: CGFloat, containerWidth: CGFloat) -> HorizontalScrollEdgeFade {
        let leadingOffset = contentOffsetX + contentInsetLeading
        return HorizontalScrollEdgeFade(
            leading: leadingOffset > scrollTolerance,
            trailing: contentSizeWidth - containerWidth - leadingOffset > scrollTolerance
        )
    }
}

private struct SoftHorizontalScrollEdgesModifier: ViewModifier {
    let fadeWidth: CGFloat
    @State private var fade = HorizontalScrollEdgeFade(leading: false, trailing: false)

    func body(content: Content) -> some View {
        content
            .mask {
                GeometryReader { proxy in
                    let width = max(proxy.size.width, 1)
                    let fraction = min(0.45, max(0, fadeWidth / width))
                    LinearGradient(
                        stops: gradientStops(fraction: fraction),
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width, height: max(proxy.size.height, 1))
                }
            }
            .onScrollGeometryChange(for: HorizontalScrollEdgeFade.self) { geometry in
                SoftScrollEdges.state(
                    contentOffsetX: geometry.contentOffset.x,
                    contentInsetLeading: geometry.contentInsets.leading,
                    contentSizeWidth: geometry.contentSize.width,
                    containerWidth: geometry.containerSize.width
                )
            } action: { _, newValue in
                if newValue != fade { fade = newValue }
            }
    }

    private func gradientStops(fraction: CGFloat) -> [Gradient.Stop] {
        if fade.leading && fade.trailing {
            return [
                .init(color: .clear, location: 0),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1 - fraction),
                .init(color: .clear, location: 1),
            ]
        }
        if fade.leading {
            return [
                .init(color: .clear, location: 0),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1),
            ]
        }
        if fade.trailing {
            return [
                .init(color: .black, location: 0),
                .init(color: .black, location: fraction),
                .init(color: .black, location: 1),
            ]
        }
        return [
            .init(color: .black, location: 0),
            .init(color: .black, location: 1),
        ]
    }
}

extension View {
    /// Softens a horizontally scrolling pill/chip viewport at its leading and
    /// trailing edges whenever content is scrolled past them.
    func softHorizontalScrollEdges(fadeWidth: CGFloat = SoftScrollEdges.defaultFadeWidth) -> some View {
        modifier(SoftHorizontalScrollEdgesModifier(fadeWidth: fadeWidth))
    }
}

/// A plain button style with a subtle hover highlight and no default chrome.
struct HoverButtonStyle: ButtonStyle {
    var theme: Theme
    var radius: CGFloat = 10
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 8
    /// Optional highlighted fill (used by menu rows to show the active accent).
    var hoverFill: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, theme: theme, radius: radius,
                  horizontalPadding: horizontalPadding, verticalPadding: verticalPadding,
                  hoverFill: hoverFill)
    }

    private struct HoverBody: View {
        let configuration: Configuration
        let theme: Theme
        let radius: CGFloat
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat
        let hoverFill: Color?
        @State private var hovering = false

        var body: some View {
            let fill: Color = if let hoverFill {
                configuration.isPressed ? hoverFill.opacity(1.35) : (hovering ? hoverFill : Color.clear)
            } else {
                configuration.isPressed ? theme.hover.opacity(1.6) : (hovering ? theme.hover : Color.clear)
            }
            configuration.label
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(fill)
                )
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

/// A filled accent button used for primary calls to action.
struct AccentButtonStyle: ButtonStyle {
    var theme: Theme
    var radius: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassSurface(
                in: RoundedRectangle(cornerRadius: radius, style: .continuous),
                tint: theme.accent,
                interactive: true,
                fallbackFill: theme.accent.opacity(configuration.isPressed ? 0.8 : 1)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// Accented Liquid Glass **capsule** for the primary Play / Resume action
/// (user decision 2026-12-28): accent-tinted glass in a pill shape with a
/// tinted fallback capsule before macOS 26.
struct AccentGlassCapsuleButtonStyle: ButtonStyle {
    var theme: Theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // Same metrics as `PillButtonStyle` (13 pt semibold/bold text +
            // 8 pt vertical padding) so every action pill is the same height.
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassSurface(
                in: Capsule(style: .continuous),
                tint: theme.accent,
                interactive: true,
                fallbackFill: theme.accent.opacity(configuration.isPressed ? 0.82 : 1),
                fallbackStroke: theme.accent.opacity(0.45),
                fallbackShadow: theme.accent.opacity(0.28),
                fallbackShadowRadius: 10,
                fallbackShadowY: 4
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// A white glass button for actions rendered over the dark video viewport.
struct VideoOverlayButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassSurface(
                in: Capsule(style: .continuous),
                tint: Color.white.opacity(0.14),
                interactive: true,
                fallbackFill: Color.white.opacity(configuration.isPressed ? 0.28 : 0.18),
                fallbackStroke: Color.white.opacity(0.25)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}