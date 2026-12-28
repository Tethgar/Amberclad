import Foundation

// Pure routing/sequencing helpers for the persistent player surface (Phase 5
// Wave B). UI-free and engine-free: the app's `PlayerPresentationController`
// asks these values what to do with route intents that arrive mid-morph, with
// measured anchors, and with pointer hit gating, so the race-path rules are
// unit-tested in PlaybackKit instead of living only in AppKit callbacks.

/// Route-level intents the app issues to the presentation controller.
public enum PlayerRouteIntent: Sendable, Equatable {
    /// The player route is (re)entered: show the surface inline.
    case activate
    /// The player route is left while playback continues: dock to mini.
    case minimize
}

/// Deferred route intent recorded while the phase machine is mid-flight.
/// Newest intent wins.
public enum PendingPlayerRouteIntent: Sendable, Equatable {
    /// The player route returned during a minimize flight: restore inline
    /// once the surface has docked at mini.
    case restoreInline
    /// The player route left during a restore/anchor wait/other morph: dock at
    /// mini once the surface reaches a steady phase (or lands hidden).
    case minimizeToMini
}

/// What the controller should do for a route intent in the current phase.
public enum PlayerRouteIntentAction: Sendable, Equatable {
    /// Perform the intent's morph now; the phase accepts it directly.
    case perform
    /// Cancel an in-flight close (reset to hidden), then perform (activate).
    case cancelCloseThenPerform
    /// The surface was never shown for a live session: attach at the measured
    /// or fallback inline rect, then minimize.
    case attachFallbackThenMinimize
    /// Queue this intent and wait for the model to reach a phase that can act
    /// on it (see `PresentationRouteQueue.consume(in:)`).
    case deferIntent(PendingPlayerRouteIntent)
    /// Stable phase already satisfies the intent (or cannot act on it).
    case ignore
}

/// Outcome of consuming a pending intent once the model reaches a phase.
public enum PlayerRouteIntentConsume: Sendable, Equatable {
    /// Nothing was pending.
    case none
    /// A pending intent exists but the phase is still transient: keep waiting.
    case wait
    /// Pending intent is satisfied or obsolete: cleared, nothing to run.
    case clear
    /// Pending restore can run now (model reached `.mini`).
    case beginRestore
    /// Pending minimize can run now (model reached a steady inline/fullscreen).
    case beginMinimize
    /// Pending minimize and the model landed `.hidden` with a live session:
    /// attach at the inline fallback, then minimize.
    case attachFallbackThenMinimize
}

/// Newest-intent-wins queue for route intents that arrive while the surface
/// is mid-morph. Pure value type; never touches playback or sync.
public struct PresentationRouteQueue: Sendable, Equatable {
    public private(set) var pending: PendingPlayerRouteIntent?

    public init(pending: PendingPlayerRouteIntent? = nil) {
        self.pending = pending
    }

    /// What `intent` should do in `phase` (does not mutate `pending`).
    public static func action(for intent: PlayerRouteIntent,
                              in phase: PlayerPresentationPhase) -> PlayerRouteIntentAction {
        switch intent {
        case .activate:
            switch phase {
            case .hidden, .mini:
                return .perform
            case .inline, .fullscreen:
                return .ignore
            case .closing:
                return .cancelCloseThenPerform
            case .settling(.minimize, _), .tracking(.minimize, _):
                // A minimize morph is running: restore once it docks.
                return .deferIntent(.restoreInline)
            case .tracking, .settling, .awaitingAnchor:
                // Restore/fullscreen morph or anchor wait already in
                // flight: the surface is on the player route heading to a
                // steady in-player phase.
                return .ignore
            }

        case .minimize:
            switch phase {
            case .inline, .fullscreen:
                return .perform
            case .hidden:
                return .attachFallbackThenMinimize
            case .mini, .closing:
                return .ignore
            case .settling(.minimize, committed: true):
                // Already docking.
                return .ignore
            case .settling(.minimize, committed: false), .tracking(.minimize, _):
                // A committed minimize lands mini (done); a cancelled one (or
                // still-tracking gesture) bounces back to its steady origin:
                // dock once it lands.
                return .deferIntent(.minimizeToMini)
            case .tracking, .settling, .awaitingAnchor:
                // A restore/fullscreen morph or anchor wait is
                // running: dock once it lands at a steady phase.
                return .deferIntent(.minimizeToMini)
            }
        }
    }

