import SwiftUI
import PlexKit
import DownloadsKit

/// The download action offered on the item detail actions row (Phase 6
/// Step 12/13): a round Liquid Glass icon button that expands a flyout popover
/// with the available download options. SwiftUI `Menu` labels drop
/// background/glass styling on macOS, so the control is a plain button plus a
/// popover (matching SwifTube's `DownloadMenuButton` pattern).
///
/// Two states:
/// - Nothing queued/completed → "Download" (original bytes) plus, only when
///   the Compatible preference is ON **and** the item is not Dolby Vision
///   Profile 5, "Download Compatible (Beta)". The default-OFF enforcement
///   lives here (PLAN §9): the engine would accept either variant, but the
///   UI never offers Compatible until the user opts in, and DV P5 is never
///   offered because Plex cannot transcode it (the engine re-checks).
/// - Rows exist → "Play Offline" (when a completed file is playable) and
///   "Remove Download" (cancels in-flight rows, deletes finished files).
///
/// Multi-part items enqueue every part of the first media (one row per
/// part; offline playback plays parts in order — a documented limitation).
struct DownloadControls: View {
    let item: PlexMetadata
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var showingOptions = false

    private var hasRows: Bool {
        app.downloads.records.contains { $0.ratingKey == item.ratingKey }
    }
    private var hasPlayable: Bool {
        app.downloads.isDownloaded(ratingKey: item.ratingKey)
    }
    /// Compatible is offered only with the preference ON and a non-DV-P5
    /// item; the engine's `enqueueCompatible` re-checks DV P5 before any
    /// request, so this gate is UI-only by design.
    private var offersCompatible: Bool {
        app.downloads.preferences.compatibleEnabled
            && !CompatibleQueuePolicy.isBlockedDolbyVisionProfile5(item, mediaIndex: 0)
    }

    var body: some View {
        Button {
            showingOptions.toggle()
        } label: {
            Image(systemName: hasRows ? "arrow.down.circle.fill" : "arrow.down.circle")
        }
        .buttonStyle(RoundGlassButtonStyle(theme: theme))
        .help(hasRows
              ? "This item is downloaded on this Mac"
              : "Save this item on this Mac for offline playback")
        .accessibilityLabel(hasRows ? "Downloaded" : "Download")
        .accessibilityHint("Show download options")
        .popover(isPresented: $showingOptions, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                if hasRows {
                    if hasPlayable {
                        option("Play Offline", symbol: "play.fill", accented: true) {
                            playOffline()
                        }
                    }
                    option("Remove Download", symbol: "trash", destructive: true) {
                        Task { await remove() }
                    }
                } else {
                    option("Download", symbol: "arrow.down.circle.fill", accented: true) {
                        Task { await download(variant: .original) }
                    }
                    if offersCompatible {
                        option("Download Compatible (Beta)", symbol: "arrow.down.circle") {
                            Task { await download(variant: .compatible) }
                        }
                    }
                }
            }
            .padding(6)
            .frame(minWidth: 220)
            .environment(app)
            .environment(\.theme, theme)
            .tint(theme.accent)
            .preferredColorScheme(app.resolvedColorScheme)
        }
    }

    private func option(_ title: String, symbol: String? = nil,
                        accented: Bool = false, destructive: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button {
            showingOptions = false
            action()
        } label: {
            HStack(spacing: 8) {
                if let symbol {
                    Image(systemName: symbol)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                }
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: accented ? .semibold : .medium))
            .foregroundStyle(destructive
                ? theme.danger
                : (accented ? theme.accent : theme.textPrimary))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(theme: theme, radius: 6, horizontalPadding: 0, verticalPadding: 0,
                                      hoverFill: destructive
                                          ? theme.danger.opacity(0.16)
                                          : theme.accent.opacity(0.18)))
    }

    // MARK: - Actions (shared with episode/library context menus)

    private func playOffline() {
        DownloadActions.playOffline(app: app, item: item)
    }

    private func download(variant: DownloadVariant) async {
        await DownloadActions.download(app: app, item: item, variant: variant)
    }

    private func remove() async {
        await DownloadActions.remove(app: app, ratingKey: item.ratingKey)
    }
}

/// The download actions shared by every surface that offers them (Phase 6
/// Step 13): the actions-row control, episode context menus, and library
/// menus all go through here so the multi-part loop, toast wording, and
/// newest-record pick stay identical.
@MainActor
enum DownloadActions {
    /// The most recent playable record for the key (the coordinator's feed
    /// is `updated_at` DESC, so the first match is newest).
    static func playOffline(app: AppState, item: PlexMetadata) {
        guard let record = app.downloads.records.first(where: {
            $0.ratingKey == item.ratingKey && $0.isPlayable
        }) else { return }
        app.playDownloaded(record: record)
    }

    /// Enqueues every part of the item's first media (one row per part;
    /// offline playback plays parts in order — a documented limitation).
    static func download(app: AppState, item: PlexMetadata, variant: DownloadVariant) async {
        let media = item.media?.first
        let partCount = max(1, media?.parts?.count ?? 1)
        do {
            for partIndex in 0..<partCount {
                _ = try await app.downloads.enqueue(item: item, variant: variant,
                                                    mediaIndex: 0, partIndex: partIndex)
            }
            app.showToast(
                variant == .compatible
                    ? "Compatible download queued — the server will transcode it."
                    : "Download queued.",
                style: .success)
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }

    static func remove(app: AppState, ratingKey: String) async {
        do {
            try await app.downloads.removeDownloaded(ratingKey: ratingKey)
            app.showToast("Download removed.", style: .success)
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }
}
