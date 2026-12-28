import Foundation

/// What Amberclad should offer when an intro marker is active.
public enum SkipIntroPolicy: String, Sendable, Equatable, CaseIterable, Codable {
    /// Never offer or perform an intro skip.
    case off
    /// Show a "Skip Intro" pill; the viewer triggers the seek.
    case ask
    /// Seek automatically once per marker (the pill is not required).
    case auto
}

/// What Amberclad should offer when a credits marker is active.
public enum SkipCreditsPolicy: String, Sendable, Equatable, CaseIterable, Codable {
    /// Never offer a credits skip.
    case off
    /// Show a "Skip Credits" pill.
    case ask
    /// Show a "Next Episode" pill when an Up Next item exists; otherwise a
    /// "Skip Credits" pill.
    case askAndNext
}

/// Whether skip actions may be derived for the current item.
public enum SkipAvailability: Sendable, Equatable {
    /// Markers exist and skipping is allowed.
    case available
    /// The item has no markers (silent — no pill and no note).
    case noMarkers
    /// Markers exist but skipping needs a capability the viewer does not
    /// have (for example Plex Pass, or the flag is unknown). The caller shows
    /// an explanatory note instead of a dead button.
    case passRequired
}

/// Stable identity of a marker for once-per-marker bookkeeping. Plex marker
/// `id`s are not unique (markers reuse id 9), so the key is kind + start.
public struct SkipMarkerKey: Sendable, Hashable {
    public var kind: PlaybackMarker.Kind
    public var startMs: Int

    public init(kind: PlaybackMarker.Kind, startMs: Int) {
        self.kind = kind
        self.startMs = startMs
    }

    public init(_ marker: PlaybackMarker) {
        self.kind = marker.kind
        self.startMs = marker.startMs
    }
}

/// What the chrome should show (or perform) at the current playhead.
public enum SkipDecision: Sendable, Equatable {
    /// Nothing: no active marker, policy off, pass-gated, or already skipped.
    case none
    /// An explicit skip pill for `marker` (viewer-initiated seek).
    case pill(PlaybackMarker, title: String)
    /// An automatic seek to `targetMs` for `marker` (once per marker).
    case autoSkip(PlaybackMarker, targetMs: Int)
    /// A "Next Episode" pill during credits when an Up Next item exists.
    case nextEpisodePill
}

/// Pure decision engine for skip pills and auto-skip.
///
/// Undo contract: record `SkipMarkerKey(marker)` in `alreadySkipped` the
/// moment any skip (manual or automatic) is performed. An undo that seeks
/// back inside the marker leaves the key in place, so the same marker is
/// never re-offered or re-skipped (no loop); the viewer can still skip it
/// again explicitly through the caller's own affordance.
public struct SkipDecider: Sendable, Equatable {
    public var positionMs: Int
    /// Item duration in milliseconds; clamps the auto-skip target.
    public var durationMs: Int
    public var markers: [PlaybackMarker]
    public var introPolicy: SkipIntroPolicy
    public var creditsPolicy: SkipCreditsPolicy
    /// Markers already skipped in this session (kind + startMs).
    public var alreadySkipped: Set<SkipMarkerKey>
    /// Whether the viewer may skip at all. Defaults to `false`: the caller
    /// must pass `true` only when the Plex Pass capability is known to be
    /// granted, so an unknown capability never offers a skip.
    public var canSkip: Bool
    /// Whether an Up Next item exists for the credits "Next Episode" pill.
    public var hasNextEpisode: Bool

    public init(positionMs: Int,
                durationMs: Int = 0,
                markers: [PlaybackMarker] = [],
                introPolicy: SkipIntroPolicy = .ask,
                creditsPolicy: SkipCreditsPolicy = .ask,
                alreadySkipped: Set<SkipMarkerKey> = [],
                canSkip: Bool = false,
                hasNextEpisode: Bool = false) {
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.markers = markers
        self.introPolicy = introPolicy
        self.creditsPolicy = creditsPolicy
        self.alreadySkipped = alreadySkipped
        self.canSkip = canSkip
        self.hasNextEpisode = hasNextEpisode
    }

    /// Whether skipping is available for this item. Only intro and credits
    /// markers are actionable; a list containing just `.other` markers (or no
    /// markers) reports `.noMarkers` so the UI stays silent.
    public var availability: SkipAvailability {
        if !hasActionableMarkers { return .noMarkers }
        if !canSkip { return .passRequired }
        return .available
    }

    private var hasActionableMarkers: Bool {
        markers.contains { marker in
            switch marker.kind {
            case .intro, .credits: return true
            case .other: return false
            }
        }
    }

    /// The marker whose window currently contains `positionMs`, if any.
    public var activeMarker: PlaybackMarker? {
        PlaybackMarkers.activeMarker(atMs: positionMs, in: markers)
    }

    /// Derives the skip decision for the current position and policies.
    ///
    /// - `.noMarkers` and `.passRequired` (and `.off` policies) return `.none`.
    /// - Intro `.ask` → `.pill`; `.auto` → `.autoSkip` targeting
    ///   `PlaybackMarkers.skipTargetMs(for:durationMs:)` once per marker.
    /// - Credits `.ask` → `.pill`; `.askAndNext` → `.nextEpisodePill` when
    ///   `hasNextEpisode`, otherwise `.pill`.
    /// - Markers of any other kind are ignored.
    public func decide() -> SkipDecision {
        guard canSkip, let marker = activeMarker else { return .none }
        switch marker.kind {
        case .intro:
            switch introPolicy {
            case .off:
                return .none
            case .ask:
                return .pill(marker, title: marker.kind.label)
            case .auto:
                guard !alreadySkipped.contains(SkipMarkerKey(marker)) else { return .none }
                guard let target = PlaybackMarkers.skipTargetMs(for: marker, durationMs: durationMs) else {
                    return .none
                }
                return .autoSkip(marker, targetMs: target)
            }
        case .credits:
            switch creditsPolicy {
            case .off:
                return .none
            case .ask:
                return .pill(marker, title: marker.kind.label)
            case .askAndNext:
                return hasNextEpisode ? .nextEpisodePill : .pill(marker, title: marker.kind.label)
            }
        case .other:
            return .none
        }
    }
}