    /// Records a new intent (newest wins) and returns what to do now.
    @discardableResult
    public mutating func record(_ intent: PlayerRouteIntent,
                                in phase: PlayerPresentationPhase) -> PlayerRouteIntentAction {
        let action = Self.action(for: intent, in: phase)
        if case .deferIntent(let pendingIntent) = action {
            pending = pendingIntent
        } else {
            pending = nil
        }
        return action
    }

    /// Consumes the pending intent for a newly reached `phase`. Must be called
    /// after every model event/output (the controller calls it in `publish`).
    @discardableResult
    public mutating func consume(in phase: PlayerPresentationPhase) -> PlayerRouteIntentConsume {
        guard let pending else { return .none }
        switch pending {
        case .restoreInline:
            switch phase {
            case .mini:
                self.pending = nil
                return .beginRestore
            case .inline, .fullscreen, .hidden:
                // Already showing on the player route (or nothing to show).
                self.pending = nil
                return .clear
            default:
                return .wait
            }
        case .minimizeToMini:
            switch phase {
            case .inline, .fullscreen:
                self.pending = nil
                return .beginMinimize
            case .mini:
                // Dock completed.
                self.pending = nil
                return .clear
            case .hidden:
                self.pending = nil
                return .attachFallbackThenMinimize
            default:
                return .wait
            }
        }
    }

    /// Drops any pending intent (stop/hide/close/reset paths).
    public mutating func clear() {
        pending = nil
    }
}

/// What the controller should do with a measured anchor rect.
public enum AnchorMeasurementDisposition: Sendable, Equatable {
    /// Phase matches the anchor's role: store it and feed the model.
    case storeAndFeed
    /// Remember only (model hidden, not yet activated); do not touch the model.
    case storeOnly
    /// Ignore: late measurement from a departing page, or a role the model is
    /// neither presenting nor awaiting.
    case ignore
}

/// Phase gate for measured anchors (fixes anchors being repopulated by a
/// departing page after `minimize()` cleared them).
public enum PlayerAnchorStorePolicy {
    public static func disposition(phase: PlayerPresentationPhase,
                                   role: AnchorRole) -> AnchorMeasurementDisposition {
        switch (phase, role) {
        case (.inline, .inline), (.awaitingAnchor(.inline), .inline):
            return .storeAndFeed
        case (.hidden, _):
            // Layout can run before `activate()`: remember the measurement for
            // the imminent activation; the model ignores anchor events while
            // hidden.
            return .storeOnly
        default:
            // `.mini`, `.fullscreen`, flights, tracking, closing, awaiting
            // another role: never store (a late measure must not repopulate a
            // cleared anchor).
            return .ignore
        }
    }
}

/// Pointer hit gating for the stage surface container itself. The surface
/// never accepts hits in inline (page chrome + scrolling underneath
/// must receive events), during minimize flights (the page has returned
/// beneath the departing surface, which must not swallow clicks), or while
/// hidden/closing. Mini and restore flights follow the mini gate from the
/// output's opacity-derived hit-testing.
public enum PlayerSurfaceHitPolicy {
    public static func acceptsPointerEvents(_ output: PlayerPresentationOutput) -> Bool {
        switch output.phase {
        case .mini:
            return output.hitTesting.isMiniHittable
        case .fullscreen:
            return output.hitTesting.isFullscreenBackdropHittable
                || output.hitTesting.isFullscreenChromeHittable
        case .awaitingAnchor:
            // Follow the output: a restore waiting for its inline anchor holds
            // the docked mini appearance (mini gate live); a fullscreen return
            // waiting for its anchor keeps the fullscreen gates; a hidden
            // activation has no chrome yet and stays transparent.
            return output.hitTesting.isMiniHittable
                || output.hitTesting.isFullscreenBackdropHittable
                || output.hitTesting.isFullscreenChromeHittable
        case .tracking(let kind, _), .settling(let kind, _):
            switch kind {
            case .restore:
                // Restoring: follow the output — the mini gate is live only
                // while the mini chrome is still visible (surface near dock).
                return output.hitTesting.isMiniHittable
            case .minimize:
                // The page is underneath and live: never swallow its clicks.
                return false
            case .fullscreen:
                return output.hitTesting.isFullscreenBackdropHittable
                    || output.hitTesting.isFullscreenChromeHittable
            case .close:
                return false
            }
        case .inline, .closing, .hidden:
            return false
        }
    }
}
