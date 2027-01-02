import AetherEngine
import AppKit
import Combine
import Foundation

// Phase 0b playback harness. This is a diagnostic tool, not shipping app code.
// Usage: PlaybackProbe [ratingKey] [--seconds N] [--log /path/to/log] [--start positionSeconds]
//        [--server machineIdentifier-or-name] [--file path] [--pip-start seconds] [--pip-stop willStart|didStart|deferred|active+seconds]
//
// PiP discriminator (Step 15 pip-stop fix, 2026-12-26): with `--pip-stop <mode>` the probe
// creates a `PictureInPictureSession` on the engine, calls `start()` at `--pip-start` seconds
// after the load returns, and issues `stop()` per mode:
//   willStart  — immediately when the `willStart` event arrives (the gate's timing)
//   didStart   — immediately when `didStart` arrives
//   deferred   — requested at `willStart`, issued when `didStart` arrives (the app fix)
//   active+N   — N seconds after `didStart` (steady-state stop)
// Every PiP event and `isActive` change is timestamped in the log.
//
// `--pip-restore <mode>` installs a `PictureInPictureSession.onRestoreUserInterface`
// handler (restore-completion bisect, Step 15 second blocker):
//   nil           — no handler (engine calls completion(true) directly)
//   sync          — handler calls completion(true) immediately
//   sync-app      — handler runs the app's restore work, then completion(true) synchronously
//   task-noop     — app wrapper shape: Task { @MainActor in noop; completion(true) }
//   task-activate — Task wrapper + NSApp.activate(ignoringOtherApps: true)
//   task-window   — Task wrapper + window.makeKeyAndOrderFront(nil)
//   task-app      — Task wrapper + AppState's onRestoreFromPiP body
//                    (window makeKeyAndOrderFront + NSApp.activate(ignoringOtherApps: true))

struct ProbeOptions {
    var ratingKey: String = "20082"
    var seconds: Double = 20
    var logPath: String = NSTemporaryDirectory() + "amberclad-playbackprobe.log"
    var startPosition: Double = 0
    var localFile: String?
    var serverSelector: String?
    var pipStart: Double = 3
    var pipStopMode: String?
    var pipRestoreMode: String = "nil"
    /// Mirror PlaybackHost's engine opt-ins (ownsVideoNowPlayingSession/Commands,
    /// ownsSoftwareNowPlaying) and the coordinator's `setNowPlayingInfo`.
    var appEngine = false
    /// Mirror the app's stage host: player view inside a layer-backed,
    /// masksToBounds, rounded hero container (PlayerStageContainerView).
    var appStage = false
    /// Reproduce the backgrounded/inactive state before the deferred stop by
    /// activating the specified bundle identifier (if running).
    var backgroundAppBundleID: String?

    static func parse(_ args: [String]) -> ProbeOptions {
        var options = ProbeOptions()
        var index = 0
        let raw = Array(args.dropFirst())
        while index < raw.count {
            let arg = raw[index]
            switch arg {
            case "--seconds":
                if index + 1 < raw.count, let value = Double(raw[index + 1]) { options.seconds = value; index += 1 }
            case "--log":
                if index + 1 < raw.count { options.logPath = raw[index + 1]; index += 1 }
            case "--start":
                if index + 1 < raw.count, let value = Double(raw[index + 1]) { options.startPosition = value; index += 1 }
            case "--file":
                if index + 1 < raw.count { options.localFile = raw[index + 1]; index += 1 }
            case "--server":
                if index + 1 < raw.count { options.serverSelector = raw[index + 1]; index += 1 }
            case "--pip-start":
                if index + 1 < raw.count, let value = Double(raw[index + 1]) { options.pipStart = value; index += 1 }
            case "--pip-stop":
                if index + 1 < raw.count { options.pipStopMode = raw[index + 1]; index += 1 }
            case "--pip-restore":
                if index + 1 < raw.count { options.pipRestoreMode = raw[index + 1]; index += 1 }
            case "--app-engine":
                options.appEngine = true
            case "--app-stage":
                options.appStage = true
            case "--background-app":
                if index + 1 < raw.count { options.backgroundAppBundleID = raw[index + 1]; index += 1 }
            default:
                if !arg.hasPrefix("--"), options.ratingKey == "20082" { options.ratingKey = arg }
            }
            index += 1
        }
        return options
    }
}

