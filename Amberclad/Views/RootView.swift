import SwiftUI

/// Window shell: hidden title bar, icon-rail sidebar, single content route
/// stack (PLAN.md §2.2). Content-first: every phase renders edge-to-edge and
/// chrome floats above it.
struct RootView: View {
    @Environment(AppState.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @State private var backHovering = false
    @State private var isTopAreaHovering = false
    @State private var isTopSearchActive = false

    var body: some View {
        let theme = app.theme(for: colorScheme)
        let restBand: CGFloat = 36
        let revealedBand = restBand + (isTopSearchActive ? TopSearchControl.compactDropdownRevealHeight : 0)
        let titleBarPillsRevealed = isTopAreaHovering || isTopSearchActive
        ZStack {
            theme.background.ignoresSafeArea()
            content(theme: theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Phase 5 (Option B): the one persistent engine surface lives in a
            // window-level stage above page content, below the player's
            // page-chrome layer and toasts. The stage is always mounted so its
            // NSView identity (and the attached AetherPlayerView) never change.
            PlayerStageOverlay()
        }
        // Page chrome stays above the stage so the video surface renders
        // beneath the top bar and controls capsule (never covered by it).
        // Always mounted; it renders nothing unless the player route is on
        // top (keeps sibling identities stable). As an overlay (not a ZStack
        // sibling) its controls' intrinsic width never widens the page/stage
        // layout when the window is scaled near the minimum width.
        .overlay {
            PlayerPageChrome()
        }
        .environment(\.theme, theme)
        .preferredColorScheme(app.resolvedColorScheme)
        .tint(theme.accent)
        // Unstructured so reparenting the SwiftUI hosting view into the
        // window-content container (Dynamic Theater protection) never cancels
        // the launch restore mid-flight.
        .onAppear {
            // Seed the native-full-screen flag from the window's real state
            // (a system-restored full-screen window may not re-post the enter
            // notification; a window closed while full screen must not leave
            // the flag stale for a re-opened windowed one). The enter/exit
            // notifications keep it current afterwards.
            app.isWindowFullScreen =
                (NSApp.keyWindow ?? NSApp.mainWindow)?.styleMask.contains(.fullScreen) ?? false
            Task { @MainActor in await app.restoreSession() }
        }
        // Activation/sleep/wake lifecycle is single-sourced in AppDelegate
        // (Step 9); RootView no longer observes didBecomeActive itself.
        .task(id: app.phase == .ready) {
            #if DEBUG
            if app.phase == .ready {
                await PlaybackGate.runIfRequested(app: app)
                // Step 15: AMBERCLAD_PRESENTATION_GATE drives the real session
                // through the presentation stack (no-op unless its env is set;
                // yields while AMBERCLAD_PLAYBACK_GATE is set).
                await PresentationGate.runIfRequested(app: app)
            }
            #endif
        }
        .overlay(alignment: .bottom) {
            toastOverlay(theme: theme)
        }
        // Hover-revealed glass bubble for the always-visible back chevron.
        // Slides down from the top of the window with SwifTube's transition.
        .overlay(alignment: .topLeading) {
            if app.phase == .ready, !app.isPlayerOnTop,
               app.canGoBack, titleBarPillsRevealed {
                Color.clear
                    .frame(width: 26, height: 26)
                    .glassSurface(
                        in: Circle(),
                        interactive: false,
                        fallbackFill: theme.field,
                        fallbackStroke: theme.hairline,
                        fallbackShadow: theme.shadow,
                        fallbackShadowRadius: 12,
                        fallbackShadowY: 4
                    )
                    .clipShape(Circle())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .padding(.leading, WindowChromeConfigurator.titleBarBackLeading)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .ignoresSafeArea(edges: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(20)
            }
        }
        // Search stays mounted so its icon outline is always visible; only
        // its glass pill reveals with the title bar (expanded search keeps
        // the title bar engaged while typing/navigating results).
        .overlay(alignment: .topTrailing) {
            if app.phase == .ready, !app.isPlayerOnTop {
                TopSearchControl(
                    showsPill: titleBarPillsRevealed,
                    onActivityChange: { isTopSearchActive = $0 }
                )
                .environment(\.theme, theme)
                .tint(theme.accent)
                .padding(.trailing, 8)
                .padding(.top, 8)
                .ignoresSafeArea(edges: .top)
                .zIndex(21)
            }
        }
        // The back chevron itself stays visible at all times; only the glass
        // bubble around it reveals with the title bar.
        .overlay(alignment: .topLeading) {
            if app.phase == .ready, !app.isPlayerOnTop, app.canGoBack {
                Button {
                    backHovering = false
                    app.pop()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(backHovering ? theme.accent : theme.textPrimary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .onHover { backHovering = $0 }
                .help("Back (⌘[)")
                .accessibilityLabel("Back")
                .padding(.leading, WindowChromeConfigurator.titleBarBackLeading)
                .padding(.top, 8)
                .ignoresSafeArea(edges: .top)
                .zIndex(21)
            }
        }
        .background(
            TopAreaHoverMonitor(
                restBand: restBand,
                revealedBand: revealedBand,
                // Keep the title-bar hover band live on the player route too:
                // the native traffic lights reveal only from the top-left
                // title-bar region and hide again when the pointer leaves.
                isEnabled: app.phase == .ready,
                revealWidth: app.isPlayerOnTop
                    ? WindowChromeConfigurator.trafficLightRevealWidth
                    : nil,
                hovering: $isTopAreaHovering
            )
        )
        .background(WindowChromeConfigurator(
            showsTrafficLights: !app.isPlayerOnTop || isTopAreaHovering
        ))
        .background(navigationShortcuts)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            isTopAreaHovering = false
            backHovering = false
        }
        // Native full-screen tracking + stage carry-over guard: the
        // full-screen stage is a full-screen-mode-only presentation, so
        // leaving native full screen must not carry the stage into the
        // windowed window (user bug report 2026-12-29) — exit it to inline.
        // A stage morph still in flight when the exit notification lands is
        // armed via `pendingStageExitOnSettledFullscreen` and fires from the
        // phase-change handler below; only the window notification arms it,
        // so the windowed-by-design DEBUG presentation gate is unaffected.
        // (Single-window assumption: WindowGroup shares one AppState and the
        // notifications are window-agnostic.)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            app.isWindowFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            app.isWindowFullScreen = false
            switch app.presentation.output.phase {
            case .fullscreen:
                app.presentation.toggleFullscreenStage()
            case .inline, .mini, .hidden, .closing:
                break
            default:
                // .tracking / .settling / .awaitingAnchor: a morph is in
                // flight — fire the exit when it lands, or clear the flag if
                // it lands somewhere else (an exit flight lands inline).
                app.pendingStageExitOnSettledFullscreen = true
            }
        }
        .onChange(of: app.presentation.output.phase) { _, phase in
            guard app.pendingStageExitOnSettledFullscreen else { return }
            switch phase {
            case .fullscreen:
                if !app.isWindowFullScreen {
                    app.pendingStageExitOnSettledFullscreen = false
                    app.presentation.toggleFullscreenStage()
                }
            case .inline, .mini, .hidden, .closing:
                app.pendingStageExitOnSettledFullscreen = false
            default:
                break
            }
        }
        // Hoisted player shortcuts (Step 13): transport + mini toggle work
        // while inline, in the full-screen stage, AND while docked as mini
        // (the player route is popped there).
        .background(PlayerKeyboardShortcuts(app: app))
    }

    @ViewBuilder
    private func content(theme: Theme) -> some View {
        switch app.phase {
        case .signedOut, .awaitingAuthorization:
            SignInView()
        case .restoring:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Restoring your Plex session…")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .choosingServer:
            ServerPickerView()
        case .unlockingProfile(let user):
            ProfileUnlockView(user: user)
        case .failed(let message):
            ConnectionFailureView(message: message)
        case .ready:
            // Content fills the window; the Liquid Glass sidebar floats above
            // it so Home's horizontal shelves scroll underneath the glass.
            ZStack(alignment: .topLeading) {
                ContentArea()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !app.isPlayerOnTop {
                    // Keep cards scrolling behind the rail from receiving
                    // clicks or hover in the blank rail area.
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: app.sidebarWidth)
                        .frame(maxHeight: .infinity)
                        .onTapGesture {}
                        .onHover { _ in }
                        .accessibilityHidden(true)
                        .zIndex(9)
                    SidebarView()
                        .zIndex(10)
                }
            }
        }
    }

    @ViewBuilder
    private func toastOverlay(theme: Theme) -> some View {
        if let toast = app.toast {
            HStack(spacing: 8) {
                Image(systemName: toast.style == .success ? "checkmark.circle.fill"
                      : toast.style == .error ? "exclamationmark.circle.fill" : "info.circle")
                    .foregroundStyle(toast.style == .success ? theme.success
                                     : toast.style == .error ? theme.danger : theme.accent)
                Text(toast.text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .glassSurface(in: Capsule(style: .continuous), tint: theme.neutralGlassTint,
                          fallbackFill: theme.elevated, fallbackStroke: theme.hairline,
                          fallbackShadow: theme.shadow, fallbackShadowRadius: 18, fallbackShadowY: 6)
            .padding(.bottom, 22)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// ⌘[ / ⌘] back-forward and ⇧⌘H Home (PLAN.md §2.5).
    private var navigationShortcuts: some View {
        ZStack {
            Button("") { app.pop() }
                .keyboardShortcut("[", modifiers: .command)
            Button("") { app.redo() }
                .keyboardShortcut("]", modifiers: .command)
            Button("") { app.selectTopLevel(.home) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }
}

/// Switches on the top of the route stack; detail/item routes render full-page
/// with their own back affordance.
struct ContentArea: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch app.currentRoute {
            case .home:
                HomeView()
            case .watchlist:
                WatchlistView()
            case .library(let sectionID):
                LibraryView(sectionID: sectionID)
                    .id(sectionID)
            case .search:
                SearchView()
            case .activity:
                ActivityView()
            case .downloads:
                DownloadsView()
            case .settings:
                SettingsView()
            case .item(let ratingKey):
                DetailView(ratingKey: ratingKey)
                    .id(ratingKey)
            case .person(let tagKey, let name):
                PersonView(tagKey: tagKey, name: name)
                    .id(tagKey)
            case .player(let launch):
                PlayerPage(launch: launch)
                    .id(launch)
            }
        }
        .animation(.easeOut(duration: 0.18), value: app.routeStack.count)
        // Home shelves run full-bleed behind the floating sidebar; every other
        // route, and the full-window player stage, starts past the rail.
        .padding(.leading, app.currentRoute == .home || app.isPlayerOnTop ? 0 : app.sidebarWidth)
    }
}