import AppKit
import Foundation
import SyncKit

/// Application delegate (Phase 4 Wave B Step 9): owns the quit-time bounded
/// sync flush and the sleep/wake/activation lifecycle hooks.
///
/// `applicationShouldTerminate` prepares termination; when there is no live
/// playback session or outbox work it terminates immediately, otherwise it
/// starts a bounded flush (`terminationFlushTimeout`) and replies once done.
/// Sleep/wake notifications are posted on `NSWorkspace.shared.notificationCenter`
/// (not `NotificationCenter.default`); app activation is on the default center.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var app: AppState?

    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []
    private var terminationInFlight = false

    /// Wires the delegate to the app session (called from the window's
    /// `onAppear`; idempotent).
    func attach(app: AppState) {
        self.app = app
        // Deterministic updater start: `attach` runs from the window's
        // onAppear, which is after `applicationDidFinishLaunching` (where
        // `app` is still nil). `start()` is idempotent, so calling it here and
        // in didFinishLaunching is safe and removes the ordering race.
        app.updater.start()
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Sparkle updater: start the schedule exactly once, at launch.
        app?.updater.start()
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.app?.handleSleep() }
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.app?.handleWake() }
        })
        defaultObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.app?.handleActivation() }
        })
    }

    func applicationWillTerminate(_ notification: Notification) {
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        for token in defaultObservers {
            NotificationCenter.default.removeObserver(token)
        }
        defaultObservers.removeAll()
    }

    // MARK: - Quit

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app else { return .terminateNow }
        if terminationInFlight { return .terminateLater }
        // Fast path: nothing playing, no download rows to normalise, and no
        // live outbox rows to flush.
        if !app.playback.active && !app.downloads.hasActiveWork && !app.sync.hasLiveWorkForTermination {
            return .terminateNow
        }
        terminationInFlight = true
        Task { @MainActor [weak self] in
            guard let self else {
                // Never leave AppKit waiting on a reply after the delegate
                // vanished (m17).
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            // Stop playback first so its final `stopped` timeline row lands,
            // then normalise in-flight downloads (cancel tasks, `downloading`
            // → `paused`; the `.part` offsets survive to the next launch),
            // then persist any remaining active sessions and bounded-flush.
            await app.playback.prepareForQuit()
            await app.downloads.prepareForTermination()
            let hasWork = await app.sync.prepareForTermination()
            if hasWork {
                let flushed = await app.sync.flushForTermination(
                    timeout: SyncTiming.default.terminationFlushTimeout)
                Log.note("sync: termination flush \(flushed ? "complete" : "bounded timeout")")
            } else {
                Log.note("sync: termination flush skipped — no live work")
            }
            self.terminationInFlight = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
