import AppKit
import SwiftUI
import PlexKit

/// Top-right search control (user decision 2026-12-28), matching SwifTube's
/// compact title-bar search: a 26 pt Liquid Glass circle with a 14 pt bold
/// magnifying glass that expands left into a 26 pt capsule field (max 360 pt)
/// with a results panel below.
struct TopSearchControl: View {
    /// Glass pill visibility (title bar hover / active search). The search
    /// icon itself is always visible, matching the back chevron.
    var showsPill: Bool = false
    var onActivityChange: ((Bool) -> Void)? = nil
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var expanded = false
    @State private var hovering = false
    @State private var expandHovering = false
    @FocusState private var focused: Bool

    static let buttonSize: CGFloat = 26
    /// Distance the glass pill slides down from the top on reveal: matches
    /// the hover strip's 8 pt top padding + 26 pt pill height.
    private static let pillRevealSlide: CGFloat = 34
    /// Extra hover-reveal band while the results panel is open so the pointer
    /// can travel from the field down onto suggestions without hiding.
    static let compactDropdownRevealHeight: CGFloat = 460
    private let expandedWidth: CGFloat = 360

    var body: some View {
        VStack(alignment: .trailing, spacing: 10) {
            searchControl
            if expanded {
                resultsPanel
                    .frame(width: expandedWidth)
            }
        }
        .frame(width: expanded ? expandedWidth : Self.buttonSize, alignment: .trailing)
        .animation(.easeInOut(duration: 0.2), value: expanded)
        .background(
            OutsideClickMonitor(isActive: expanded) {
                collapse()
            }
        )
        .onExitCommand {
            if expanded { collapse() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if expanded { collapse() }
        }
        .onChange(of: app.currentRoute) { _, _ in
            collapse()
        }
        .onChange(of: expanded) { _, isExpanded in
            withAnimation(.easeOut(duration: 0.18)) {
                onActivityChange?(isExpanded)
            }
        }
        .onDisappear {
            onActivityChange?(false)
        }
    }

    private var searchControl: some View {
        HStack(spacing: 6) {
            if expanded {
                searchInputContent
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
            searchButton
        }
        .padding(.leading, expanded ? 10 : 0)
        .padding(.trailing, 0)
        .frame(height: Self.buttonSize)
        .frame(maxWidth: expanded ? expandedWidth : Self.buttonSize)
        .background {
            if showsPill {
                Color.clear
                    .glassSurface(
                        in: Capsule(style: .continuous),
                        interactive: false,
                        fallbackFill: theme.field,
                        fallbackStroke: theme.hairline,
                        fallbackShadow: theme.shadow,
                        fallbackShadowRadius: 12,
                        fallbackShadowY: 4
                    )
                    .clipShape(Capsule(style: .continuous))
                    .transition(.offset(y: -Self.pillRevealSlide).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .clipShape(Capsule(style: .continuous))
    }

    private var searchButton: some View {
        Button {
            if expanded {
                focused = true
            } else {
                expanded = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    focused = true
                }
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(hovering ? theme.accent : theme.textPrimary)
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Search")
        .accessibilityLabel("Search")
    }

    private var searchInputContent: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.textTertiary)
                .frame(width: 16, height: 16)
            TextField("Search movies, shows, and episodes", text: Binding(
                get: { app.searchQuery },
                set: { app.searchQuery = $0 }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .foregroundStyle(theme.textPrimary)
            .focused($focused)
            .onChange(of: app.searchQuery) {
                app.searchDebounced()
            }
            if !app.searchQuery.isEmpty {
                Button {
                    app.searchQuery = ""
                    app.searchDebounced()
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
    }

    @ViewBuilder
    private var resultsPanel: some View {
        if app.trimmedSearchQuery.isEmpty {
            panelRow {
                HStack(spacing: 10) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.system(size: 15, weight: .light))
                        .foregroundStyle(theme.textTertiary)
                    Text("Search movies, shows and episodes")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.isDark ? Color.white.opacity(0.88) : theme.textSecondary)
                    Spacer(minLength: 0)
                }
            }
        } else if app.searchResults.isEmpty && app.catalogSearchDisplay.isEmpty {
            if app.searchLoading || app.catalogSearchLoading {
                panelRow {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Searching…")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.isDark ? Color.white.opacity(0.88) : theme.textSecondary)
                        Spacer(minLength: 0)
                    }
                }
            } else if let error = app.searchError ?? app.catalogSearchError {
                panelRow {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.warning)
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.isDark ? Color.white.opacity(0.88) : theme.textSecondary)
                            .lineLimit(3)
                        Spacer(minLength: 0)
                        Button("Retry") { app.searchDebounced() }
                            .buttonStyle(.plain)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                }
            } else {
                panelRow {
                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14, weight: .light))
                            .foregroundStyle(theme.textTertiary)
                        Text("No results for “\(app.trimmedSearchQuery)”")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.isDark ? Color.white.opacity(0.88) : theme.textSecondary)
                        Spacer(minLength: 0)
                    }
                }
            }
        } else {
            VStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(app.searchResults) { item in
                            SearchResultRow(item: item, compact: true) {
                                app.push(.item(ratingKey: item.ratingKey))
                                collapse()
                            }
                        }
                        if !app.catalogSearchDisplay.isEmpty {
                            HStack(spacing: 6) {
                                Text("Plex Catalog")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(theme.isDark ? Color.white.opacity(0.75) : theme.textSecondary)
                                Text("may not be on this server")
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.isDark ? Color.white.opacity(0.55) : theme.textTertiary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                            ForEach(app.catalogSearchDisplay) { result in
                                CatalogSearchRow(result: result, compact: true)
                            }
                        }
                        if app.searchLoading || app.catalogSearchLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Searching…")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.isDark ? Color.white.opacity(0.8) : theme.textSecondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 300)
                Divider()
                    .overlay(theme.hairline)
                Button {
                    app.push(.search)
                    collapse()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Expand Search")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(theme.isDark ? Color.white.opacity(0.92) : theme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(expandHovering
                                ? (theme.isDark ? Color.white.opacity(0.08) : theme.hover)
                                : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { expandHovering = $0 }
                .help("Open the full-window search")
                .accessibilityLabel("Expand Search")
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .glassSurface(
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                tint: theme.neutralGlassTint,
                interactive: false,
                fallbackFill: theme.elevated,
                fallbackStroke: theme.hairline,
                fallbackShadow: theme.shadow,
                fallbackShadowRadius: 18,
                fallbackShadowY: 8
            )
        }
    }

    private func panelRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .glassSurface(
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                tint: theme.neutralGlassTint,
                interactive: false,
                fallbackFill: theme.elevated,
                fallbackStroke: theme.hairline,
                fallbackShadow: theme.shadow,
                fallbackShadowRadius: 18,
                fallbackShadowY: 8
            )
    }

    private func collapse() {
        focused = false
        expanded = false
        expandHovering = false
    }
}

/// Calls `onOutsideClick` for a mouse-down anywhere outside this view (plus
/// the results panel band below it) while active, dismissing like a native
/// popover.
private struct OutsideClickMonitor: NSViewRepresentable {
    var isActive: Bool
    var onOutsideClick: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onOutsideClick = onOutsideClick
        nsView.setActive(isActive)
    }

    final class MonitorView: NSView {
        var onOutsideClick: (() -> Void)?
        nonisolated(unsafe) private var monitor: Any?
        private var active = false

        func setActive(_ newValue: Bool) {
            guard newValue != active else { return }
            active = newValue
            if active {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                    guard let self, let window = self.window, event.window === window else { return event }
                    // The monitor is the background of the whole control +
                    // results panel stack, so its bounds already include the
                    // panel; any click outside collapses.
                    let hit = self.convert(self.bounds, to: nil)
                    if !hit.contains(event.locationInWindow) {
                        let callback = self.onOutsideClick
                        DispatchQueue.main.async { callback?() }
                    }
                    return event
                }
            } else if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { setActive(false) }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}
