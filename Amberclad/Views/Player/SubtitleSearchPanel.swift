import SwiftUI
import PlexKit

/// Shared two-letter language list for the player's subtitle search panel and
/// the Settings "Preferred subtitle language" picker (gap increments #1 and
/// #8). The engine matches these against track languages (ISO 639-1/2) when
/// auto-activating a subtitle track.
enum SubtitleLanguageOptions {
    static let all: [(code: String, name: String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("ru", "Russian"), ("ar", "Arabic"),
        ("hi", "Hindi"), ("zh", "Chinese"), ("ja", "Japanese"), ("ko", "Korean"),
        ("nl", "Dutch"), ("sv", "Swedish"), ("pl", "Polish"), ("tr", "Turkish"),
    ]
}

/// In-player subtitle search (gap increment #1, 2026-12-30): a dark popover
/// anchored at the subtitles menu button. Queries the PMS OpenSubtitles
/// search for the current item; each result attaches server-side and
/// registers with the engine as an external track — no playback reload.
/// Row states mirror `PlaybackCoordinator.SubtitleApplyState`.
struct SubtitleSearchPanel: View {
    let playback: PlaybackCoordinator

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            content
            footer
        }
        .padding(14)
        .frame(width: 380)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(hex: 0x18181B).opacity(0.96))
        )
        .environment(\.colorScheme, .dark)
        .onAppear {
            // Seeds `subtitleSearchLanguage` from the preference synchronously,
            // so the picker (bound to the same state) always displays the
            // language the running search actually uses (verifier Major 3).
            playback.openSubtitleSearch()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Text("Search subtitles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Spacer()
            Picker("", selection: Binding(
                get: { playback.subtitleSearchLanguage },
                set: { playback.setSubtitleSearchLanguage($0) }
            )) {
                ForEach(SubtitleLanguageOptions.all, id: \.code) { option in
                    Text(option.name).tag(option.code)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 140)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch playback.subtitleSearchPhase {
        case .idle:
            EmptyView()
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Searching OpenSubtitles…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 18)
        case .failed(let message):
            VStack(spacing: 8) {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                Button("Retry") {
                    playback.runSubtitleSearch()
                }
                .font(.system(size: 12, weight: .semibold))
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        case .loaded:
            if playback.subtitleSearchResults.isEmpty {
                Text("No subtitles found for this language.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 18)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(playback.subtitleSearchResults) { result in
                            row(result)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
    }

    private func row(_ result: PlexSubtitleSearchResult) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.displayTitle ?? result.title ?? "Subtitle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if result.hearingImpaired == true {
                        badge("SDH")
                    }
                    if result.forced == true {
                        badge("Forced")
                    }
                    let meta = rowMeta(result)
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                }
            }
            Spacer()
            applyControl(result)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
    }

    private func rowMeta(_ result: PlexSubtitleSearchResult) -> String {
        var parts: [String] = []
        if let provider = result.providerTitle, !provider.isEmpty { parts.append(provider) }
        let format = (result.format ?? result.codec ?? "").uppercased()
        if !format.isEmpty { parts.append(format) }
        return parts.joined(separator: " · ")
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.75))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(.white.opacity(0.12)))
    }

    @ViewBuilder
    private func applyControl(_ result: PlexSubtitleSearchResult) -> some View {
        switch playback.subtitleApplyStates[result.id] {
        case .applying:
            busy("Applying…")
        case .installing:
            busy("Installing…")
        case .installed:
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                Text("Added")
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.6))
        case .failed(let message):
            Button {
                playback.applySubtitle(result)
            } label: {
                Text("Retry")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .help(message)
        case .serverInstalled, .none:
            Button {
                playback.applySubtitle(result)
            } label: {
                Text("Get")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(.white.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    // MARK: - Footer

    private var footer: some View {
        Text("Searched and attached by your Plex server (OpenSubtitles).")
            .font(.system(size: 10.5))
            .foregroundStyle(.white.opacity(0.4))
    }
}
