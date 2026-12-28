import CoreGraphics
import Foundation
import PlexKit

// PlaybackKit — pure, UI-free, engine-free playback domain values.
// Everything here is a Sendable value type derived from Plex metadata or
// mapped from AetherEngine's published facts by the app's `PlaybackHost`.
// No AetherEngine type is imported anywhere in the core package.

/// Engine playback state mirrored into the core (AetherEngine `PlaybackState`).
public enum EnginePlaybackState: Sendable, Equatable {
    case idle
    case loading
    case playing
    case paused
    case seeking
    case ended
    case error(String)
}

/// Engine playback phase mirrored into the core (AetherEngine `PlaybackPhase`).
public enum EnginePhase: Sendable, Equatable {
    case idle
    case loading
    case playing
    case paused
    case seeking
    case rebuffering
    case stalled(reconnecting: Bool)
    case ended
    case error(String)
}

/// Presented dynamic range reported by the engine (AetherEngine `VideoFormat`).
public enum EngineVideoFormat: String, Sendable, Equatable, CaseIterable {
    case sdr
    case hdr10
    case hdr10Plus
    case dolbyVision
    case hlg

    public var label: String {
        switch self {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .dolbyVision: return "Dolby Vision"
        case .hlg: return "HLG"
        }
    }
}

/// Effective engine video route (AetherEngine `VideoRoute`).
public enum EngineVideoRoute: String, Sendable, Equatable, CaseIterable {
    case none
    case remoteBypass
    case loopback
    case software
    case audio

    public var label: String {
        switch self {
        case .none: return "No route"
        case .remoteBypass: return "AVPlayer remote HLS"
        case .loopback: return "Engine loopback remux"
        case .software: return "Software decode"
        case .audio: return "Audio only"
        }
    }
}

/// How the engine delivered the soundtrack (AetherEngine `AudioDelivery`).
public enum EngineAudioDelivery: String, Sendable, Equatable, CaseIterable {
    case none
    case noAudioInSource
    case streamCopy
    case bridged
    case decoded
    case droppedNoPipeline
    case playerManaged

    public var label: String {
        switch self {
        case .none: return "No audio pipeline"
        case .noAudioInSource: return "Source has no audio"
        case .streamCopy: return "Stream copy"
        case .bridged: return "Bridged"
        case .decoded: return "Decoded to PCM"
        case .droppedNoPipeline: return "Dropped — no audio pipeline"
        case .playerManaged: return "AVPlayer managed"
        }
    }
}

/// Engine-classified failure (kind + message), never carrying credentials.
public struct PlaybackFailure: Sendable, Equatable, CustomStringConvertible {
    public var kind: String
    public var message: String
    public var underlyingDomain: String?
    public var underlyingCode: Int?
    public var videoRoute: EngineVideoRoute?
    public var phase: EnginePhase?

    public init(kind: String, message: String, underlyingDomain: String? = nil,
                underlyingCode: Int? = nil, videoRoute: EngineVideoRoute? = nil,
                phase: EnginePhase? = nil) {
        self.kind = kind
        self.message = message
        self.underlyingDomain = underlyingDomain
        self.underlyingCode = underlyingCode
        self.videoRoute = videoRoute
        self.phase = phase
    }

    /// User-facing headline derived from the engine classification, not the
    /// message text (which the engine forwards from AVFoundation localized).
    public var headline: String {
        switch kind {
        case "sourceOpenFailed", "sourceRefused", "sourceCertificateRejected",
             "sourceFabricatesRanges", "sourceRateLimited":
            return "The server did not deliver the media file."
        case "customSourceProbeFailed", "hlsFormatUnsupported", "hlsIngestFailed",
             "masterPlaylistRejected", "noPlayableTrackWithinBudget":
            return "The engine could not open this media format."
        case "dolbyVisionRequiresHardware":
            return "Dolby Vision needs a hardware decoder on this Mac."
        case "audioSessionFailed":
            return "The audio output could not be started."
        case "softwarePipelineFailed", "audioBridgeProducedNoOutput":
            return "The decode pipeline failed."
        case "reloadFailed":
            return "Playback could not be restored at this position."
        case "nativeItemFailed", "vodSourceFailed":
            return "Playback failed."
        default:
            return "Playback failed."
        }
    }

