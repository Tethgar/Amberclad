import AppKit
import SwiftUI
import PlexKit

/// Plex profile picture with an initials-gradient fallback while the image
/// loads (or when a profile has no avatar). The Plex avatar URL is
/// cache-busted by Plex (`?c=…`) when the picture changes, so a refreshed
/// `urlString` automatically loads the new artwork.
struct ProfileAvatar: View {
    let title: String
    var urlString: String? = nil
    var size: CGFloat = 28
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
            } else {
                Circle()
                    .fill(theme.logoGradient)
                    .frame(width: size, height: size)
                Text(String(title.prefix(1)).uppercased())
                    .font(.system(size: size * 0.44, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: "\(title)|\(urlString ?? "")") {
            let requestedTitle = title
            let requestedURL = urlString
            image = nil
            guard let data = await app.profileAvatarData(for: requestedURL),
                  let loaded = NSImage(data: data) else { return }
            guard !Task.isCancelled, title == requestedTitle, urlString == requestedURL else { return }
            image = loaded
        }
    }
}

/// Plex Home profile list with inline PIN prompt. Reused by the sidebar
/// account popover and the Settings Account card. Switching resolves the
/// target's tokens before anything is torn down, so a failed/cancelled PIN
/// leaves the current profile (and playback) untouched.
struct ProfileSwitcherList: View {
    var onSwitched: (() -> Void)? = nil
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var pinTarget: PlexHomeUser?
    @State private var pin = ""
    @State private var errorMessage: String?
    @FocusState private var pinFocused: Bool

    private var currentID: String? { app.activeProfileID ?? app.account?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if app.homeUsers.isEmpty {
                Text(app.account?.title ?? app.account?.friendlyName ?? "Account")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            } else {
                ForEach(app.homeUsers) { user in
                    profileRow(user)
                }
            }
            if let target = pinTarget {
                pinPrompt(for: target)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
            }
        }
    }

    private func profileRow(_ user: PlexHomeUser) -> some View {
        let isCurrent = user.id == currentID
        let isSwitching = app.switchingProfileID == user.id
        return Button {
            select(user)
        } label: {
            HStack(spacing: 9) {
                ProfileAvatar(title: user.title, urlString: user.thumb, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(user.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text(roleLine(user, isCurrent: isCurrent))
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                if isSwitching {
                    ProgressView()
                        .controlSize(.mini)
                } else if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isCurrent ? theme.selected : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(app.switchingProfileID != nil)
        .help(user.title)
    }

    private func roleLine(_ user: PlexHomeUser, isCurrent: Bool) -> String {
        var parts: [String] = []
        if user.homeAdmin { parts.append("Admin") }
        if user.guest { parts.append("Guest") }
        if user.restricted { parts.append("Restricted") }
        if isCurrent { parts.append("Current") }
        return parts.isEmpty ? "Plex Home profile" : parts.joined(separator: " · ")
    }

    private func pinPrompt(for user: PlexHomeUser) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .overlay(theme.hairline)
            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.accent)
                Text("Enter PIN for \(user.title)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
            }
            HStack(spacing: 6) {
                SecureField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 130)
                    .focused($pinFocused)
                    .onSubmit { submitPin(for: user) }
                Button("Switch") {
                    submitPin(for: user)
                }
                .buttonStyle(AccentButtonStyle(theme: theme, radius: 8))
                .disabled(pin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || app.switchingProfileID != nil)
                Button("Cancel") {
                    pinTarget = nil
                    pin = ""
                    errorMessage = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
    }

    private func select(_ user: PlexHomeUser) {
        guard app.switchingProfileID == nil else { return }
        errorMessage = nil
        guard user.id != currentID else { return }
        // Always try without a PIN: the home-users password flag is not a
        // reliable signal; plex.tv's 1041 PIN-required response is.
        pinTarget = nil
        pin = ""
        performSwitch(user, pin: nil)
    }

    private func submitPin(for user: PlexHomeUser) {
        let value = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, app.switchingProfileID == nil else { return }
        errorMessage = nil
        performSwitch(user, pin: value)
    }

    private func performSwitch(_ user: PlexHomeUser, pin pinValue: String?) {
        Task { @MainActor in
            do {
                try await app.switchHomeUser(user, pin: pinValue)
                pinTarget = nil
                pin = ""
                errorMessage = nil
                onSwitched?()
            } catch let error as PlexHomeSwitchError {
                switch error {
                case .pinRequired:
                    pinTarget = user
                    pin = ""
                    pinFocused = true
                case .pinRejected:
                    errorMessage = "Incorrect PIN. Try again."
                    pin = ""
                    pinFocused = true
                case .tokenRejected:
                    app.sessionRejectedForProfileSwitch()
                default:
                    errorMessage = error.localizedDescription
                }
            } catch let error as PlexAPIError where error == .tokenExpired {
                app.sessionRejectedForProfileSwitch()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Launch-time PIN prompt for a remembered PIN-protected Plex Home profile.
struct ProfileUnlockView: View {
    let user: PlexHomeUser
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var pin = ""
    @State private var errorMessage: String?
    @FocusState private var pinFocused: Bool

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 16) {
                ProfileAvatar(title: user.title, urlString: user.thumb, size: 56)
                Text(user.title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(theme.textPrimary)
                Text("Enter your Plex Home PIN to switch profiles.")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary)
                SecureField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
                    .focused($pinFocused)
                    .onSubmit { submit() }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.danger)
                }
                HStack(spacing: 10) {
                    Button("Switch Profile") {
                        submit()
                    }
                    .buttonStyle(AccentButtonStyle(theme: theme, radius: 10))
                    .disabled(pin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || app.switchingProfileID != nil)
                    Button("Continue as \(app.adminAccount?.title ?? "admin")") {
                        app.cancelPendingProfileUnlock()
                    }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                }
            }
            .frame(width: 420)
            .padding(30)
            .cardSurface(theme)
            .shadow(color: theme.shadow, radius: 30, y: 12)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { pinFocused = true }
    }

    private func submit() {
        let value = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, app.switchingProfileID == nil else { return }
        errorMessage = nil
        Task { @MainActor in
            do {
                try await app.unlockPendingProfile(pin: value)
                pin = ""
            } catch let error as PlexHomeSwitchError {
                switch error {
                case .pinRejected, .pinRequired:
                    errorMessage = "Incorrect PIN. Try again."
                    pin = ""
                    pinFocused = true
                case .tokenRejected:
                    app.sessionRejectedForProfileSwitch()
                default:
                    errorMessage = error.localizedDescription
                }
            } catch let error as PlexAPIError where error == .tokenExpired {
                app.sessionRejectedForProfileSwitch()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
