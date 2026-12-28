import SwiftUI

/// Left icon rail (PLAN.md §2.2): 80 pt icons-only default, 204 pt expanded,
/// Browse section on top, account + Settings at the bottom.
struct SidebarView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    private var width: CGFloat { app.sidebarIconsOnly ? 80 : 204 }

    var body: some View {
        VStack(spacing: 3) {
            // Traffic-light clearance for the hidden title bar.
            Color.clear.frame(height: 32)

            sidebarRow(route: .home, title: "Home", systemImage: "house")
            sidebarRow(route: .search, title: "Search", systemImage: "magnifyingglass")
            sidebarRow(route: .activity, title: "Activity", systemImage: "person.2")
            sidebarRow(route: .downloads, title: "Downloads", systemImage: "arrow.down.circle",
                       badgeCount: app.downloads.activeCount + app.downloads.failedCount,
                       badgeHint: app.downloads.activeCount + app.downloads.failedCount == 1
                           ? "download in progress or failed"
                           : "downloads in progress or failed")

            if !app.sections.isEmpty {
                Rectangle()
                    .fill(theme.hairline)
                    .frame(height: 1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)

                ForEach(app.sections) { section in
                    if let id = section.sectionID {
                        sidebarRow(route: .library(sectionID: id),
                                   title: section.title ?? "Library",
                                   systemImage: libraryIcon(section.type))
                    }
                }
            }

            Spacer(minLength: 0)

            sidebarRow(route: .settings, title: "Settings", systemImage: "gearshape",
                       badgeCount: app.syncStatusModel.issueCount,
                       badgeHint: app.syncStatusModel.issueCount == 1
                           ? "sync row needs attention"
                           : "sync rows need attention")
            accountButton
                .padding(.bottom, 14)
                .padding(.top, 4)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(theme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.hairline)
                .frame(width: 1)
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
                            badgeCount: Int = 0,
                            badgeHint: String = "sync rows need attention") -> some View {
        let selected = app.topLevelRoute == route
        Button {
            app.selectTopLevel(route)
        } label: {
            if app.sidebarIconsOnly {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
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
                    Image(systemName: systemImage)
                        .font(.system(size: 14.5, weight: .medium))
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
        let initials = String(title.prefix(1)).uppercased()
        return Button {
            app.selectTopLevel(.settings)
        } label: {
            ZStack {
                Circle()
                    .fill(theme.logoGradient)
                    .frame(width: 30, height: 30)
                Text(initials)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
        .help("\(title)\nSigned in to Plex")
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