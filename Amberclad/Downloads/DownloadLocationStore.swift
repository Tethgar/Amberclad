import AppKit
import Foundation
import DownloadsKit

/// Security-scoped bookmark persistence for the downloads root (Phase 6
/// PLAN §7 Step 6).
///
/// Two roots exist: the app container default (`Application Support/
/// Amberclad/Downloads`, no entitlement needed) and a user-chosen folder
/// (sandboxed apps reach it only through a security-scoped bookmark). The
/// bookmark lives in UserDefaults under `amberclad.downloads.location`;
/// resolution starts scoped access once per process (the app holds the root
/// for its lifetime, so access is never stopped).
///
/// The class is **not** `@MainActor`: the download engine's `rootProvider`
/// is a synchronous `@Sendable` closure invoked from the engine actor, so
/// `resolveRoot` must be callable off-main. Only `pickFolder()` (NSOpenPanel)
/// requires the main thread.
///
/// `@unchecked Sendable`: `UserDefaults` is thread-safe per Apple's
/// documentation, and `startedURLs` is guarded by `startedLock` (the lock is
/// only ever taken in synchronous contexts).
final class DownloadLocationStore: @unchecked Sendable {
    /// UserDefaults key holding the security-scoped bookmark data.
    static let defaultsKey = "amberclad.downloads.location"

    /// Where downloads live right now (observable by the coordinator/UI).
    enum LocationState: Equatable, Sendable {
        /// The app container default.
        case container
        /// A user-chosen folder (security-scoped bookmark resolved).
        case custom
        /// The bookmark cannot be resolved (moved/deleted folder); the UI
        /// offers Reset.
        case unavailable(String)
    }

    private let defaults: UserDefaults
    /// URLs whose security-scoped access has been started (never stopped:
    /// the root is held for the process lifetime). Guarded because
    /// `resolveRoot` runs off-main from the engine.
    private let startedLock = NSLock()
    private var startedURLs: Set<URL> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Roots

    /// The container default root (created on demand). Mirrors
    /// `StoreLocation.defaultDatabaseURL`'s directory conventions.
    static func containerDefaultRoot() -> URL {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directory = base.appendingPathComponent("Amberclad/Downloads", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// The root for a record's `DownloadRootKind`, with scoped access
    /// started. Returns nil when a custom bookmark cannot be resolved (the
    /// caller surfaces `.unavailable` and the engine falls back to its
    /// container-rooted partial path).
    func resolveRoot(kind: DownloadRootKind) -> URL? {
        switch kind {
        case .container:
            return Self.containerDefaultRoot()
        case .custom:
            guard let bookmark = defaults.data(forKey: Self.defaultsKey) else {
                return Self.containerDefaultRoot()
            }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark,
                                     options: .withSecurityScope,
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                return nil
            }
            if stale {
                // Regenerate the bookmark from the (still valid) URL so the
                // next resolution starts fresh; a failed regeneration keeps
                // the old data (resolution still works for now).
                if let refreshed = try? url.bookmarkData(options: .withSecurityScope,
                                                         includingResourceValuesForKeys: nil,
                                                         relativeTo: nil) {
                    defaults.set(refreshed, forKey: Self.defaultsKey)
                }
            }
            startedLock.lock()
            let alreadyStarted = startedURLs.contains(url)
            if !alreadyStarted { startedURLs.insert(url) }
            startedLock.unlock()
            guard alreadyStarted || url.startAccessingSecurityScopedResource() else {
                return nil
            }
            return url
        }
    }

    /// Current location state for the UI/Settings card.
    var state: LocationState {
        guard defaults.data(forKey: Self.defaultsKey) != nil else { return .container }
        guard resolveRoot(kind: .custom) != nil else {
            return .unavailable("The chosen downloads folder could not be resolved.")
        }
        return .custom
    }

    // MARK: - User actions

    /// NSOpenPanel picker: stores a security-scoped bookmark for the chosen
    /// folder and returns its URL (nil when cancelled or the bookmark could
    /// not be created). Main-thread only (NSOpenPanel).
    @MainActor
    func pickFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where Amberclad stores downloaded media."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard let bookmark = try? url.bookmarkData(options: .withSecurityScope,
                                                   includingResourceValuesForKeys: nil,
                                                   relativeTo: nil) else {
            return nil
        }
        defaults.set(bookmark, forKey: Self.defaultsKey)
        _ = url.startAccessingSecurityScopedResource()
        startedLock.lock()
        startedURLs.insert(url)
        startedLock.unlock()
        return url
    }

    /// Clears the custom bookmark — downloads fall back to the container.
    func reset() {
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// True when a custom folder bookmark is stored (Settings shows "Change…"
    /// / "Reset" accordingly).
    var hasCustomBookmark: Bool {
        defaults.data(forKey: Self.defaultsKey) != nil
    }
}
