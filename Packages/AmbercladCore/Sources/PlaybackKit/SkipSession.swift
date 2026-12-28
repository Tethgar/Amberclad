import Foundation

/// Undo banner armed by a skip (automatic or manual): "Skipped intro · Undo"
/// (or the credits equivalent). Carries the pre-skip playhead and the clock
/// deadline at which it auto-dismisses.
public struct SkipUndoBanner: Sendable, Equatable {
    /// The marker that was skipped.
    public var marker: PlaybackMarker
    /// Stable once-per-session identity of the skipped marker.
    public var key: SkipMarkerKey
    /// Banner text before the Undo action ("Skipped intro" / "Skipped credits").
    public var title: String
    /// Playhead (ms) the Undo action seeks back to.
    public var previousMs: Int
    /// Clock time (seconds, on the same clock passed to `SkipSession`) after
    /// which the banner auto-dismisses.
    public var expiresAt: TimeInterval

    public init(marker: PlaybackMarker, title: String, previousMs: Int, expiresAt: TimeInterval) {
        self.marker = marker
        self.key = SkipMarkerKey(marker)
        self.title = title
        self.previousMs = previousMs
        self.expiresAt = expiresAt
    }
}

/// Per-session skip bookkeeping layered on the pure `SkipDecider`.
///
/// - `skippedKeys` records every marker acted on (manual or automatic) the
///   moment the skip is performed, per the `SkipDecider` contract. Auto
///   policy checks it, so each marker is auto-skipped at most once and an
///   undo seek back inside the marker never re-triggers a skip (no loop).
/// - `bannerShownKeys` records markers whose undo banner has already been
///   shown, so the banner appears at most once per marker per session.
/// - `banner` is the single active undo affordance. Undo clears it and
///   returns the recorded playhead once; the marker stays in `skippedKeys`.
/// - Manual skips (`.off` policy never performs) always use
///   `PlaybackMarkers.skipTargetMs` — an ordinary forward seek target.
///
/// The session holds no clock of its own: callers pass `now` (monotonic
/// seconds) so banner expiry is deterministic and unit-testable.
public struct SkipSession: Sendable, Equatable {
    /// Seconds the undo banner stays visible before it auto-dismisses.
    public static let defaultBannerDuration: TimeInterval = 6

    public var markers: [PlaybackMarker]
    /// Item duration in milliseconds; clamps auto/manual skip targets.
    public var durationMs: Int
    /// Current playhead in milliseconds.
    public var positionMs: Int
    public var introPolicy: SkipIntroPolicy
    public var creditsPolicy: SkipCreditsPolicy
    /// True only when the viewer's Plex Pass capability is confirmed.
    public var canSkip: Bool
    /// Whether a resolved next episode exists for the credits pill.
    public var hasNextEpisode: Bool
    public var bannerDuration: TimeInterval
    /// Markers already skipped this session (kind + startMs).
    public private(set) var skippedKeys: Set<SkipMarkerKey> = []
    /// Markers whose undo banner has already been shown this session.
    public private(set) var bannerShownKeys: Set<SkipMarkerKey> = []
    /// The active undo banner, if any.
    public private(set) var banner: SkipUndoBanner?

    public init(markers: [PlaybackMarker] = [],
                durationMs: Int = 0,
                positionMs: Int = 0,
                introPolicy: SkipIntroPolicy = .ask,
                creditsPolicy: SkipCreditsPolicy = .ask,
                canSkip: Bool = false,
                hasNextEpisode: Bool = false,
                bannerDuration: TimeInterval = SkipSession.defaultBannerDuration) {
        self.markers = markers
        self.durationMs = durationMs
        self.positionMs = positionMs
        self.introPolicy = introPolicy
        self.creditsPolicy = creditsPolicy
        self.canSkip = canSkip
        self.hasNextEpisode = hasNextEpisode
        self.bannerDuration = bannerDuration
    }

