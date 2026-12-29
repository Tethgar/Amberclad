import AppKit
import CoreImage
import SwiftUI

/// Icon-rail metrics ported from SwifTube's `SidebarLayout`: the 40 pt icon
/// button sits in a 60 pt row inset by 10 pt on each side; the row padding
/// shifts the icon column so its center lands on the yellow traffic light's
/// x-center (44 pt) instead of the sidebar's geometric center (40 pt).
@MainActor
enum SidebarLayout {
    static let iconsOnlyWidth: CGFloat = 80
    static let iconButtonSize: CGFloat = 40
    static let iconsOnlyHorizontalPadding: CGFloat = 10
    static let iconsOnlyRowWidth = iconsOnlyWidth - iconsOnlyHorizontalPadding * 2

    static func iconsOnlyRowPadding() -> (leading: CGFloat, trailing: CGFloat) {
        let centerX = WindowChromeConfigurator.trafficLightCenterX
        let total = iconsOnlyHorizontalPadding * 2
        let leading = min(total, max(0, centerX - iconsOnlyRowWidth / 2))
        return (leading, total - leading)
    }
}

/// Left icon rail (PLAN.md §2.2): 80 pt icons-only default, 204 pt expanded.
/// Top: Home, library sections. Bottom: Downloads, Activity, profile avatar
/// (Settings + profile switching live in the avatar popover; Search is the
/// top-right floating glass control). Rendered as a floating Liquid Glass
/// panel over the content layer (user decision 2026-12-28) so horizontally
/// scrolling Home shelves travel behind it.
struct SidebarView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var showProfileSwitcher = false
    @State private var hoveredLabel: SidebarHoverLabelState?

    private var width: CGFloat { app.sidebarWidth }

    var body: some View {
        VStack(spacing: 3) {
            // Traffic-light clearance for the hidden title bar.
            Color.clear.frame(height: 32)

            // Top order: Home, Watchlist, then the library sections (Search
            // moved to the top-right floating control); no divider lines.
            sidebarRow(route: .home, title: "Home", systemImage: "house")
            sidebarRow(route: .watchlist, title: "Watchlist", systemImage: "bookmark")

            ForEach(app.sections) { section in
                if let id = section.sectionID {
                    sidebarRow(route: .library(sectionID: id),
                               title: section.title ?? "Library",
                               systemImage: libraryIcon(section.type))
                }
            }

            Spacer(minLength: 0)

            // Bottom stack: Downloads, Activity, then the profile avatar.
            // The Settings cog is hidden (user decision 2026-12-28): Settings
            // is reachable from the profile switcher flyout.
            sidebarRow(route: .downloads, title: "Downloads", systemImage: "arrow.down.circle",
                       badgeCount: app.downloads.activeCount + app.downloads.failedCount,
                       badgeHint: app.downloads.activeCount + app.downloads.failedCount == 1
                           ? "download in progress or failed"
                           : "downloads in progress or failed")
            sidebarRow(route: .activity, title: "Activity", systemImage: "waveform.path.ecg",
                       activityIcon: true)
            accountButton
                .padding(.leading, app.sidebarIconsOnly ? SidebarLayout.iconsOnlyRowPadding().leading : 0)
                .padding(.trailing, app.sidebarIconsOnly ? SidebarLayout.iconsOnlyRowPadding().trailing : 0)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.bottom, 14)
                .padding(.top, 4)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background {
            SidebarGlassBackground(isDark: theme.isDark)
        }
        .coordinateSpace(name: "sidebarRoot")
        .onPreferenceChange(SidebarHoverLabelPreferenceKey.self) { state in
            guard state != hoveredLabel else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                hoveredLabel = state
            }
        }
        .overlay(alignment: .topLeading) {
            if app.sidebarIconsOnly, let label = hoveredLabel {
                SidebarHoverPopout(title: label.title, selected: label.selected, theme: theme)
                    .id(label.title)
                    .offset(
                        x: label.frame.maxX + 6,
                        y: label.frame.midY - SidebarHoverPopout.height / 2
                    )
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .zIndex(100)
            }
        }
    }

    @ViewBuilder
    private func sidebarGlyph(systemImage: String, activityIcon: Bool, iconsOnly: Bool) -> some View {
        if activityIcon {
            PlexActivityIcon()
                .stroke(style: StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round))
                .frame(width: iconsOnly ? 18 : 16, height: iconsOnly ? 18 : 16)
        } else {
            Image(systemName: systemImage)
                .font(.system(size: iconsOnly ? 16 : 14.5, weight: .medium))
        }
    }

    private func libraryIcon(_ type: String?) -> String {
        switch type {
        case "movie": return "film"
        case "show": return "tv"
        default: return "photoStack"
        }
    }

    @ViewBuilder
    private func sidebarRow(route: AppState.Route, title: String, systemImage: String,
                            activityIcon: Bool = false,
                            badgeCount: Int = 0,
                            badgeHint: String = "sync rows need attention") -> some View {
        let selected = app.topLevelRoute == route
        Button {
            app.selectTopLevel(route)
        } label: {
            if app.sidebarIconsOnly {
                sidebarGlyph(systemImage: systemImage, activityIcon: activityIcon, iconsOnly: true)
                    .foregroundStyle(selected ? theme.accent : theme.textSecondary)
                    .frame(width: SidebarLayout.iconButtonSize, height: SidebarLayout.iconButtonSize)
                    .glassSurface(
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous),
                        tint: selected ? theme.neutralGlassTint : nil,
                        interactive: selected,
                        active: selected,
                        fallbackFill: theme.selected
                    )
                    .overlay(alignment: .topTrailing) {
                        if badgeCount > 0 {
                            // Dot-only in the 80 pt rail: same frame, no layout shift.
                            Circle()
                                .fill(theme.danger)
                                .frame(width: 8, height: 8)
                                .padding(4)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                HStack(spacing: 10) {
                    sidebarGlyph(systemImage: systemImage, activityIcon: activityIcon, iconsOnly: false)
                        .frame(width: 20)
                    Text(title)
                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if badgeCount > 0 {
                        Text("\(min(badgeCount, 99))")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(theme.danger))
                    }
                }
                .foregroundStyle(selected ? theme.accent : theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassSurface(
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous),
                    tint: selected ? theme.neutralGlassTint : nil,
                    interactive: selected,
                    active: selected,
                    fallbackFill: theme.selected
                )
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.horizontal, 10)
            }
        }
        .buttonStyle(SidebarRowHoverStyle(theme: theme, selected: selected))
        .accessibilityLabel(badgeCount > 0
            ? "\(title), \(badgeCount) \(badgeHint)"
            : title)
        .modifier(SidebarRowHelp(title: app.sidebarIconsOnly
            ? nil
            : (badgeCount > 0 ? "\(title) — \(badgeCount) \(badgeHint)" : title)))
        .padding(.leading, app.sidebarIconsOnly ? SidebarLayout.iconsOnlyRowPadding().leading : 0)
        .padding(.trailing, app.sidebarIconsOnly ? SidebarLayout.iconsOnlyRowPadding().trailing : 0)
        .modifier(SidebarHoverReporter(title: title, selected: selected, iconsOnly: app.sidebarIconsOnly))
        .frame(maxWidth: .infinity, alignment: app.sidebarIconsOnly ? .center : .leading)
    }

    private var accountButton: some View {
        let title = app.account?.title ?? app.account?.friendlyName ?? "Account"
        let hasOtherProfiles = app.homeUsers.contains { $0.id != (app.activeProfileID ?? app.account?.id) }
        let syncIssues = app.syncStatusModel.issueCount
        return Button {
            showProfileSwitcher.toggle()
        } label: {
            ProfileAvatar(title: title, urlString: app.activeAvatarURL, size: 30)
                .overlay(alignment: .topTrailing) {
                    if syncIssues > 0 {
                        // The Settings row (and its sync-issue badge) lives in
                        // the popover now; keep the persistent failure
                        // indicator visible on the avatar trigger.
                        Circle()
                            .fill(theme.danger)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().strokeBorder(theme.sidebar, lineWidth: 1.5))
                            .offset(x: 3, y: -3)
                    }
                }
                .overlay(
                    Circle()
                        .strokeBorder(theme.hairline, lineWidth: showProfileSwitcher ? 1.5 : 0)
                        .frame(width: 34, height: 34)
                )
        }
        .buttonStyle(.plain)
        .help(hasOtherProfiles
              ? "\(title)\nSwitch Plex Home profile, Settings"
              : "\(title)\nPlex Home profile, Settings")
        .accessibilityLabel("Account and Settings")
        .accessibilityHint(syncIssues > 0
            ? "Switch Plex profile or open Settings. \(syncIssues) sync \(syncIssues == 1 ? "row needs" : "rows need") attention."
            : "Switch Plex profile or open Settings.")
        .popover(isPresented: $showProfileSwitcher, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Switch Profile")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    if app.homeUsers.count > 1 {
                        Text("\(app.homeUsers.count) profiles")
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
                ProfileSwitcherList(onSwitched: { showProfileSwitcher = false })
                Divider()
                    .overlay(theme.hairline)
                Button {
                    showProfileSwitcher = false
                    app.selectTopLevel(.settings)
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(12)
            .frame(width: 270)
            .environment(\.theme, theme)
            .task { await app.refreshHomeProfiles() }
        }
    }
}

