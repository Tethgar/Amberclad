import Foundation
import PlaybackKit
import PlexKit
import SyncKit

/// Builds the plain-text Playback Info / Copy Diagnostics report. Contains
/// host + path only (never a query string), never headers, tokens, keys or
/// full URLs with credentials.
/// Inputs for the PRESENTATION block of the diagnostics report. Phase and
/// surface geometry come from the window-level stage; display facts (screen
/// EDR, HDR eligibility, Low Power Mode) come from the app's
/// `DisplayEnvironment` via the coordinator's shared `advisoryInputs`;
/// advisories come from PlaybackKit's pure `PresentationAdvisory` and always
/// include the static screen-recording note (the renderer's `(none)`
/// fallback is defensive only). Contains no tokens or headers.
struct PresentationDiagnostics: Sendable {
    var phase: String
    var surfaceRect: String
    var shadowWeight: Double
    var backdropOpacity: Double
    var edrHeadroom: Double?
    var displayEligible: Bool?
    var lowPowerMode: Bool
    var pipActive: Bool
    var advisories: [String]
    var subtitleTrack: String
    /// Skip availability/decision/undo/Up Next summary (Step 11).
    var skip: String
    /// Dynamic Theater window-edge state (Step 16, P1 optional; default off).
    var dynamicTheater: String
    var presentationEvents: [String]
}

@MainActor
enum PlaybackDiagnostics {
    static func hostPath(_ url: URL?) -> String {
        guard let url else { return "—" }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(url.scheme ?? "?")://\(url.host ?? "?")\(port)\(url.path)"
    }

