import Foundation

/// Pure event → transition reduction for download rows (Phase 6 PLAN Step 2).
///
/// The engine owns side effects (files, tasks, store writes); this type only
/// answers "what state does this event produce, and what must happen to the
/// row/files". Invalid events return `nil` — the engine surfaces
/// `DownloadError.invalidTransition`.
///
/// Retry backoff: transient failures schedule `now + backoff(attempts)`;
/// terminal failures (auth/restricted/remoteRemoved/sizeMismatch/
/// permissionDenied) clear the `.part` and never auto-retry. Manual retry is
/// always immediate.
public enum DownloadEvent: Sendable, Equatable {
    /// The scheduler picked a queued record up.
    case start
    case pauseRequested
    case resumeRequested
    case cancelRequested
    case retryRequested
    case deleteRequested
    case completed(byteCount: Int64)
    case failed(kind: DownloadFailureKind)
    /// Quit/sleep: normalize in-flight transfers to paused (the `.part`
    /// survives; the next launch resumes from its length).
    case appDeactivated
    /// Launch/crash recovery: a row still marked `downloading` becomes
    /// queued (the engine checks the `.part` and may pause instead).
    case reactivated
}

/// The outcome of one state-machine step.
public struct StateTransition: Sendable, Equatable {
    /// The row's next status.
    public var status: DownloadStatus
    /// The row leaves the store (cancel/delete).
    public var deletesRow: Bool
    /// The engine must remove files: the `.part` for interrupted rows, the
    /// final file + artwork for deleted completed rows.
    public var removesFiles: Bool
    /// Automatic retry epoch (seconds) for transient failures; nil = no
    /// scheduled retry (or an immediate manual retry/resume).
    public var nextAttemptAt: Int?

    public init(status: DownloadStatus, deletesRow: Bool = false,
                removesFiles: Bool = false, nextAttemptAt: Int? = nil) {
        self.status = status
        self.deletesRow = deletesRow
        self.removesFiles = removesFiles
        self.nextAttemptAt = nextAttemptAt
    }
}

public enum DownloadStateMachine {
    /// Transient-failure backoff: 60 s doubling per attempt, capped at 1 h.
    /// `attempt` is the record's attempt count *after* this failure.
    public static func backoffSeconds(attempt: Int) -> Int {
        let exponent = min(max(attempt, 1) - 1, 6) // 60 << 6 = 3840 → capped
        return min(3_600, 60 << exponent)
    }

    /// The transition for `event` on a row in `status`. `now`/`attempts`
    /// only matter for scheduling transient-failure retries.
    public static func transition(status: DownloadStatus, event: DownloadEvent,
                                  now: Int, attempts: Int) -> StateTransition? {
        switch status {
        case .queued:
            switch event {
            case .start:
                return StateTransition(status: .downloading)
            case .pauseRequested:
                return StateTransition(status: .paused)
            case .cancelRequested, .deleteRequested:
                return StateTransition(status: .queued, deletesRow: true, removesFiles: true)
            default:
                return nil
            }

        case .downloading:
            switch event {
            case .pauseRequested:
                return StateTransition(status: .paused) // keeps the `.part`
            case .cancelRequested, .deleteRequested:
                return StateTransition(status: .downloading, deletesRow: true, removesFiles: true)
            case .completed:
                return StateTransition(status: .completed) // byteCount handled by engine
            case .failed(let kind):
                if kind.isTransient {
                    let attempt = attempts + 1
                    return StateTransition(status: .failed,
                                           nextAttemptAt: now + backoffSeconds(attempt: attempt))
                }
                return StateTransition(status: .failed, removesFiles: true)
            case .appDeactivated:
                return StateTransition(status: .paused) // keeps the `.part`
            case .reactivated:
                return StateTransition(status: .queued)
            default:
                return nil
            }

        case .paused:
            switch event {
            case .resumeRequested, .retryRequested:
                return StateTransition(status: .queued, nextAttemptAt: nil) // immediate
            case .cancelRequested, .deleteRequested:
                return StateTransition(status: .paused, deletesRow: true, removesFiles: true)
            default:
                return nil
            }

        case .failed:
            switch event {
            case .retryRequested:
                return StateTransition(status: .queued, nextAttemptAt: nil) // manual retry: now
            case .cancelRequested, .deleteRequested:
                return StateTransition(status: .failed, deletesRow: true, removesFiles: true)
            default:
                return nil
            }

        case .completed:
            switch event {
            case .deleteRequested:
                return StateTransition(status: .completed, deletesRow: true, removesFiles: true)
            default:
                return nil
            }
        }
    }
}
