import AppKit
import SwiftUI
import PlaybackKit

/// Playback Info sheet: Presentation section (Step 14: live display/power
/// facts, PiP, the static screen-recording note and the advisory rows from
/// `PresentationAdvisory.compute`), plan + engine truth + badges + warnings +
/// sync status + Copy Diagnostics. Host/path only — never tokens or query
/// strings.
struct PlaybackInfoSheet: View {
    let playback: PlaybackCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Playback Info")
                        .font(.system(size: 18, weight: .bold))
                    if !playback.title.isEmpty {
                        Text([playback.title, playback.subtitle].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            if !playback.badges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(playback.badges, id: \.self) { badge in
                        Text(badge)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule(style: .continuous).fill(theme.chip))
                    }
                }
            }

            // Phase 6: local-file playback — chip + source line. The
            // coordinator sets `isLocalPlayback` only for local-file plans,
            // so this never shows for server streams.
            if playback.isLocalPlayback {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Offline · Downloaded")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule(style: .continuous).fill(theme.chip))
                    }
                    Text("Playing a downloaded file from this Mac — playback needs no server connection. Watch state still queues locally and syncs when the server is reachable.")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            presentationSection

            ScrollView {
                Text(diagnosticsText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(theme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.border, lineWidth: 1))

            HStack {
                Button {
                    let text = diagnosticsText
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    app.showToast("Playback diagnostics copied", style: .success)
                } label: {
                    Label(copied ? "Copied" : "Copy Diagnostics", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9))
                Spacer()
                Text("No tokens, headers or credentials are included.")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 620)
        .background(theme.background)
    }

    // MARK: - Presentation (Step 14)

    /// Live presentation facts + advisories, sourced from the coordinator's
    /// `DisplayEnvironment` and the single `advisoryInputs` source so the
    /// sheet, the chrome chip and the PRESENTATION diagnostics block agree.
    private var presentationSection: some View {
        let display = playback.display
        // One snapshot of the shared inputs feeds both the fact rows below
        // and the advisory rows, so they can never disagree within a render.
        let advisoryInputs = playback.advisoryInputs
        let advisories = PresentationAdvisory.compute(advisoryInputs)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Presentation")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.textSecondary)

            VStack(alignment: .leading, spacing: 4) {
                factRow("State", presentationStateLabel)
                factRow("Screen", screenText(display))
                factRow("EDR headroom", edrHeadroomText(display))
                factRow("HDR playback eligible", advisoryInputs.displayEligible.map { $0 ? "Yes" : "No" } ?? "unknown")
                factRow("Low Power Mode", advisoryInputs.lowPowerMode ? "On" : "Off")
                factRow("Picture in Picture", advisoryInputs.pipActive ? "Active" : "Inactive")
                factRow("Screen recording", "Not detected — static note, no detection is performed")
            }

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            if advisories.isEmpty {
                Text("No advisories for the current presentation.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(advisories) { advisory in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: advisory.severity == .warning
                                  ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(advisory.severity == .warning
                                                 ? theme.warning : theme.textSecondary)
                            Text(advisory.text)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .padding(12)
        .background(theme.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
    }

    private func factRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 140, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    /// Short honest presentation state name; transient phases keep the
    /// diagnostics label so nothing is rounded up to a settled state. This
    /// is the only human-readable state label (deliberately not fed into
    /// `advisoryInputs`, which the pure compute never reads).
    private var presentationStateLabel: String {
        switch playback.presentationPhase {
        case .inline: return "inline"
        case .mini: return "mini player"
        case .fullscreen: return "full-screen stage"
        case .hidden: return "hidden"
        case .closing: return "closing"
        case .tracking, .settling, .awaitingAnchor:
            return PlaybackCoordinator.presentationPhaseLabel(playback.presentationPhase)
        }
    }

    private func screenText(_ display: DisplayEnvironment) -> String {
        let name = display.screenName ?? "unknown"
        guard let scale = display.screenScale else { return name }
        return "\(name) · \(String(format: "%.1f", scale))×"
    }

    private func edrHeadroomText(_ display: DisplayEnvironment) -> String {
        let current = display.edrHeadroom.map { String(format: "current %.2f", $0) } ?? "current unknown"
        let potential = display.potentialEDRHeadroom.map { String(format: "potential %.2f", $0) }
            ?? "potential unknown"
        return "\(current) · \(potential)"
    }

    private var diagnosticsText: String {
        playback.diagnosticsText()
    }
}