/// Hover capsule metadata, ported from SwifTube's `SidebarView.swift`
/// (`SidebarHoverLabelState`, `SidebarHoverLabelPreferenceKey`,
/// `SidebarHoverPopout`): hovering an icon-only row floats a 26 pt liquid
/// glass capsule with the row title to the right of the rail.
private struct SidebarHoverLabelState: Equatable {
    let title: String
    let selected: Bool
    let frame: CGRect
}

private struct SidebarHoverLabelPreferenceKey: PreferenceKey {
    static let defaultValue: SidebarHoverLabelState? = nil

    static func reduce(value: inout SidebarHoverLabelState?, nextValue: () -> SidebarHoverLabelState?) {
        value = nextValue() ?? value
    }
}

private struct SidebarRowHelp: ViewModifier {
    let title: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let title {
            content.help(title)
        } else {
            content
        }
    }
}

private struct SidebarHoverReporter: ViewModifier {
    let title: String
    let selected: Bool
    let iconsOnly: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SidebarHoverLabelPreferenceKey.self,
                        value: iconsOnly && hovering
                            ? SidebarHoverLabelState(
                                title: title,
                                selected: selected,
                                frame: proxy.frame(in: .named("sidebarRoot"))
                            )
                            : nil
                    )
                }
            )
            .onHover { hovering = $0 }
    }
}