final class ProbeLog {
    private let handle: FileHandle?
    private let formatter: ISO8601DateFormatter

    init(path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        formatter = ISO8601DateFormatter()
    }

    func write(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
        handle?.write(Data(line.utf8))
        try? handle?.synchronize()
    }

    deinit { try? handle?.close() }
}

struct ProbeStateFile: Decodable {
    let clientIdentifier: String
    let authToken: String
}

struct ResourcesResponseItem: Decodable {
    let clientIdentifier: String
    let machineIdentifier: String?
    let name: String
    let accessToken: String?
    let provides: String
    let connections: [Connection]
    struct Connection: Decodable {
        let address: String
        let protocolField: String
        let uri: String
        let local: Bool
        enum CodingKeys: String, CodingKey { case address, uri, local, protocolField = "protocol" }
    }
}

/// Pure server-selection policy: an explicit selector must identify exactly
/// one token-bearing server; without one, ambiguity is an error rather than an
/// arbitrary first-server choice.
func selectPlaybackServer(resources: [ResourcesResponseItem], selector: String?) throws -> ResourcesResponseItem {
    let candidates = resources.filter {
        $0.provides.split(separator: ",").map(String.init).contains("server")
            && $0.accessToken?.isEmpty == false
    }
    if let selector {
        let matches = candidates.filter {
            $0.machineIdentifier == selector || $0.name == selector || $0.clientIdentifier == selector
        }
        guard matches.count == 1 else {
            throw NSError(domain: "PlaybackProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Server selector did not match exactly one resource"])
        }
        return matches[0]
    }
    guard candidates.count == 1 else {
        throw NSError(domain: "PlaybackProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Multiple server resources found; pass --server to choose one"])
    }
    return candidates[0]
}

@MainActor
final class ProbeModel {
    let options: ProbeOptions
    let log: ProbeLog
    let engine: AetherEngine?
    private var cancellables = Set<AnyCancellable>()
    private var started = false
    private var lastState = "init"
    private var lastFormat = "?"
    private var lastRoute = "?"
    private var lastAudio = "?"
    private var lastPhase = "?"
    private var lastFirstFrame = false

    // PiP discriminator state (see header).
    private var pipSession: PictureInPictureSession?
    private var pipStarted = false
    private var pipStopRequestedAtWillStart = false
    private let pipEventClock = Date()
    private func pipElapsed() -> String { String(format: "%.3f", Date().timeIntervalSince(pipEventClock)) }

    init() {
        options = ProbeOptions.parse(CommandLine.arguments)
        log = ProbeLog(path: options.logPath)
        do {
            engine = try AetherEngine()
        } catch {
            engine = nil
            log.write("ENGINE INIT FAILED: \(error)")
        }
        log.write("PlaybackProbe starting ratingKey=\(options.ratingKey) seconds=\(options.seconds) start=\(options.startPosition) pipStop=\(options.pipStopMode ?? "none") pipStart=\(options.pipStart) pipRestore=\(options.pipRestoreMode) appEngine=\(options.appEngine) appStage=\(options.appStage)")
        if options.appEngine, let engine {
            engine.ownsVideoNowPlayingSession = true
            engine.ownsVideoNowPlayingCommands = true
            engine.ownsSoftwareNowPlaying = true
            log.write("app-engine: ownsVideoNowPlayingSession/Commands + ownsSoftwareNowPlaying set (PlaybackHost:85-88)")
        }
        subscribe()
        if let engine, options.pipStopMode != nil {
            let session = PictureInPictureSession(engine: engine)
            pipSession = session
            subscribePiP(session)
            installPiPRestoreHandler(session)
        }
    }

    /// The probe window (set by the app delegate) for the restore-work arms.
    weak var probeWindow: NSWindow?

