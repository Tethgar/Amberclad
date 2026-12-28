import Foundation
import PlexKit

/// Bearer/identity headers held inside the planning layer. Values are only
/// reachable through `forTransport()` (used by `PlaybackHost` at the engine
/// boundary); every textual representation is count-only so a plan can be
/// logged, shown in Playback Info, or stringified in a test without leaking
/// a token.
public struct RedactedHeaders: Sendable, Equatable, CustomStringConvertible,
                                CustomDebugStringConvertible, CustomReflectable {
    private var values: [String: String]

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    public func forTransport() -> [String: String] { values }
    public var count: Int { values.count }
    public var isEmpty: Bool { values.isEmpty }
    public var headerNames: [String] { values.keys.sorted() }

    public var description: String { "<redacted: \(values.count) headers>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// What a plan hands the engine. `originalPart` / `localFile` / `plexHLS` /
/// `plexDirect` describe provenance; the engine itself decides the route.
public enum PlaybackSource: Sendable, Equatable {
    case originalPart(URL)
    case plexHLS(URL)
    case plexDirect(URL)
    case localFile(URL)

    public var url: URL {
        switch self {
        case .originalPart(let url), .plexHLS(let url), .plexDirect(let url), .localFile(let url):
            return url
        }
    }

    public var kindLabel: String {
        switch self {
        case .originalPart: return "Original part"
        case .plexHLS: return "Plex HLS transcode"
        case .plexDirect: return "Plex direct stream"
        case .localFile: return "Local file"
        }
    }

    public var isPlexHLS: Bool {
        if case .plexHLS = self { return true }
        return false
    }
}

public enum PlaybackWarning: Sendable, Equatable, Hashable {
    case dolbyVisionNotTranscodable
    case p7ConvertedToP81(felDropped: Bool)
    case p7Hdr10BaseFallback
    case relayConnection
    case remoteConnection
    case transcodeLosesHDR
    case burnInNotAvailable
    case decisionSkipped
    case droppedAudioPipeline
    case transcodeSessionUnverified

    public var message: String {
        switch self {
        case .dolbyVisionNotTranscodable:
            return "Dolby Vision cannot be transcoded by Plex — playing the original file instead."
        case .p7ConvertedToP81(let felDropped):
            return felDropped
                ? "Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)"
                : "Dolby Vision P7 → P8.1 (MEL lossless)"
        case .p7Hdr10BaseFallback:
            return "HDR10 base layer — Dolby Vision enhancement layer not used"
        case .relayConnection:
            return "Connected through Plex Relay — bandwidth may be limited."
        case .remoteConnection:
            return "Connected through a remote connection."
        case .transcodeLosesHDR:
            return "Plex transcode: HDR/Dolby Vision will not be preserved."
        case .burnInNotAvailable:
            return "Subtitle burn-in would force a video transcode and is not enabled."
        case .decisionSkipped:
            return "Plex decision check skipped — using the original file."
        case .droppedAudioPipeline:
            return "The engine reported no audio pipeline for this source."
        case .transcodeSessionUnverified:
            return "Plex HLS transcode is experimental and not yet live-verified."
        }
    }
}

/// Executable plan for one `AetherEngine.load(...)` call.
public struct EngineLoadPlan: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var source: PlaybackSource
    public var headers: RedactedHeaders
    public var startPosition: Double
    public var preferredAudioLanguages: [String]
    public var preferredSubtitleLanguages: [String]
    public var audioSourceStreamIndex: Int32?
    public var warnings: [PlaybackWarning]
    public var transcodeSessionID: UUID?
    /// Ask the engine to present the HDR10 base layer of a Profile 7 source
    /// (AetherEngine `LoadOptions.dolbyVisionHandling = .baseLayerOnlyForProfile7`).
    public var preferHDR10BaseLayer: Bool
    public var note: String?

    public init(source: PlaybackSource, headers: RedactedHeaders, startPosition: Double = 0,
                preferredAudioLanguages: [String] = [], preferredSubtitleLanguages: [String] = [],
                audioSourceStreamIndex: Int32? = nil, warnings: [PlaybackWarning] = [],
                transcodeSessionID: UUID? = nil, preferHDR10BaseLayer: Bool = false, note: String? = nil) {
        self.source = source
        self.headers = headers
        self.startPosition = startPosition
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.audioSourceStreamIndex = audioSourceStreamIndex
        self.warnings = warnings
        self.transcodeSessionID = transcodeSessionID
        self.preferHDR10BaseLayer = preferHDR10BaseLayer
        self.note = note
    }

    public var description: String {
        "EngineLoadPlan(source: \(source.kindLabel), url: \(source.url.absoluteString), headers: \(headers.description), "
            + "start: \(String(format: "%.3f", startPosition)), warnings: \(warnings.count))"
    }

    public var debugDescription: String { description }
}

/// Labels known before the engine reports anything.
public struct PlanLabels: Sendable, Equatable {
    /// e.g. "Original part", "Plex HLS transcode"
    public var source: String
    /// e.g. "Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)"
    public var conversion: String?
    /// e.g. "TrueHD → PCM"
    public var audio: String?
    /// Never "Dolby Vision" unless the plan actually feeds Dolby Vision.
    public var dynamicRange: String?

    public init(source: String, conversion: String? = nil, audio: String? = nil, dynamicRange: String? = nil) {
        self.source = source
        self.conversion = conversion
        self.audio = audio
        self.dynamicRange = dynamicRange
    }
}

/// Planner output: the primary load plan, ranked fallbacks, and everything
/// the UI/sync needs to reason about the item.
public struct PlaybackPlan: Sendable, Equatable {
    public var ratingKey: String
    public var load: EngineLoadPlan
    public var mediaIndex: Int
    public var partIndex: Int
    public var expected: ExpectedMediaFacts
    public var p7: P7PolicyOutcome?
    public var decision: DecisionOutcome?
    public var warnings: [PlaybackWarning]
    public var fallbacks: [EngineLoadPlan]
    public var labels: PlanLabels

    public init(ratingKey: String, load: EngineLoadPlan, mediaIndex: Int, partIndex: Int,
                expected: ExpectedMediaFacts, p7: P7PolicyOutcome? = nil,
                decision: DecisionOutcome? = nil, warnings: [PlaybackWarning] = [],
                fallbacks: [EngineLoadPlan] = [], labels: PlanLabels) {
        self.ratingKey = ratingKey
        self.load = load
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.expected = expected
        self.p7 = p7
        self.decision = decision
        self.warnings = warnings
        self.fallbacks = fallbacks
        self.labels = labels
    }
}

/// What the planner is allowed to do with the item this phase.
/// `.originalOnly` is the shipped default; `.allowPlexConversion` lands
/// behind a non-default setting and stays disabled until a live `start.m3u8`
/// smoke proves it. Dolby Vision is never sent to a Plex video transcode in
/// any mode.
public enum SourcePolicy: String, Sendable, Equatable, CaseIterable {
    case originalOnly
    case allowPlexConversion
    case directOnly

    public var label: String {
        switch self {
        case .originalOnly: return "Original file only"
        case .allowPlexConversion: return "Allow Plex HLS conversion (experimental)"
        case .directOnly: return "Direct original part"
        }
    }
}

/// How the engine should treat a Dolby Vision Profile 7 source.
public enum P7Policy: String, Sendable, Equatable, CaseIterable {
    /// Convert P7 → single-layer P8.1 (MEL lossless, FEL residual dropped).
    case convertToP81
    /// Prefer the HDR10 base layer. Deferred unless the engine checkout
    /// exposes a verified switch; the planner still models the label.
    case hdr10Base
}

/// Plan-time P7 decision, kept so badges can say what was actually asked.
public struct P7PolicyOutcome: Sendable, Equatable {
    public enum Route: String, Sendable, Equatable {
        case convertToP81
        case hdr10Base
        case nativeAutomatic
    }

    public var policy: P7Policy
    public var route: Route
    public var felDropped: Bool
    public var label: String

    public init(policy: P7Policy, route: Route, felDropped: Bool, label: String) {
        self.policy = policy
        self.route = route
        self.felDropped = felDropped
        self.label = label
    }
}

/// User-adjustable playback inputs (persisted by the app; defaults are the
/// verified, safe configuration for this phase).
public struct PlaybackSettings: Sendable, Equatable {
    public var sourcePolicy: SourcePolicy
    public var p7Policy: P7Policy
    public var preferredAudioLanguages: [String]
    public var preferredSubtitleLanguages: [String]
    public var allowRelayPlayback: Bool
    /// "lan" or "wan" — sent on experimental Plex HLS requests.
    public var hlsLocation: String

    public init(sourcePolicy: SourcePolicy = .originalOnly,
                p7Policy: P7Policy = .convertToP81,
                preferredAudioLanguages: [String] = [],
                preferredSubtitleLanguages: [String] = [],
                allowRelayPlayback: Bool = true,
                hlsLocation: String = "lan") {
        self.sourcePolicy = sourcePolicy
        self.p7Policy = p7Policy
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.allowRelayPlayback = allowRelayPlayback
        self.hlsLocation = hlsLocation
    }

    public static let verifiedDefault = PlaybackSettings()
}

/// What the user asked for when pressing Play/Resume/From Beginning.
public struct PlaybackLaunch: Sendable, Hashable {
    public var ratingKey: String
    public var startFromBeginning: Bool
    public var mediaIndex: Int?
    public var partIndex: Int?
    public var startAtMs: Int?
    /// Phase 6 (offline playback): the downloads-table id this launch plays
    /// from — the coordinator resolves a local-file plan from the record's
    /// snapshot instead of contacting the server. `nil` for live playback.
    public var downloadID: String?

    public init(ratingKey: String, startFromBeginning: Bool = false,
                mediaIndex: Int? = nil, partIndex: Int? = nil, startAtMs: Int? = nil,
                downloadID: String? = nil) {
        self.ratingKey = ratingKey
        self.startFromBeginning = startFromBeginning
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.startAtMs = startAtMs
        self.downloadID = downloadID
    }
}

/// Input to `PlaybackPlanner.plan(input:)`.
public struct PlaybackPlanInput: Sendable {
    public var item: PlexMetadata
    public var baseURL: URL
    public var headers: RedactedHeaders
    public var identity: PlexIdentity
    public var token: String
    public var launch: PlaybackLaunch
    public var settings: PlaybackSettings
    public var relayConnection: Bool
    public var remoteConnection: Bool
    /// Optional decision verdict already fetched by the caller (only used
    /// when `settings.sourcePolicy == .allowPlexConversion` and non-DV).
    public var decision: DecisionOutcome?
    /// Alternate connection base URLs for ranked fallbacks (same headers).
    public var alternateBaseURLs: [URL]

    public init(item: PlexMetadata, baseURL: URL, headers: RedactedHeaders, identity: PlexIdentity,
                token: String, launch: PlaybackLaunch, settings: PlaybackSettings = .verifiedDefault,
                relayConnection: Bool = false, remoteConnection: Bool = false,
                decision: DecisionOutcome? = nil, alternateBaseURLs: [URL] = []) {
        self.item = item
        self.baseURL = baseURL
        self.headers = headers
        self.identity = identity
        self.token = token
        self.launch = launch
        self.settings = settings
        self.relayConnection = relayConnection
        self.remoteConnection = remoteConnection
        self.decision = decision
        self.alternateBaseURLs = alternateBaseURLs
    }
}