    public var description: String {
        "PlaybackFailure(kind: \(kind), message: \(PlexRedactor.redact(message)))"
    }

    public var debugDescription: String { description }
}

/// One subtitle track reported by the engine (mirror of AetherEngine `TrackInfo`). Only
/// the subtitle-relevant facts cross the boundary; no engine type is imported here.
public struct EngineSubtitleTrack: Sendable, Equatable, Identifiable {
    /// Engine track id (AVStream index, or a synthetic id for external tracks).
    /// This is the value `selectSubtitleTrack(id:)` accepts and the value
    /// `activeSubtitleTrackIndex` reports.
    public var id: Int
    public var name: String
    public var codec: String
    public var language: String?
    public var isDefault: Bool
    /// Container `FORCED` disposition (forced narrative / signs track).
    public var isForced: Bool
    /// Container `HEARING_IMPAIRED` disposition (SDH / closed-caption track).
    public var isHearingImpaired: Bool
    /// Container `COMMENT` disposition (director / cast commentary).
    public var isCommentary: Bool
    /// Host-registered external subtitle track (sidecar).
    public var isExternal: Bool
    /// True when the playback backend itself renders this track rather than
    /// publishing cues through `subtitleCues` (e.g. native WebVTT rendition).
    public var isNativelyRenderedSubtitle: Bool

    public init(id: Int, name: String = "", codec: String = "", language: String? = nil,
                isDefault: Bool = false, isForced: Bool = false, isHearingImpaired: Bool = false,
                isCommentary: Bool = false, isExternal: Bool = false,
                isNativelyRenderedSubtitle: Bool = false) {
        self.id = id
        self.name = name
        self.codec = codec
        self.language = language
        self.isDefault = isDefault
        self.isForced = isForced
        self.isHearingImpaired = isHearingImpaired
        self.isCommentary = isCommentary
        self.isExternal = isExternal
        self.isNativelyRenderedSubtitle = isNativelyRenderedSubtitle
    }
}

/// Where a text subtitle cue asks to be drawn (mirror of AetherEngine `SubtitleTextPlacement`):
/// ASS `\an` numpad alignment and `\pos` anchor normalized against the script's play
/// resolution. nil fields mean the host chooses placement.
public struct EngineSubtitlePlacement: Sendable, Equatable {
    /// ASS numpad alignment 1...9 (1 bottom-left, 5 centre, 9 top-right).
    public var alignment: Int?
    /// Normalized anchor against the script's play resolution (top-left origin).
    public var position: CGPoint?

    public init(alignment: Int? = nil, position: CGPoint? = nil) {
        self.alignment = alignment
        self.position = position
    }
}

/// A decoded bitmap subtitle cue (mirror of AetherEngine `SubtitleImage`). The pixels are
/// the engine's immutable `CGImage` (never copied or re-encoded); placement is normalized
/// against the source video frame.
public struct EngineSubtitleImage: Sendable, Equatable {
    public var cgImage: CGImage
    /// Normalized cue rect against the source video frame (top-left origin).
    public var position: CGRect
    /// Coded canvas size the position is normalized against (`.zero` when unknown).
    public var canvasSize: CGSize
    /// Disc-authored forced flag for this bitmap cue.
    public var isForced: Bool

    public init(cgImage: CGImage, position: CGRect, canvasSize: CGSize = .zero,
                isForced: Bool = false) {
        self.cgImage = cgImage
        self.position = position
        self.canvasSize = canvasSize
        self.isForced = isForced
    }
}

/// Sendable mirror of one engine subtitle cue (AetherEngine `SubtitleCue`): plain text,
/// styled rich-text runs (text/bold/italic only — PlaybackKit deliberately does not model
/// colour, underline, strikethrough or font attributes, so none are invented here), or a
/// bitmap image. Times are milliseconds from session start.
public struct EngineSubtitleCue: Sendable, Equatable, Identifiable {
    public var id: Int
    public var startMs: Int
    public var endMs: Int
    /// Plain text for `.text` and `.richText` cues (rich runs concatenated); nil for bitmap cues.
    public var text: String?
    /// Styled runs for rich-text cues; nil for plain-text and bitmap cues.
    public var richRuns: [SubtitleRichRun]?
    /// Bitmap payload for image cues; nil for text cues.
    public var image: EngineSubtitleImage?
    /// Source-requested text placement; nil = host default placement.
    public var placement: EngineSubtitlePlacement?
    /// Cue-level forced flag (bitmap cues carry it per cue; track-level forcedness
    /// lives on `EngineSubtitleTrack.isForced`).
    public var isForced: Bool