    /// `--pip-restore` bisect: install `PictureInPictureSession.onRestoreUserInterface`
    /// in one of the shapes the app uses (see header).
    private func installPiPRestoreHandler(_ pip: PictureInPictureSession) {
        let mode = options.pipRestoreMode
        log.write("pip.restore handler mode=\(mode)")
        switch mode {
        case "nil":
            pip.onRestoreUserInterface = nil
        case "sync":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (sync) -> completion(true)")
                completion(true)
            }
        case "sync-app":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (sync-app) -> restore work, then completion(true) synchronous")
                self?.runRestoreWork(stage: "sync-app")
                completion(true)
            }
        case "task-noop":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (task-noop) -> Task deferred (app wrapper shape)")
                Task { @MainActor [weak self] in
                    self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore task running (noop) -> completion(true)")
                    completion(true)
                }
            }
        case "task-activate":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (task-activate) -> Task deferred")
                Task { @MainActor [weak self] in
                    self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore task running (activate) -> NSApp.activate + completion(true)")
                    NSApp.activate(ignoringOtherApps: true)
                    completion(true)
                }
            }
        case "task-window":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (task-window) -> Task deferred")
                Task { @MainActor [weak self] in
                    self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore task running (window) -> makeKeyAndOrderFront + completion(true)")
                    self?.orderProbeWindow(stage: "task-window")
                    completion(true)
                }
            }
        case "task-app":
            pip.onRestoreUserInterface = { [weak self] completion in
                self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore handler invoked (task-app) -> Task deferred (app wrapper shape)")
                Task { @MainActor [weak self] in
                    self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") restore task running (app restore work) -> completion(true)")
                    self?.runRestoreWork(stage: "task-app")
                    completion(true)
                }
            }
        default:
            log.write("pip.restore unknown mode=\(mode) — leaving handler nil")
            pip.onRestoreUserInterface = nil
        }
    }

    /// Replicates AppState's `playback.onRestoreFromPiP` body (AppState.swift:531–539):
    /// `restorePlayer()` is a presentation no-op in the probe (no route stack; the
    /// player is already inline), then the first visible/miniaturized app window is
    /// keyed/ordered front and the app is activated.
    private func runRestoreWork(stage: String) {
        log.write("pip t=+\(pipElapsed()) restore work [\(stage)]: restorePlayer-equivalent = no-op (inline, no route stack)")
        orderProbeWindow(stage: stage)
        log.write("pip t=+\(pipElapsed()) restore work [\(stage)]: NSApp.activate(ignoringOtherApps: true)")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func orderProbeWindow(stage: String) {
        if let window = NSApp.windows.first(where: { $0.isVisible || $0.isMiniaturized }) {
            log.write("pip t=+\(pipElapsed()) restore work [\(stage)]: window.makeKeyAndOrderFront \"\(window.title)\" miniaturized=\(window.isMiniaturized)")
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            log.write("pip t=+\(pipElapsed()) restore work [\(stage)]: no visible app window")
        }
    }

    private func subscribePiP(_ pip: PictureInPictureSession) {
        pip.$isActive.sink { [weak self] active in
            Task { @MainActor in self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") isActive=\(active)") }
        }.store(in: &cancellables)
        pip.$isPossible.sink { [weak self] possible in
            Task { @MainActor in self?.log.write("pip t=+\(self?.pipElapsed() ?? "?") isPossible=\(possible)") }
        }.store(in: &cancellables)
        pip.events.sink { [weak self] event in
            Task { @MainActor in self?.handlePiPEvent(event) }
        }.store(in: &cancellables)
    }

    private func handlePiPEvent(_ event: PictureInPictureSession.Event) {
        let mode = options.pipStopMode ?? "none"
        switch event {
        case .willStart:
            log.write("pip t=+\(pipElapsed()) event willStart (mode=\(mode))")
            if mode == "willStart" {
                log.write("pip t=+\(pipElapsed()) issuing stop() immediately at willStart")
                pipSession?.stop()
            } else if mode == "deferred" {
                pipStopRequestedAtWillStart = true
                log.write("pip t=+\(pipElapsed()) stop deferred until didStart")
            }
        case .didStart:
            log.write("pip t=+\(pipElapsed()) event didStart (mode=\(mode))")
            switch mode {
            case "didStart":
                log.write("pip t=+\(pipElapsed()) issuing stop() immediately at didStart")
                pipSession?.stop()
            case "deferred" where pipStopRequestedAtWillStart:
                pipStopRequestedAtWillStart = false
                if let bundleID = options.backgroundAppBundleID {
                    log.write("pip t=+\(pipElapsed()) backgrounding the probe before deferred stop() (activate \(bundleID))")
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
                        let ok = other?.activate(options: []) ?? false
                        self.log.write("pip t=+\(self.pipElapsed()) activate \(bundleID)=\(ok) NSApp.isActive=\(NSApp.isActive)")
                        try? await Task.sleep(for: .milliseconds(500))
                        self.log.write("pip t=+\(self.pipElapsed()) before stop(): NSApp.isActive=\(NSApp.isActive) keyWindow=\(NSApp.keyWindow?.title ?? "nil")")
                        self.pipSession?.stop()
                    }
                } else {
                    log.write("pip t=+\(pipElapsed()) issuing deferred stop() at didStart")
                    pipSession?.stop()
                }
            default:
                if mode.hasPrefix("active+"), let delay = Double(mode.dropFirst("active+".count)) {
                    log.write("pip t=+\(pipElapsed()) scheduling stop() +\(delay)s after didStart")
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(delay))
                        guard let self else { return }
                        self.log.write("pip t=+\(self.pipElapsed()) issuing stop() \(delay)s after didStart")
                        self.pipSession?.stop()
                    }
                }
            }
        case .failedToStart(let message):
            log.write("pip t=+\(pipElapsed()) event failedToStart message=\(message)")
        case .willStop:
            log.write("pip t=+\(pipElapsed()) event willStop")
        case .didStop:
            log.write("pip t=+\(pipElapsed()) event didStop")
        case .replacementStarted:
            log.write("pip t=+\(pipElapsed()) event replacementStarted")
        case .replaced(let route):
            log.write("pip t=+\(pipElapsed()) event replaced route=\(route)")
        case .replacementFailed:
            log.write("pip t=+\(pipElapsed()) event replacementFailed")
        }
    }

    private func subscribe() {
        guard let engine else { return }

        engine.$state.sink { [weak self] value in
            Task { @MainActor in
                self?.lastState = String(describing: value)
                self?.log.write("state=\(String(describing: value))")
            }
        }.store(in: &cancellables)

        engine.$playbackPhase.sink { [weak self] value in
            Task { @MainActor in
                self?.lastPhase = String(describing: value)
                self?.log.write("phase=\(String(describing: value))")
            }
        }.store(in: &cancellables)

        engine.$videoFormat.sink { [weak self] value in
            Task { @MainActor in
                self?.lastFormat = String(describing: value)
                self?.log.write("videoFormat=\(String(describing: value))")
            }
        }.store(in: &cancellables)

        engine.$videoRoute.sink { [weak self] value in
            Task { @MainActor in
                self?.lastRoute = String(describing: value)
                self?.log.write("videoRoute=\(String(describing: value))")
            }
        }.store(in: &cancellables)

        engine.$audioDelivery.sink { [weak self] value in
            Task { @MainActor in
                self?.lastAudio = String(describing: value)
                self?.log.write("audioDelivery=\(String(describing: value))")
            }
        }.store(in: &cancellables)

        engine.$hasFirstFrameReadyForDisplay.sink { [weak self] value in
            Task { @MainActor in
                self?.lastFirstFrame = value
                self?.log.write("hasFirstFrameReadyForDisplay=\(value)")
            }
        }.store(in: &cancellables)

        engine.$errorInfo.sink { [weak self] value in
            guard let value else { return }
            Task { @MainActor in self?.log.write("errorInfo=\(value)") }
        }.store(in: &cancellables)

        engine.$duration.sink { [weak self] value in
            Task { @MainActor in self?.log.write("duration=\(value)") }
        }.store(in: &cancellables)
    }

    private func fetchContext() async throws -> (url: URL, headers: [String: String], title: String) {
        if let localFile = options.localFile {
            let expanded = (localFile as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw NSError(domain: "PlaybackProbe", code: 5, userInfo: [NSLocalizedDescriptionKey: "Local file not found: \(url.path)"])
            }
            log.write("Local-file mode: \(url.path)")
            return (url, [:], url.deletingPathExtension().lastPathComponent)
        }
        let stateURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/amberclad-probe/state.json")
        let state = try JSONDecoder().decode(ProbeStateFile.self, from: Data(contentsOf: stateURL))
        var identity = [
            "X-Plex-Client-Identifier": state.clientIdentifier,
            "X-Plex-Product": "Amberclad",
            "X-Plex-Version": "0.1.0-phase0",
            "X-Plex-Platform": "macOS",
            "X-Plex-Platform-Version": "27.3",
            "X-Plex-Device": "Mac",
            "X-Plex-Device-Name": "MacBook Pro",
        ]
        identity["Accept"] = "application/json"

        var resourceHeaders = identity
        resourceHeaders["X-Plex-Token"] = state.authToken
        var resourceRequest = URLRequest(url: URL(string: "https://clients.plex.tv/api/v2/resources?includeHttps=1&includeRelay=1&includeIPv6=1")!)
        resourceRequest.timeoutInterval = 25
        resourceHeaders.forEach { resourceRequest.setValue($1, forHTTPHeaderField: $0) }
        let (resourceData, _) = try await URLSession.shared.data(for: resourceRequest)
        let resources = try JSONDecoder().decode([ResourcesResponseItem].self, from: resourceData)
        let server = try selectPlaybackServer(resources: resources,
                                              selector: options.serverSelector)
        guard let serverToken = server.accessToken, !serverToken.isEmpty else {
            throw NSError(domain: "PlaybackProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "No server resource/token found"])
        }
        guard let connection = server.connections.first(where: { $0.local && $0.protocolField.lowercased() == "https" && $0.address == "test-server.invalid" }) ?? server.connections.first(where: { $0.local && $0.protocolField.lowercased() == "https" }),
              let base = URL(string: connection.uri) else {
            throw NSError(domain: "PlaybackProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "No local HTTPS plex.direct connection"])
        }

        var serverHeaders = identity
        serverHeaders["X-Plex-Token"] = serverToken
        var metadataRequest = URLRequest(url: base.appendingPathComponent("library/metadata/\(options.ratingKey)"))
        metadataRequest.timeoutInterval = 25
        serverHeaders.forEach { metadataRequest.setValue($1, forHTTPHeaderField: $0) }
        let (metadataData, _) = try await URLSession.shared.data(for: metadataRequest)
        guard let root = try JSONSerialization.jsonObject(with: metadataData) as? [String: Any],
              let container = root["MediaContainer"] as? [String: Any],
              let metadata = (container["Metadata"] as? [[String: Any]])?.first,
              let media = (metadata["Media"] as? [[String: Any]])?.first,
              let part = (media["Part"] as? [[String: Any]])?.first,
              let partKey = part["key"] as? String else {
            throw NSError(domain: "PlaybackProbe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Metadata missing Media/Part/key"])
        }
        let title = (metadata["title"] as? String) ?? "?"
        log.write("Resolved item title=\(title) container=\(media["container"] ?? "?") videoCodec=\(media["videoCodec"] ?? "?") profile=\(media["videoProfile"] ?? "?") resolution=\(media["videoResolution"] ?? "?") audioCodec=\(media["audioCodec"] ?? "?") partBytes=\(part["size"] ?? "?")")
        guard let partURL = URL(string: partKey, relativeTo: base)?.absoluteURL else {
            throw NSError(domain: "PlaybackProbe", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not build part URL"])
        }
        var sourceHeaders = identity
        sourceHeaders["X-Plex-Token"] = serverToken
        sourceHeaders["Accept"] = "*/*"
        log.write("Source URL host=\(partURL.host ?? "?") path=\(partURL.path) (token passed via headers, not logged)")
        return (partURL, sourceHeaders, title)
    }

    func start() async {
        guard !started else { return }
        started = true
        guard let engine else { return }
        engine.nativeAudioSessionActivationEnabled = true
        do {
            let context = try await fetchContext()
            log.write("Calling AetherEngine.load(startPosition=\(options.startPosition), httpHeaders keys=\(context.headers.keys.sorted()))")
            let loadOptions = LoadOptions(httpHeaders: context.headers)
            try await engine.load(url: context.url, startPosition: options.startPosition, options: loadOptions)
            log.write("AetherEngine.load returned")
            if options.appEngine {
                engine.setNowPlayingInfo([
                    "title": "PlaybackProbe Clip",
                    "artist": "PlaybackProbe",
                    "playbackRate": 1,
                    "duration": 30
                ])
                log.write("app-engine: setNowPlayingInfo applied (coordinator:259 shape)")
            }
        } catch {
            log.write("LOAD FAILED: \(error)")
            log.write("LOAD FAILED detail: \(String(reflecting: error))")
        }

        // Periodic telemetry and bounded run time. A 0.25 s step lets the PiP
        // start land on time; the tick line keeps its 2 s cadence.
        let start = Date()
        var lastTick = -10.0
        while Date().timeIntervalSince(start) < options.seconds {
            try? await Task.sleep(for: .milliseconds(250))
            let elapsed = Date().timeIntervalSince(start)
            if let pip = pipSession, !pipStarted, elapsed >= options.pipStart {
                pipStarted = true
                log.write("pip t=+\(pipElapsed()) start() at t=\(String(format: "%.2f", elapsed)) possible=\(pip.isPossible) route=\(lastRoute) state=\(lastState) firstFrame=\(lastFirstFrame)")
                pip.start()
            }
            if elapsed - lastTick >= 2 {
                lastTick = elapsed
                let time = engine.clock.currentTime
                log.write("tick t=\(String(format: "%.1f", elapsed)) playhead=\(String(format: "%.2f", time)) state=\(lastState) phase=\(lastPhase) format=\(lastFormat) route=\(lastRoute) audio=\(lastAudio) firstFrame=\(lastFirstFrame)")
            }
        }
        if let pip = pipSession {
            log.write("pip t=+\(pipElapsed()) FINAL isActive=\(pip.isActive) events-end")
        }
        log.write("FINISHED run: state=\(lastState) format=\(lastFormat) route=\(lastRoute) audio=\(lastAudio) firstFrame=\(lastFirstFrame)")
        engine.stop()
        try? await Task.sleep(for: .milliseconds(500))
        NSApp.terminate(nil)
    }
}

@MainActor
final class ProbeAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var model: ProbeModel?
    private var playerView: AetherPlayerView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = ProbeModel()
        self.model = model
        guard let engine = model.engine else {
            model.log.write("No engine; exiting")
            NSApp.terminate(nil)
            return
        }

        let frame = NSRect(x: 0, y: 0, width: 960, height: 620)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Amberclad PlaybackProbe — ratingKey \(model.options.ratingKey)"
        let container = NSView(frame: frame)
        container.autoresizingMask = [.width, .height]

        let playerView = AetherPlayerView(frame: NSRect(x: 0, y: 40, width: 960, height: 580))
        playerView.autoresizingMask = [.width, .height]
        if model.options.appStage {
            // Mirror PlayerStageContainerView's hero container: layer-backed,
            // masksToBounds, rounded corners, black backdrop (PlayerStageHost.swift:86-95).
            let hero = NSView(frame: NSRect(x: 0, y: 40, width: 960, height: 580))
            hero.wantsLayer = true
            if let layer = hero.layer {
                layer.backgroundColor = NSColor.black.cgColor
                layer.masksToBounds = true
                layer.cornerRadius = 12
                layer.cornerCurve = .continuous
                layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                       .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            }
            playerView.frame = hero.bounds
            hero.addSubview(playerView)
            container.addSubview(hero)
        } else {
            container.addSubview(playerView)
        }
        let label = NSTextField(labelWithString: "Phase 0b playback probe · log: \(model.options.logPath)")
        label.frame = NSRect(x: 12, y: 10, width: 936, height: 20)
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.autoresizingMask = [.width, .maxYMargin]
        container.addSubview(label)

        engine.nativeAudioSessionActivationEnabled = true
        engine.bind(view: playerView)
        window.contentView = container
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.window = window
        self.playerView = playerView
        model.probeWindow = window
        Task { await model.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct PlaybackProbeMain {
    @MainActor
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        let app = NSApplication.shared
        let delegate = ProbeAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
