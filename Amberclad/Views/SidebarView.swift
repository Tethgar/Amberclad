import AppKit
import CoreImage
import SwiftUI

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

    private var width: CGFloat { app.sidebarWidth }

    var body: some View {
        VStack(spacing: 3) {
            // Traffic-light clearance for the hidden title bar.
            Color.clear.frame(height: 32)

            // User decision 2026-12-28: top order is Home then the library
            // sections (Search moved to the top-right floating control); no
            // divider lines on the sidebar.
            sidebarRow(route: .home, title: "Home", systemImage: "house")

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
                .padding(.bottom, 14)
                .padding(.top, 4)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background {
            SidebarGlassBackground(isDark: theme.isDark)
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
                    .frame(width: 40, height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(selected ? theme.selected : Color.clear)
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
                    .contentShape(Rectangle())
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
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(selected ? theme.selected : Color.clear)
                )
                .contentShape(Rectangle())
                .padding(.horizontal, 10)
            }
        }
        .buttonStyle(SidebarRowHoverStyle(theme: theme, selected: selected))
        .accessibilityLabel(badgeCount > 0
            ? "\(title), \(badgeCount) \(badgeHint)"
            : title)
        .help(badgeCount > 0
            ? "\(title) — \(badgeCount) \(badgeHint)"
            : title)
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

/// Clear Liquid Glass backdrop for the floating sidebar (user decisions
/// 2026-12-28): real within-window Liquid Glass (`NSGlassEffectView`, the
/// view behind SwiftUI `glassEffect`) that blurs/refracts Home shelves
/// scrolling behind it, with blank rail areas matching the window background
/// exactly and visual values identical while the window is focused or
/// unfocused.
///
/// `NSGlassEffectView` changes material when the window loses key status.
/// Locking `_subduedState = 1` selects its stable subdued glass rendering for
/// both states; a color matrix then removes the material's gray floor so an
/// empty light rail maps to pure white and an empty dark rail to black while
/// blurred content behind stays visible. The glass view extends past the
/// rail and is clipped so its own lensing rim never draws a hairline over
/// blank space. If AppKit's glass view is ever unavailable, the fixed-active
/// `.hudWindow` effect view is used as a fallback.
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
    private let glassView: NSView
    private var isDark = true
    private var appliedDark: Bool?

    /// Dark mode subtracts the glass floor's linear-light pedestal so black
    /// backgrounds read as black. Light mode applies a gain/bias contrast
    /// matrix that maps the glass's gray floor to pure white, so the rail
    /// matches blank white space while blurred shelves behind remain visible.
    private static let darkFloorBias: CGFloat = 0.007
    private static let lightGain: CGFloat = 1.5
    private static let lightBias: CGFloat = -0.3

    override init(frame frameRect: NSRect) {
        let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type
        if let glassClass {
            let view = glassClass.init(frame: .zero)
            // Keep this glass as its own layer/shape rather than blending into
            // nearby controls, and make it a full-height rectangular pane.
            if view.responds(to: Selector(("set_disableEmbeddingCount:"))) {
                view.setValue(1, forKey: "_disableEmbeddingCount")
            }
            if view.responds(to: Selector(("setCornerRadius:"))) {
                view.setValue(0, forKey: "cornerRadius")
            }
            // Fixed subdued glass appearance: identical when focused or not.
            if view.responds(to: Selector(("set_subduedState:"))) {
                view.setValue(1, forKey: "_subduedState")
            }
            glassView = view
        } else {
            let effect = NSVisualEffectView()
            effect.material = .hudWindow
            effect.blendingMode = .withinWindow
            effect.state = .active
            glassView = effect
        }
        super.init(frame: frameRect)
        glassView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassView)
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            // Extend past the rail edge and clip so the glass view's own
            // rim never paints a hairline over blank space.
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 32),
            glassView.topAnchor.constraint(equalTo: topAnchor, constant: -32),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 32),
        ])
        wantsLayer = true
        layer?.masksToBounds = true
        layerUsesCoreImageFilters = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        appliedDark = nil
        setDark(isDark)
    }

    func setDark(_ dark: Bool) {
        isDark = dark
        guard appliedDark != dark, let layer else { return }
        appliedDark = dark
        glassView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        layer.filters = dark
            ? [Self.colorMatrix(gain: 1, bias: -Self.darkFloorBias)]
            : [Self.colorMatrix(gain: Self.lightGain, bias: Self.lightBias)]
    }

    private static func colorMatrix(gain: CGFloat, bias: CGFloat) -> CIFilter {
        let filter = CIFilter(name: "CIColorMatrix")!
        filter.setValue(CIVector(x: gain, y: 0, z: 0, w: 0), forKey: "inputRVector")
        filter.setValue(CIVector(x: 0, y: gain, z: 0, w: 0), forKey: "inputGVector")
        filter.setValue(CIVector(x: 0, y: 0, z: gain, w: 0), forKey: "inputBVector")
        filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        filter.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")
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