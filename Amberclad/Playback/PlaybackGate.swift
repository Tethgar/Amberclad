#if DEBUG
import AppKit
import Combine
import Foundation
import PlexKit
import PlaybackKit

/// DEBUG-only Step 0 gate: set `AMBERCLAD_PLAYBACK_GATE=1` (or a ratingKey)
/// in the environment to load a Plex original part through the real
/// `PlaybackHost` inside the sandboxed, hardened app, play it for a bounded
/// 12 seconds from position 0 (never past the watched threshold), log the
/// engine facts, stop with final teardown and quit.
///
/// This is a developer smoke trigger, not a shipping feature: it sends no
/// timeline/scrobble reports and is compiled out of Release.
@MainActor
enum PlaybackGate {
    static var requestedRatingKey: String? {
        guard let raw = ProcessInfo.processInfo.environment["AMBERCLAD_PLAYBACK_GATE"],
              !raw.isEmpty, raw != "0" else { return nil }
        return raw == "1" ? "20082" : raw
    }

    private static var running = false

    static func runIfRequested(app: AppState) async {
        guard let ratingKey = requestedRatingKey, !running else { return }
        running = true
        defer { running = false }
        await run(app: app, ratingKey: ratingKey)
    }

    private static func run(app: AppState, ratingKey: String) async {
        Log.note("GATE start ratingKey=\(ratingKey) sandboxed=\(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)")
        guard let server = app.activeServer, let token = server.accessToken, !token.isEmpty else {
            Log.note("GATE FAIL no active server token")
            NSApp.terminate(nil)
            return
        }

        let item: PlexMetadata
        do {
            item = try await app.serverRequest { try await $0.fullItem(ratingKey: ratingKey) }
        } catch {
            Log.note("GATE FAIL metadata fetch — \(error.localizedDescription)")
            NSApp.terminate(nil)
            return
        }
        guard let base = app.activeBaseURL else {
            Log.note("GATE FAIL no active base URL")
            NSApp.terminate(nil)
            return
        }
        guard let partKey = item.firstMedia?.firstPart?.key, !partKey.isEmpty else {
            Log.note("GATE FAIL item has no part key")
            NSApp.terminate(nil)
            return
        }
        let client = PlexServerClient(baseURL: base, token: token, identity: app.auth.currentIdentity)
        let source = client.playbackRequest(forPartKey: partKey)
        let plan = EngineLoadPlan(
            source: .originalPart(source.url),
            headers: RedactedHeaders(source.forTransport()),
            startPosition: 0,
            preferredAudioLanguages: [],
            preferredSubtitleLanguages: []
        )
        Log.note("GATE resolved \(item.title ?? "?") part=\(partKey) host=\(base.host ?? "?") headers=\(plan.headers.description)")

        let host = PlaybackHost()
        guard host.initError == nil else {
            Log.note("GATE FAIL engine init — \(host.initError ?? "?")")
            NSApp.terminate(nil)
            return
        }

        // Attach the persistent surface to the visible window so AVPlayer /
        // AVSampleBufferDisplayLayer actually present frames.
        if let window = NSApp.windows.first(where: { $0.isVisible }), let content = window.contentView {
            host.view.frame = content.bounds
            host.view.autoresizingMask = [.width, .height]
            content.addSubview(host.view)
            Log.note("GATE surface attached to window frame=\(NSStringFromRect(host.view.frame))")
        } else {
            Log.note("GATE WARN no visible window to attach surface")
        }

        // Session 1: the full playback path on a per-session event stream.
        let collector = GateCollector()
        let stream1 = host.beginSession()
        let eventsTask = Task { @MainActor in
            for await event in stream1 {
                collector.consume(event)
            }
        }

        do {
            let started = Date()
            let duration = try await host.load(plan)
            Log.note("GATE load returned in \(Int(Date().timeIntervalSince(started) * 1000))ms duration=\(duration.map { String(format: "%.1f", $0) } ?? "nil")")
        } catch {
            Log.note("GATE FAIL load threw — \(error.localizedDescription)")
            host.stop(finalTeardown: true)
            NSApp.terminate(nil)
            return
        }

        // Now Playing artwork push — regression guard for the
        // MPMediaItemArtwork cross-queue handler crash: MediaPlayer invokes
        // the artwork request handler on its own internal queue, so the
        // handler must not inherit @MainActor isolation. The original gate
        // never exercised this path (it loaded without Now Playing artwork),
        // which let the trap through.
        var artworkProbeOK = true
        if let path = item.thumb ?? item.art, let artwork = await app.artworkData(path: path) {
            host.setNowPlayingInfo(NowPlayingMetadata.make(
                item: item, artworkData: artwork,
                durationSeconds: Double(item.duration ?? 0) / 1000
            ))
            Log.note("GATE nowplaying artwork pushed bytes=\(artwork.count)")
            // Deterministic off-main probe: the decode path must work away
            // from the main actor, where MediaPlayer invokes the handler.
            // The handler's isolation-freedom itself is guaranteed by its
            // formation inside a `nonisolated` function.
            let offMainOK: Bool = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        returning: NowPlayingMetadata.decodedImage(from: artwork) != nil)
                }
            }
            artworkProbeOK = offMainOK
            Log.note("GATE nowplaying off-main artwork decode \(offMainOK ? "ok" : "FAIL")")
        } else {
            Log.note("GATE nowplaying artwork skipped (no artwork data)")
        }

        // Bounded run: 12 seconds of playback from position 0. Never reaches
        // the server's watched threshold (95%).
        let runStart = Date()
        for tick in 1...6 {
            try? await Task.sleep(for: .seconds(2))
            let snap = host.snapshot()
            Log.note("GATE tick \(tick) t=\(String(format: "%.1f", Date().timeIntervalSince(runStart))) playhead=\(String(format: "%.2f", snap.currentTime)) state=\(snap.state) phase=\(snap.phase) format=\(snap.format) route=\(snap.route) delivery=\(snap.audioDelivery) firstFrame=\(snap.firstFrameReady)")
        }
        let snap = host.snapshot()
        let played = snap.currentTime
        let firstFrame = snap.firstFrameReady
        let ok = firstFrame && played >= 5
        Log.note("GATE sample final playhead=\(String(format: "%.2f", played)) firstFrame=\(firstFrame) format=\(snap.format.rawValue) route=\(snap.route.rawValue) delivery=\(snap.audioDelivery.rawValue) audioTracks=\(snap.audioTrackCount) startup=\(snap.startupProgress.map { String(format: "%.2f", $0) } ?? "nil") awaitingDisplay=\(snap.awaitingDisplaySwitch) pipPossible=\(snap.pipPossible) softwareNowPlaying=\(snap.hasSoftwareNowPlaying) error=\(collector.lastError?.kind ?? "none")")

        host.stop(finalTeardown: true)
        try? await Task.sleep(for: .milliseconds(800))
        eventsTask.cancel()

        // Session 2 — regression guard for the AsyncStream single-consumer
        // defect: after one full session stop, the next session must still
        // receive engine events. Before the fix, cancelling the first
        // session's consumer terminated the app-lifetime stream, so every
        // second playback in one launch received no events (black loading
        // cover forever, no sync, no badges).
        let collector2 = GateCollector()
        let stream2 = host.beginSession()
        let eventsTask2 = Task { @MainActor in
            for await event in stream2 {
                collector2.consume(event)
            }
        }
        var secondLoadError: String?
        do {
            _ = try await host.load(plan)
        } catch {
            secondLoadError = error.localizedDescription
        }
        var sawFirstFrame = false
        for _ in 1...15 {
            try? await Task.sleep(for: .seconds(1))
            if host.snapshot().firstFrameReady { sawFirstFrame = true; break }
        }
        // Let the playhead advance so the check proves clock events flow,
        // not just the first-frame signal.
        if sawFirstFrame {
            try? await Task.sleep(for: .seconds(4))
        }
        let secondPlayhead = host.snapshot().currentTime
        let secondEvents = collector2.eventSummary
        host.stop(finalTeardown: true)
        try? await Task.sleep(for: .milliseconds(500))
        eventsTask2.cancel()
        let secondOK = secondLoadError == nil && sawFirstFrame && secondPlayhead > 2
            && secondEvents.contains("state:playing")
        Log.note("GATE session2 firstFrame=\(sawFirstFrame) playhead=\(String(format: "%.2f", secondPlayhead)) load=\(secondLoadError ?? "ok") events=\(secondEvents)")

        let okAll = ok && artworkProbeOK && secondOK
        Log.note("GATE \(okAll ? "PASS" : "FAIL") firstFrame=\(firstFrame) playhead=\(String(format: "%.2f", played)) artworkProbe=\(artworkProbeOK) secondSession=\(secondOK) events=\(collector.eventSummary)")
        NSApp.terminate(nil)
    }

    @MainActor
    final class GateCollector {
        private(set) var lastError: PlaybackFailure?
        private(set) var eventSummary = ""
        private var seen: [String] = []

        func consume(_ event: PlaybackEvent) {
            switch event {
            case .error(let failure):
                lastError = failure
                Log.note("GATE event error kind=\(failure.kind) message=\(PlexRedactor.redact(failure.message))")
                seen.append("error:\(failure.kind)")
            case .state(let state):
                Log.note("GATE event state=\(state)")
                seen.append("state:\(state)")
            case .phase(let phase):
                seen.append("phase:\(phase)")
            case .videoFormat(let format):
                Log.note("GATE event videoFormat=\(format.rawValue)")
            case .videoRoute(let route):
                Log.note("GATE event videoRoute=\(route.rawValue)")
            case .audioDelivery(let delivery):
                Log.note("GATE event audioDelivery=\(delivery.rawValue)")
            case .firstFrameReady(let ready):
                Log.note("GATE event firstFrameReady=\(ready)")
            case .pipPossible(let possible):
                Log.note("GATE event pipPossible=\(possible)")
            case .engineUnavailable(let message):
                lastError = PlaybackFailure(kind: "engineUnavailable", message: message)
                Log.note("GATE event engineUnavailable \(message)")
            case .ended:
                Log.note("GATE event ended")
                seen.append("ended")
            default:
                break
            }
            if seen.count > 12 { seen = Array(seen.suffix(12)) }
            eventSummary = seen.joined(separator: ",")
        }
    }
}
#endif