    /// The decider for the current position/policies/session record.
    public var decider: SkipDecider {
        SkipDecider(positionMs: positionMs, durationMs: durationMs, markers: markers,
                    introPolicy: introPolicy, creditsPolicy: creditsPolicy,
                    alreadySkipped: skippedKeys, canSkip: canSkip,
                    hasNextEpisode: hasNextEpisode)
    }

    /// Availability for the current item (no markers / pass-gated / available).
    public var availability: SkipAvailability { decider.availability }

    /// The marker whose window contains the playhead, if any.
    public var activeMarker: PlaybackMarker? { decider.activeMarker }

    /// The decision the chrome should present right now (does not mutate).
    public var decision: SkipDecision { decider.decide() }

    /// Banner title for a skipped marker kind.
    public static func bannerTitle(for marker: PlaybackMarker) -> String {
        switch marker.kind {
        case .intro: return "Skipped intro"
        case .credits: return "Skipped credits"
        case .other(let text): return "Skipped \(text)"
        }
    }

    /// Target (ms) for an explicit skip of the active marker (Skip pill
    /// button or Shift+S). Honors `canSkip`, the policy for the marker's
    /// kind (`.off` never performs a skip), and `PlaybackMarkers.skipTargetMs`
    /// (must move forward past the marker's start). Records the marker as
    /// skipped and arms the undo banner at most once per marker.
    public mutating func manualSkipTarget(at now: TimeInterval) -> Int? {
        guard canSkip, let marker = activeMarker else { return nil }
        switch marker.kind {
        case .intro:
            guard introPolicy != .off else { return nil }
        case .credits:
            guard creditsPolicy != .off else { return nil }
        case .other:
            return nil
        }
        guard let target = PlaybackMarkers.skipTargetMs(for: marker, durationMs: durationMs) else {
            return nil
        }
        recordSkip(marker, at: now)
        return target
    }

    /// Auto-skip gate: when the derived decision is `.autoSkip`, records the
    /// marker skipped (once per marker) and returns the target ms; otherwise
    /// nil. Callers must invoke this only while playback is actually
    /// advancing, so a paused/buffering playhead never seeks.
    public mutating func autoSkipTarget(at now: TimeInterval) -> Int? {
        guard case .autoSkip(let marker, let target) = decision else { return nil }
        recordSkip(marker, at: now)
        return target
    }

    private mutating func recordSkip(_ marker: PlaybackMarker, at now: TimeInterval) {
        let key = SkipMarkerKey(marker)
        skippedKeys.insert(key)
        guard !bannerShownKeys.contains(key) else { return }
        bannerShownKeys.insert(key)
        banner = SkipUndoBanner(
            marker: marker,
            title: Self.bannerTitle(for: marker),
            previousMs: max(0, positionMs),
            expiresAt: now + max(0, bannerDuration)
        )
    }

    /// Dismisses the banner if its auto-dismiss deadline has passed.
    @discardableResult
    public mutating func expireBanner(at now: TimeInterval) -> Bool {
        guard let banner, now >= banner.expiresAt else { return false }
        self.banner = nil
        return true
    }

    /// Dismisses the active banner immediately (e.g. its dismiss timer fired).
    @discardableResult
    public mutating func dismissBanner() -> Bool {
        guard banner != nil else { return false }
        banner = nil
        return true
    }

    /// Undo: clears the active (unexpired) banner and returns the recorded
    /// pre-skip playhead once. Returns nil when no banner is active or it
    /// already expired. The marker stays in `skippedKeys`, so an auto policy
    /// never re-skips after the undo seek lands back inside the marker.
    public mutating func undo(at now: TimeInterval) -> Int? {
        expireBanner(at: now)
        guard let banner else { return nil }
        self.banner = nil
        return banner.previousMs
    }
}