    public init(id: Int, startMs: Int, endMs: Int, text: String? = nil,
                richRuns: [SubtitleRichRun]? = nil, image: EngineSubtitleImage? = nil,
                placement: EngineSubtitlePlacement? = nil, isForced: Bool = false) {
        self.id = id
        self.startMs = startMs
        self.endMs = max(endMs, startMs)
        self.text = text
        self.richRuns = richRuns
        self.image = image
        self.placement = placement
        self.isForced = isForced
    }
}

/// One media chapter reported by the engine (mirror of AetherEngine `ChapterInfo`).
public struct EngineChapter: Sendable, Equatable, Identifiable {
    public var id: Int
    public var name: String
    public var startSeconds: Double
    public var durationSeconds: Double

    public init(id: Int, name: String, startSeconds: Double, durationSeconds: Double) {
        self.id = id
        self.name = name
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
    }
}

/// PiP lifecycle mirrored from `PictureInPictureSession.Event`.
public enum PiPEvent: Sendable, Equatable {
    case willStart
    case didStart
    case failedToStart(String)
    case willStop
    case didStop
}

/// Events emitted by the app's `PlaybackHost` (the sole owner of
/// `AetherEngine`). Every engine type is mapped to one of these Sendable
/// values before leaving the main actor.
public enum PlaybackEvent: Sendable, Equatable {
    case state(EnginePlaybackState)
    case phase(EnginePhase)
    case time(Double)
    case duration(Double)
    case videoFormat(EngineVideoFormat)
    case videoRoute(EngineVideoRoute)
    case audioDelivery(EngineAudioDelivery)
    case firstFrameReady(Bool)
    case seeking(Bool)
    case buffering(Bool)
    case audioTracksChanged
    case audioTrackSelected(Int?)
    case subtitleTracksChanged
    /// Track id (not array position) of the active subtitle track, nil when off.
    case subtitleTrackSelected(Int?)
    case subtitleCuesChanged
    case chaptersChanged
    /// Engine-resident seekable ranges (seconds), from `$residentRanges`.
    case residentRangesChanged([ClosedRange<Double>])
    /// Rebuffer fill fraction 0...1, nil when the engine reports no rebuffer target.
    case rebufferProgressChanged(Double?)
    case error(PlaybackFailure)
    case ended
    case pipPossible(Bool)
    case pipActive(Bool)
    case pip(PiPEvent)
    case startup(progress: Double?, stage: String?)
    case engineUnavailable(String)
}

/// Abstract engine surface so the coordinator's session logic is testable
/// with a fake. `PlaybackHost` is the production conformance.
@MainActor
public protocol PlaybackEngineHost: AnyObject {
    /// Begins a fresh per-session event stream. Each call finishes the
    /// previous session's stream, so cancelling one session's consumer can
    /// never terminate the pipeline for the next (`AsyncStream` is
    /// single-consumer and dies when its consumer is cancelled).
    func beginSession() -> AsyncStream<PlaybackEvent>
    var currentTime: Double { get }
    var duration: Double { get }
    var isPlaying: Bool { get }
    var isPiPPossible: Bool { get }
    var isPiPActive: Bool { get }
    func load(_ plan: EngineLoadPlan) async throws -> Double?
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: Double) async
    func setRate(_ rate: Float)
    func reloadAtCurrentPosition() async throws
    func stop(finalTeardown: Bool)
    func startPiP()
    func stopPiP()
    func selectAudioTrack(index: Int)
    /// Activates the subtitle track with the given engine track id
    /// (the `id` of an `EngineSubtitleTrack`; the engine's `index` parameter).
    func selectSubtitleTrack(id: Int)
    /// Turns subtitles off and clears the cue array.
    func clearSubtitle()
    /// Current decoded subtitle cues, mirrored as Sendable values.
    var currentSubtitleCues: [EngineSubtitleCue] { get }
    /// Current subtitle track listing, mirrored as Sendable values.
    var currentSubtitleTracks: [EngineSubtitleTrack] { get }
}
