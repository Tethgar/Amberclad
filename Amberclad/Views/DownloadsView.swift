import SwiftUI
import PlexKit
import DownloadsKit

/// Downloads page (Phase 6 Step 12, PLAN §6): Active transfers and Completed
/// downloads with a storage summary header, Clear Finished (confirm), the
/// offline banner, availability badges, and per-row actions. The row feed is
/// the coordinator's observable `records`, refreshed on a light poll while
/// the page is visible (the engine has no progress stream yet — `.part` size
/// is the resume truth).
///
/// Compatible rows always say "Compatible (transcoded)" — never original
/// (`DownloadVariant.label` owns the wording).
struct DownloadsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme

    @State private var clearConfirming = false
    @State private var busy = false

    private var activeRecords: [DownloadRecord] {
        app.downloads.records.filter {
            $0.status == .queued || $0.status == .downloading
                || $0.status == .paused || $0.status == .failed
        }
    }

    private var completedRecords: [DownloadRecord] {
        app.downloads.records.filter { $0.status == .completed }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if app.isOffline { offlineBanner }
                if activeRecords.isEmpty && completedRecords.isEmpty {
                    emptyState
                } else {
                    if !activeRecords.isEmpty {
                        sectionHeader("Active", count: activeRecords.count)
                        LazyVStack(spacing: 6) {
                            ForEach(activeRecords) { record in
                                ActiveRow(record: record)
                            }
                        }
                    }
                    if !completedRecords.isEmpty {
                        sectionHeader("Completed", count: completedRecords.count)
                        LazyVStack(spacing: 6) {
                            ForEach(completedRecords) { record in
                                CompletedRow(record: record)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 840, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 44)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task {
            // Light poll while visible: progress + storage stay fresh without
            // an engine-side stream.
            while !Task.isCancelled {
                await app.downloads.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .alert("Clear finished downloads?", isPresented: $clearConfirming) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                Task { await clearFinished() }
            }
        } message: {
            Text("This removes every completed download's file from \(locationText) and its row. Active downloads are not touched. Plex watch state is not changed.")
        }
    }

    // MARK: - Header / banner / empty

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Downloads")
                        .font(.system(size: 26, weight: .heavy))
                        .foregroundStyle(theme.textPrimary)
                    Text("Files saved on this Mac. Downloads play offline; nothing here changes Plex watch state.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button {
                    clearConfirming = true
                } label: {
                    Label("Clear finished", systemImage: "trash")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 9, hoverFill: theme.danger.opacity(0.16)))
                .foregroundStyle(theme.danger)
                .disabled(completedRecords.isEmpty || busy)
            }
            storageRow
        }
    }

    private var storageRow: some View {
        let summary = app.downloads.storageSummary
        return HStack(spacing: 8) {
            Image(systemName: "internaldrive")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textTertiary)
            Text(storageText(summary))
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
    }

    private func storageText(_ summary: DownloadsStorageSummary) -> String {
        var parts: [String] = []
        parts.append("Using \(Format.fileSize(summary.usedBytes) ?? "0 bytes")")
        if let available = summary.availableBytes {
            parts.append("\(Format.fileSize(available) ?? "0 bytes") free in \(locationText)")
        }
        return parts.joined(separator: " · ")
    }

    /// The downloads folder for confirm/banner text: the custom folder's
    /// path when bookmarked, else the app container.
    private var locationText: String {
        guard let root = app.downloads.location.resolveRoot(
            kind: app.downloads.location.hasCustomBookmark ? .custom : .container) else {
            return "the downloads folder"
        }
        return root.path
    }

    private var offlineBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 11.5))
                .foregroundStyle(theme.warning)
            Text("Offline — completed downloads play and browse from this Mac. New downloads need the server.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(theme.warning.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.warning.opacity(0.4), lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(theme.textTertiary)
            Text("No downloads yet")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.textSecondary)
            Text("Use Download on a movie or episode (detail page, library, or the episode menu) to save it here. Compatible downloads ask the server to transcode.")
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(theme.textPrimary)
            Text("\(count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.chip))
            Spacer(minLength: 0)
        }
    }

    // MARK: - Actions

    private func clearFinished() async {
        busy = true
        defer { busy = false }
        do {
            try await app.downloads.clearFinished()
            app.showToast("Finished downloads cleared.", style: .success)
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }

}

// MARK: - Active row

