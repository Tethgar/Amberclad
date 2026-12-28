import SwiftUI

/// Window shell: hidden title bar, icon-rail sidebar, single content route
/// stack (PLAN.md §2.2). Content-first: every phase renders edge-to-edge and
/// chrome floats above it.
struct RootView: View {
    @Environment(AppState.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.theme) private var theme

    var body: some View {
        let theme = app.theme(for: colorScheme)
        ZStack {
            theme.background.ignoresSafeArea()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Phase 5 (Option B): the one persistent engine surface lives in a
            // window-level stage above page content, below the player's
            // page-chrome layer and toasts. The stage is always mounted so its
            // NSView identity (and the attached AetherPlayerView) never change.
            PlayerStageOverlay()
            // Page chrome stays above the stage so the video surface renders
            // beneath the top bar and controls capsule (never covered by it).
            // Always mounted; it renders nothing unless the player route is on
            // top (keeps sibling identities stable).
            PlayerPageChrome()
        }
        .environment(\.theme, theme)
        .preferredColorScheme(app.resolvedColorScheme)
        .tint(theme.accent)
        .task { await app.restoreSession() }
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
        .background(navigationShortcuts)
        // Hoisted player shortcuts (Step 13): transport + mini toggle work
        // while inline, in the full-screen stage, AND while docked as mini
        // (the player route is popped there).
        .background(PlayerKeyboardShortcuts(app: app))
    }

    @ViewBuilder
    private var content: some View {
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
        case .failed(let message):
            ConnectionFailureView(message: message)
        case .ready:
            HStack(spacing: 0) {
                if !app.isPlayerOnTop {
                    SidebarView()
                }
                ContentArea()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            case .player(let launch):
                PlayerPage(launch: launch)
                    .id(launch)
            }

            if app.canGoBack && !app.isPlayerOnTop {
                Button {
                    app.pop()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                        .frame(width: 30, height: 30)
                        .glassSurface(in: Circle(), tint: theme.neutralGlassTint,
                                      fallbackFill: theme.elevated, fallbackStroke: theme.hairline)
                }
                .buttonStyle(.plain)
                .padding(.leading, 16)
                .padding(.top, 12)
                .help("Back (⌘[)")
            }
        }
        .animation(.easeOut(duration: 0.18), value: app.routeStack.count)
    }
}