private struct SidebarHoverPopout: View {
    static let height: CGFloat = 26

    let title: String
    let selected: Bool
    let theme: Theme

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(theme.textPrimary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .frame(height: Self.height)
            .glassSurface(
                in: Capsule(style: .continuous),
                interactive: false,
                fallbackFill: theme.elevated,
                fallbackStroke: theme.border,
                fallbackShadow: theme.shadow,
                fallbackShadowRadius: 12,
                fallbackShadowY: 4
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(selected ? theme.accent.opacity(0.4) : Color.clear, lineWidth: 1)
            )
    }
}

/// Sidebar glass backdrop (user decisions 2026-12-28): a real within-window
/// blur of the Home shelves scrolling behind the rail, with the blank rail
/// mapped exactly to the window background (pure white in light mode, black
/// in dark mode) and identical visual values focused or unfocused.
///
/// Uses `NSVisualEffectView` with `state = .active` (no key-window adaptation)
/// and a per-channel CIColorMatrix on the wrapping layer to remove the
/// material's neutral pedestal (`.hudWindow` carries a gray floor). This keeps
/// the panel uniform right up to every edge — unlike NSGlassEffectView, whose
/// edge refraction leaves a gray vignette near the window edge — while the
/// blurred content behind stays visible.
private struct SidebarGlassBackground: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> SidebarGlassNSView {
        let view = SidebarGlassNSView()
        view.setDark(isDark)
        return view
    }

    func updateNSView(_ nsView: SidebarGlassNSView, context: Context) {
        nsView.setDark(isDark)
    }
}

