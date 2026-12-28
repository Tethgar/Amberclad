import Foundation
import Observation
import PlexKit
import SyncKit

/// Observable projection of the durable sync engine for the Settings Sync
/// card (Wave C Step 13), the sidebar status badge and Playback Diagnostics.
///
/// Every string is presentation-only: errors are redacted (never URLs,
/// headers or tokens) and counts are always the active scope's snapshot.
@MainActor
@Observable
final class SyncStatusModel {
    private(set) var snapshot: SyncStatusSnapshot?
    /// Redacted store failure when the sync subsystem self-disabled
    /// (`.corrupt` / `.futureSchema`, Q14).
    private(set) var storeError: String?

    init(snapshot: SyncStatusSnapshot? = nil, storeError: String? = nil) {
        self.snapshot = snapshot
        self.storeError = storeError
    }

    func update(snapshot: SyncStatusSnapshot?, storeError: String? = nil) {
        self.snapshot = snapshot
        self.storeError = storeError
    }

    // MARK: - Counts / flags

    var isDisabled: Bool { storeError != nil }
    var pending: Int { snapshot?.pending ?? 0 }
    var sending: Int { snapshot?.sending ?? 0 }
    var unconfirmed: Int { snapshot?.unconfirmed ?? 0 }
    var failed: Int { snapshot?.failed ?? 0 }
    var conflict: Int { snapshot?.conflict ?? 0 }
    var issueCount: Int { failed + conflict }
    var hasIssues: Bool { issueCount > 0 }

    /// Failed/conflict rows surfaced with Retry/Discard in the Sync card.
    var issueRows: [SyncRowSummary] {
        (snapshot?.rows ?? []).filter { $0.status == .failed || $0.status == .conflict }
    }

    // MARK: - Projection

    var connectivity: SyncConnectivity { snapshot?.connectivity ?? .unknown }
    var remoteMode: SyncRemoteMode { snapshot?.remoteMode ?? .paused }
    var lastConfirmedAt: Int? { snapshot?.lastConfirmedAt }

    var lastErrorText: String? {
        guard let error = snapshot?.lastError else { return nil }
        return PlexRedactor.redact(error)
    }

    var storeErrorText: String? {
        storeError.map { PlexRedactor.redact($0) }
    }

    var connectivityLabel: String {
        switch connectivity {
        case .online: return "Online"
        case .offline: return "Offline — retrying with backoff"
        case .needsAuth: return "Sign-in needed"
        case .unknown: return "Checking connection"
        }
    }

    var remoteModeLabel: String {
        switch remoteMode {
        case .polling: return "Polling every 10 s"
        case .push: return "Push hints + polling backstop"
        case .paused: return "Paused"
        }
    }

    var lastConfirmedRelative: String {
        guard let at = lastConfirmedAt, at > 0 else { return "Never" }
        let seconds = max(0, Int(Date().timeIntervalSince1970) - at)
        if seconds < 5 { return "Just now" }
        if seconds < 60 { return "\(seconds)s ago" }
        if seconds < 3600 { return "\(seconds / 60)m ago" }
        return "\(seconds / 3600)h ago"
    }

    /// One-line status shown at the top of the Sync card and diagnostics.
    var statusLine: String {
        if isDisabled { return "Sync disabled" }
        guard snapshot != nil else { return "Not syncing" }
        if hasIssues {
            return "Sync needs attention — \(issueCount) row\(issueCount == 1 ? "" : "s")"
        }
        if pending + sending + unconfirmed > 0 {
            return "Syncing — \(pending + sending + unconfirmed) change\(pending + sending + unconfirmed == 1 ? "" : "s") in flight"
        }
        switch connectivity {
        case .offline: return "Offline — changes saved locally"
        case .needsAuth: return "Sign-in needed to resume sync"
        case .unknown, .online: return "All changes confirmed"
        }
    }

    /// Backwards-compatible alias used by earlier callers.
    var summaryLine: String { statusLine }

    var countSummary: String {
        "Pending \(pending) · Unconfirmed \(unconfirmed) · Failed \(failed) · Conflict \(conflict)"
    }

    // MARK: - Row labels

    static func kindLabel(_ kind: OutboxRow.Kind) -> String {
        switch kind {
        case .timeline: return "Progress"
        case .scrobble: return "Mark watched"
        case .unscrobble: return "Mark unwatched"
        case .refetch: return "Refresh"
        }
    }

    static func statusLabel(_ status: OutboxRow.Status) -> String {
        switch status {
        case .pending: return "pending"
        case .sending: return "sending"
        case .sentUnconfirmed: return "awaiting confirmation"
        case .failed: return "failed"
        case .conflict: return "conflict"
        }
    }
}