/// One in-flight row: title, variant chip, status line (queued / downloading
/// % / paused / failed + error) and the matching action buttons.
private struct ActiveRow: View {
    let record: DownloadRecord
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var statusLine: String {
        switch record.status {
        case .queued:
            if record.variant == .compatible, let queueStatus = record.queueStatus {
                return "Queued · \(queueStatus)"
            }
            return "Queued"
        case .downloading:
            return "Downloading"
        case .paused: return "Paused"
        case .failed: return "Failed"
        case .completed: return "Completed"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.title ?? record.ratingKey)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    if let code = record.episodeCode, !code.isEmpty {
                        Text(code)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                }
                if let series = record.seriesTitle, !series.isEmpty, series != record.title {
                    Text(series)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text(record.variant.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(theme.chip))
                    Text(statusLine)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(statusColor)
                    if record.status == .downloading, let fraction = app.downloads.progress(for: record)?.fraction {
                        Text("\(Int(fraction * 100))%")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                        ProgressBar(fraction: fraction)
                            .frame(width: 120)
                    } else if record.status == .downloading {
                        Text("Receiving…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                    if let size = Format.fileSize(record.partSize) {
                        Text(size)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
                if record.status == .failed, let error = record.errorMessage {
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)

            rowActions
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(hovering ? theme.hover : theme.chip.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.hairline, lineWidth: 1)
        )
        .onHover { hovering = $0 }
    }

    private var statusColor: Color {
        switch record.status {
        case .failed: return theme.danger
        case .paused: return theme.warning
        default: return theme.textSecondary
        }
    }

    @ViewBuilder
    private var rowActions: some View {
        HStack(spacing: 6) {
            switch record.status {
            case .queued, .downloading:
                Button("Pause") { Task { await pause() } }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                Button("Cancel") { Task { await cancel() } }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                    .foregroundStyle(theme.danger)
            case .paused:
                Button("Resume") { Task { await resume() } }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                Button("Cancel") { Task { await cancel() } }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                    .foregroundStyle(theme.danger)
            case .failed:
                Button("Retry") { Task { await retry() } }
                    .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
            case .completed:
                EmptyView()
            }
        }
        .font(.system(size: 11.5, weight: .semibold))
    }

    private func pause() async {
        await runAction("Pause cancelled." ) { try await app.downloads.pause(id: record.id) }
    }
    private func resume() async {
        await runAction(nil) { try await app.downloads.resume(id: record.id) }
    }
    private func cancel() async {
        await runAction("Download cancelled; partial file removed.") { try await app.downloads.cancel(id: record.id) }
    }
    private func retry() async {
        await runAction(nil) { try await app.downloads.retry(id: record.id) }
    }

    private func runAction(_ success: String?, _ action: () async throws -> Void) async {
        do {
            try await action()
            if let success { app.showToast(success, style: .success) }
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }
}

// MARK: - Completed row

/// One finished download: size, date, availability badge, and Play Offline /
/// Reveal / Verify / Delete. Verify keeps its verdict as row state until the
/// record changes.
private struct CompletedRow: View {
    let record: DownloadRecord
    @Environment(AppState.self) private var app
    @Environment(\.theme) private var theme
    @State private var hovering = false
    @State private var verification: DownloadVerification?
    @State private var verifying = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.title ?? record.ratingKey)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    if let code = record.episodeCode, !code.isEmpty {
                        Text(code)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(theme.accent)
                    }
                }
                if let series = record.seriesTitle, !series.isEmpty, series != record.title {
                    Text(series)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text(record.variant.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(theme.chip))
                    if let size = Format.fileSize(record.byteCount ?? record.partSize) {
                        Text(size)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                    if let completedAt = record.completedAt {
                        Text(Date(timeIntervalSince1970: TimeInterval(completedAt))
                            .formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textTertiary)
                    }
                    availabilityBadge
                }
                if let verification {
                    Text(verificationSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(verification.isVerified ? theme.success : theme.danger)
                }
            }

            Spacer(minLength: 0)

            rowActions
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(hovering ? theme.hover : theme.chip.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.hairline, lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .onChange(of: record.updatedAt) { verification = nil }
    }

    @ViewBuilder
    private var availabilityBadge: some View {
        switch record.availability {
        case .unknown, .ok:
            EmptyView()
        case .restricted:
            chip("Restricted", symbol: "lock.open", color: theme.warning)
        case .sourceChanged:
            chip("Source changed", symbol: "arrow.triangle.2.circlepath", color: theme.warning)
        case .remoteRemoved:
            chip("Removed from server", symbol: "trash", color: theme.danger)
        }
    }

    private func chip(_ text: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 10))
            Text(text).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    private var verificationSummary: String {
        if verification?.fileExists != true { return "File missing — the download is no longer on disk." }
        if verification?.bytesMatch != true { return "Size mismatch — the file changed after download." }
        if verification?.hashMatch != true { return "SHA-256 mismatch — the file is corrupted." }
        return "Verified — file, size and SHA-256 all match."
    }

    @ViewBuilder
    private var rowActions: some View {
        HStack(spacing: 6) {
            if record.isPlayable {
                Button {
                    app.playDownloaded(record: record)
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(HoverButtonStyle(theme: theme, radius: 7))
                .help(record.variant == .compatible
                      ? "Play the transcoded file offline"
                      : "Play the downloaded file offline")
            }
            Button {
                app.downloads.reveal(id: record.id)
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Reveal in Finder")
            Button {
                Task { await verify() }
            } label: {
                Image(systemName: verifying ? "hourglass" : "checkmark.seal")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(verifying)
            .help("Verify size and SHA-256")
            Button {
                Task { await delete() }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete file and row")
            .foregroundStyle(theme.danger.opacity(hovering ? 1 : 0.7))
        }
        .font(.system(size: 11.5, weight: .semibold))
    }

    private func verify() async {
        verifying = true
        defer { verifying = false }
        do {
            verification = try await app.downloads.verify(id: record.id)
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }

    private func delete() async {
        do {
            try await app.downloads.delete(id: record.id)
            verification = nil
        } catch {
            app.showToast(PlexRedactor.redact(error.localizedDescription), style: .error)
        }
    }
}
