import AppKit
import SwiftUI
import PlexKit

/// Onboarding / Connect (PLAN.md §2.3): brand mark, strong-PIN sign-in with
/// the code shown large, browser handoff, then polling. No in-app web view.
struct SignInView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 20) {
                brandMark
                Text("Amberclad")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                Text("Your Plex library, native on Mac")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.textSecondary)

                cardContent
                    .frame(maxWidth: .infinity)
            }
            .frame(width: 440)
            .padding(30)
            .cardSurface(theme)
            .shadow(color: theme.shadow, radius: 30, y: 12)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var brandMark: some View {
        Group {
            if let icon = NSImage(named: NSImage.applicationIconName) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 64, height: 64)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(theme.logoGradient)
                        .frame(width: 64, height: 64)
                    Image(systemName: "play.rectangle.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white)
                }
                .shadow(color: theme.accent.opacity(0.35), radius: 18, y: 8)
            }
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        switch (app.phase, app.pinChallenge) {
        case (.awaitingAuthorization, let challenge?):
            awaitingAuthorization(challenge)
        case (.awaitingAuthorization, nil):
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting to Plex…")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
            }
            .frame(height: 120)
        default:
            signedOut
        }
    }

    private var signedOut: some View {
        VStack(spacing: 14) {
            if let error = app.signInError {
                Text(error)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.danger)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }
            Button {
                app.startSignIn()
            } label: {
                Label(app.signInError == nil ? "Sign in with Plex" : "Try Again",
                      systemImage: "person.crop.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(AccentButtonStyle(theme: theme, radius: 11))
            Text("Opens plex.tv in your browser — no password enters this app.")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
                .multilineTextAlignment(.center)
        }
    }

    private func awaitingAuthorization(_ challenge: PlexAuth.PinChallenge) -> some View {
        VStack(spacing: 16) {
            Text("Approve this request in your browser")
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
            Text(challenge.code)
                .font(.system(size: 20, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.accent)
                .textSelection(.enabled)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.vertical, 2)
            Text("Long codes identify this device's signing key — the browser page carries it automatically.")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
                .multilineTextAlignment(.center)

            Button {
                NSWorkspace.shared.open(challenge.authURL)
            } label: {
                Label("Open Plex", systemImage: "safari")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(AccentButtonStyle(theme: theme, radius: 10))

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text("Waiting for authorization…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textSecondary)
            }

            Button {
                app.cancelSignIn()
            } label: {
                Text("Cancel")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textTertiary)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Server picker: owned + shared servers from plex.tv/resources (PLAN.md §2.3
/// step 3). Connection probing/failover happens inside `AppState.serverRequest`.
struct ServerPickerView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 18) {
                Text("Choose a server")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(theme.textPrimary)

                if app.servers.isEmpty {
                    VStack(spacing: 10) {
                        Text("No Plex Media Server found on this account.")
                            .font(.system(size: 13.5))
                            .foregroundStyle(theme.textSecondary)
                        Button {
                            app.refreshServers()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                    }
                } else {
                    VStack(spacing: 8) {
                        ForEach(app.servers) { server in
                            Button {
                                Task { await app.selectServer(server) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "server.rack")
                                        .font(.system(size: 17))
                                        .foregroundStyle(theme.accent)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(server.name)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(theme.textPrimary)
                                        Text(server.owned ? "Owned by you" : "Shared with you")
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.textSecondary)
                                    }
                                    Spacer()
                                    if server.presence {
                                        Circle()
                                            .fill(theme.success)
                                            .frame(width: 7, height: 7)
                                            .help("Online")
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(theme.hover)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let error = app.signInError {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.danger)
                }

                Button {
                    app.signOut()
                } label: {
                    Text("Sign out")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.textTertiary)
                }
                .buttonStyle(.plain)
            }
            .frame(width: 440)
            .padding(28)
            .cardSurface(theme)
            .shadow(color: theme.shadow, radius: 30, y: 12)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Terminal connection failure with retry / sign-out escape hatches.
struct ConnectionFailureView: View {
    let message: String
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(theme.warning)
            Text("Couldn't reach your server")
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button {
                    app.retryConnection()
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.vertical, 2)
                }
                .buttonStyle(AccentButtonStyle(theme: theme, radius: 10))
                Button {
                    app.signOut()
                } label: {
                    Text("Sign out")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}