    static func text(plan: PlaybackPlan?, item: PlexMetadata?, host: PlaybackHost.Snapshot,
                     state: EnginePlaybackState, phase: EnginePhase, format: EngineVideoFormat?,
                     route: EngineVideoRoute, delivery: EngineAudioDelivery, badges: [String],
                     failure: PlaybackFailure?, sync: SyncDiagnostics?, events: [String],
                     usedFallback: Bool, presentation: PresentationDiagnostics) -> String {
        var lines: [String] = []
        lines.append("Amberclad Playback Diagnostics")
        lines.append("generated: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("")
        lines.append("ITEM")
        if let item {
            lines.append("  ratingKey: \(item.ratingKey)")
            lines.append("  title: \(item.title ?? "?")")
            if let type = item.type { lines.append("  type: \(type)") }
            if let line = item.episodeLine { lines.append("  line: \(line)") }
        } else {
            lines.append("  (none)")
        }
        lines.append("")
        lines.append("PLAN")
        if let plan {
            lines.append("  source: \(plan.load.source.kindLabel)")
            lines.append("  endpoint: \(hostPath(plan.load.source.url))")
            lines.append("  headers: \(plan.load.headers.description)")
            lines.append("  startPosition: \(String(format: "%.2f", plan.load.startPosition)) s")
            lines.append("  mediaIndex: \(plan.mediaIndex), partIndex: \(plan.partIndex)")
            lines.append("  container: \(plan.expected.container ?? "?")")
            lines.append("  video: \(plan.expected.videoCodec ?? "?") \(plan.expected.resolutionLabel ?? "?") \(plan.expected.videoProfile ?? "") \(plan.expected.bitDepth.map { "\($0)-bit" } ?? "")")
            lines.append("  dynamicRange(plan): \(plan.expected.dynamicRange.rawValue)")
            lines.append("  dolbyVision: \(plan.expected.dvProfile.label)")
            lines.append("  audio: \(plan.expected.audioCodec ?? "?") \(plan.expected.audioChannels.map { "\($0) ch" } ?? "") \(plan.expected.audioProfile ?? "")")
            lines.append("  labels: source=\(plan.labels.source) conversion=\(plan.labels.conversion ?? "—") audio=\(plan.labels.audio ?? "—") range=\(plan.labels.dynamicRange ?? "—")")
            lines.append("  decision: \(plan.decision?.label ?? "not requested")")
            lines.append("  p7: \(plan.p7?.label ?? "n/a")")
            lines.append("  fallbacks available: \(plan.fallbacks.count)")
            lines.append("  usedFallback: \(usedFallback)")
            for warning in plan.warnings {
                lines.append("  warning: \(warning.message)")
            }
        } else {
            lines.append("  (no plan)")
        }
        lines.append("")
        lines.append("ENGINE TRUTH")
        lines.append("  state: \(state)  phase: \(phase)")
        lines.append("  videoFormat: \(format?.rawValue ?? "not reported")  videoRoute: \(route.rawValue)  audioDelivery: \(delivery.rawValue)")
        lines.append("  firstFrameReady: \(host.firstFrameReady)  awaitingDisplaySwitch: \(host.awaitingDisplaySwitch)")
        lines.append("  startup: \(host.startupProgress.map { String(format: "%.2f", $0) } ?? "—") \(host.startupStage ?? "")")
        lines.append("  seek/buffer: seeking=\(host.isSeeking) buffering=\(host.isBuffering)")
        lines.append("  audioTracks: \(host.audioTrackCount) selected=\(host.activeAudioTrackIndex.map(String.init) ?? "—")  subtitleTracks: \(host.subtitleTrackCount) selected=\(host.activeSubtitleTrackIndex.map(String.init) ?? "—")")
        lines.append("  subtitleCues: \(host.subtitleCueCount)  chapters: \(host.activeChapters.count)  residentRanges: \(host.residentRanges.count)  rebufferProgress: \(host.rebufferProgress.map { String(format: "%.2f", $0) } ?? "—")")
        lines.append("  backend: \(host.backend)  softwareNowPlaying: \(host.hasSoftwareNowPlaying)")
        lines.append("  pictureInPicture: possible=\(host.pipPossible) active=\(host.pipActive)")
        lines.append("  badges: \(badges.isEmpty ? "—" : badges.joined(separator: " | "))")
        lines.append("")
        lines.append("PRESENTATION")
        lines.append("  phase: \(presentation.phase)")
        lines.append("  surface: \(presentation.surfaceRect)  shadow=\(String(format: "%.2f", presentation.shadowWeight))  backdrop=\(String(format: "%.2f", presentation.backdropOpacity))")
        lines.append("  screenEDRHeadroom: \(presentation.edrHeadroom.map { String(format: "%.2f", $0) } ?? "—")  eligibleForHDRPlayback: \(presentation.displayEligible.map(String.init) ?? "unknown")")
        lines.append("  lowPowerMode: \(presentation.lowPowerMode)  pictureInPictureActive: \(presentation.pipActive)")
        lines.append("  subtitleTrack: \(presentation.subtitleTrack)")
        lines.append("  skip: \(presentation.skip)")
        lines.append("  dynamicTheater: \(presentation.dynamicTheater)")
        if presentation.advisories.isEmpty {
            lines.append("  advisories: (none)")
        } else {
            for advisory in presentation.advisories {
                lines.append("  advisory: \(advisory)")
            }
        }
        for event in presentation.presentationEvents {
            lines.append("  event: \(event)")
        }
        if let failure {
            lines.append("")
            lines.append("FAILURE")
            lines.append("  kind: \(failure.kind)")
            lines.append("  message: \(PlexRedactor.redact(failure.message))")
            lines.append("  domain: \(failure.underlyingDomain ?? "—")  code: \(failure.underlyingCode.map(String.init) ?? "—")")
        }
        lines.append("")
        lines.append("SYNC ENGINE")
        if let sync {
            if let storeError = sync.storeError {
                lines.append("  store: unavailable — \(PlexRedactor.redact(storeError))")
            }
            if let status = sync.status {
                lines.append("  pending: \(status.pending)  sending: \(status.sending)  unconfirmed: \(status.unconfirmed)  failed: \(status.failed)  conflict: \(status.conflict)")
                lines.append("  connectivity: \(status.connectivity.rawValue)  remoteMode: \(status.remoteMode.rawValue)  lastConfirmedAt: \(status.lastConfirmedAt.map(String.init) ?? "—")")
                lines.append("  lastRemoteCheckAt: \(status.lastRemoteCheckAt.map(String.init) ?? "—")  lastAck: \(sync.lastAck.map { PlexRedactor.redact($0) } ?? "—")")
                lines.append("  completionHandled: \(sync.completionHandled)  scrobbleSent: \(sync.scrobbleSent)  sessionActive: \(sync.sessionActive)")
                if let error = status.lastError {
                    lines.append("  lastError: \(PlexRedactor.redact(error))")
                }
            } else {
                lines.append("  (no active scope)")
                lines.append("  lastAck: \(sync.lastAck.map { PlexRedactor.redact($0) } ?? "—")  completionHandled: \(sync.completionHandled)  scrobbleSent: \(sync.scrobbleSent)")
            }
        } else {
            lines.append("  (unavailable)")
        }
        lines.append("")
        lines.append("RECENT EVENTS")
        if events.isEmpty {
            lines.append("  (none)")
        } else {
            for event in events.suffix(40) { lines.append("  \(event)") }
        }
        return lines.joined(separator: "\n")
    }
}