private final class SidebarGlassNSView: NSView {
    private let effect = NSVisualEffectView()
    private var isDark = true
    private var appliedDark: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        NSLayoutConstraint.activate([
            effect.leadingAnchor.constraint(equalTo: leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: trailingAnchor),
            effect.topAnchor.constraint(equalTo: topAnchor),
            effect.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        wantsLayer = true
        layerUsesCoreImageFilters = true
        applyFilterIfPossible()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The backing layer can be created/replaced around window attachment;
        // force the color matrix to reapply once layout settles (a lost layer
        // filter leaves the light rail at the material's 250/250/252 pedestal
        // instead of pure 255 white).
        appliedDark = nil
        applyFilterIfPossible()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        applyFilterIfPossible()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyFilterIfPossible()
    }

    func setDark(_ dark: Bool) {
        isDark = dark
        applyFilterIfPossible()
    }

    /// Applies the per-channel matrix only when the backing layer can accept
    /// it; `appliedDark` is cleared whenever the layer is missing or its
    /// filters were dropped so the next layout/update re-applies them.
    private func applyFilterIfPossible() {
        guard let layer else {
            appliedDark = nil
            return
        }
        if appliedDark == isDark, let filters = layer.filters, !filters.isEmpty { return }
        appliedDark = isDark
        if isDark {
            effect.appearance = NSAppearance(named: .darkAqua)
            layer.filters = [Self.colorMatrix(gain: 1, biasR: -0.011, biasG: -0.011, biasB: -0.010)]
        } else {
            effect.appearance = NSAppearance(named: .aqua)
            layer.filters = [Self.colorMatrix(gain: 1.5, biasR: -0.3, biasG: -0.3, biasB: -0.291)]
        }
    }

    private static func colorMatrix(gain: CGFloat, biasR: CGFloat, biasG: CGFloat, biasB: CGFloat) -> CIFilter {
        let filter = CIFilter(name: "CIColorMatrix")!
        filter.setValue(CIVector(x: gain, y: 0, z: 0, w: 0), forKey: "inputRVector")
        filter.setValue(CIVector(x: 0, y: gain, z: 0, w: 0), forKey: "inputGVector")
        filter.setValue(CIVector(x: 0, y: 0, z: gain, w: 0), forKey: "inputBVector")
        filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        filter.setValue(CIVector(x: biasR, y: biasG, z: biasB, w: 0), forKey: "inputBiasVector")
        return filter
    }
}

/// Official Plex Activity glyph: a rounded horizontal–drop–spike–horizontal
/// pulse line, traced from the user-supplied Plex Activity icon reference.
private struct PlexActivityIcon: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: p(2.7, 12.0))
        path.addLine(to: p(6.0, 12.0))
        path.addLine(to: p(9.6, 18.8))
        path.addLine(to: p(15.4, 5.2))
        path.addLine(to: p(19.8, 12.0))
        path.addLine(to: p(21.3, 12.0))
        return path
    }
}

/// Sidebar row hover: subtle highlight, accent stays for selection.
private struct SidebarRowHoverStyle: ButtonStyle {
    var theme: Theme
    var selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowHoverBody(configuration: configuration, theme: theme, selected: selected)
    }

    private struct SidebarRowHoverBody: View {
        let configuration: Configuration
        let theme: Theme
        let selected: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(hovering && !selected ? theme.hover : Color.clear)
                )
                .opacity(configuration.isPressed ? 0.7 : 1)
                .onHover { hovering = $0 }
        }
    }
}