/// The visible pill derived from a `SkipDecision`: title + action. `.none`
/// and `.autoSkip` render no pill.
public struct SkipPillModel: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// Seek to the active marker's end (manual skip).
        case skip
        /// Launch the resolved next episode.
        case nextEpisode
    }

    public var title: String
    public var action: Action

    public init(title: String, action: Action) {
        self.title = title
        self.action = action
    }
}

public enum SkipPillPresentation {
    /// Maps a decision to the pill to draw (nil = no pill). `.autoSkip` is
    /// performed by the coordinator and never shown as a pill.
    public static func model(for decision: SkipDecision) -> SkipPillModel? {
        switch decision {
        case .none, .autoSkip:
            return nil
        case .pill(_, let title):
            return SkipPillModel(title: title, action: .skip)
        case .nextEpisodePill:
            return SkipPillModel(title: "Next Episode", action: .nextEpisode)
        }
    }
}

/// When the video-anchored skip pill / undo banner are drawn: only while the
/// inline or full-screen stage surface is settled at the hero rect. Hidden
/// while mini, in PiP, under ended/failure cards, and during transitions.
public enum SkipOverlayVisibility {
    public static func shows(phase: PlayerPresentationPhase,
                             pipActive: Bool,
                             hasCard: Bool) -> Bool {
        if pipActive || hasCard { return false }
        switch phase {
        case .inline, .fullscreen:
            return true
        case .hidden, .mini, .tracking, .settling, .awaitingAnchor, .closing:
            return false
        }
    }
}

/// Throttles per-tick skip decision derivation: window entry/exit evaluates
/// immediately (so a pill never waits for the throttle), and ticks inside a
/// steady window evaluate at most once per `intervalMs`.
public struct SkipEvaluationGate: Sendable, Equatable {
    /// Minimum media-time spacing between evaluations inside a steady window.
    public var intervalMs: Int
    public private(set) var lastEvaluatedMs: Int?
    public private(set) var lastActiveMarker: PlaybackMarker?

    public init(intervalMs: Int = 200) {
        self.intervalMs = max(0, intervalMs)
        self.lastEvaluatedMs = nil
        self.lastActiveMarker = nil
    }

    public mutating func shouldEvaluate(atMs ms: Int, markers: [PlaybackMarker]) -> Bool {
        let active = PlaybackMarkers.activeMarker(atMs: ms, in: markers)
        if active != lastActiveMarker { return true }
        guard let last = lastEvaluatedMs else { return true }
        if ms == last { return false }
        return abs(ms - last) >= intervalMs
    }

    public mutating func record(atMs ms: Int, markers: [PlaybackMarker]) {
        lastEvaluatedMs = ms
        lastActiveMarker = PlaybackMarkers.activeMarker(atMs: ms, in: markers)
    }

    /// Clears the throttle (e.g. after a seek or a new session) so the next
    /// tick evaluates immediately.
    public mutating func reset() {
        lastEvaluatedMs = nil
        lastActiveMarker = nil
    }
}

// MARK: - Log / diagnostics labels (token-free, stable)

public extension PlaybackMarker.Kind {
    /// Short stable kind name for logs and diagnostics: `intro`, `credits`,
    /// `other:<text>`.
    var logName: String {
        switch self {
        case .intro: return "intro"
        case .credits: return "credits"
        case .other(let text): return "other:\(text)"
        }
    }
}

public extension SkipAvailability {
    var logLabel: String {
        switch self {
        case .available: return "available"
        case .noMarkers: return "noMarkers"
        case .passRequired: return "passRequired"
        }
    }
}

public extension SkipDecision {
    /// One-line description for diagnostics and SMOKE logs.
    var logLabel: String {
        switch self {
        case .none:
            return "none"
        case .pill(let marker, let title):
            return "pill \(marker.kind.logName) \"\(title)\""
        case .autoSkip(let marker, let targetMs):
            return "auto \(marker.kind.logName) target=\(targetMs)ms"
        case .nextEpisodePill:
            return "nextEpisode"
        }
    }
}
