import Foundation
import PlexKit

public enum PlaybackPlanningError: Error, LocalizedError, Equatable {
    case noPlayablePart(ratingKey: String)

    public var errorDescription: String? {
        switch self {
        case .noPlayablePart(let ratingKey):
            return "This item has no playable media file (ratingKey \(ratingKey))."
        }
    }
}

/// Pure planner: decides the primary `EngineLoadPlan`, ranked fallbacks,
/// warnings, and plan-time labels from Plex metadata + policy + an optional
/// Plex decision verdict. No engine types, no I/O.
public enum PlaybackPlanner {
    // MARK: - Entry points

    public static func plan(input: PlaybackPlanInput) throws -> PlaybackPlan {
        let item = input.item
        let settings = input.settings
        let launch = input.launch

        let mediaIndex = clamp(launch.mediaIndex ?? 0, count: item.media?.count ?? 0)
        let partIndex = clamp(launch.partIndex ?? 0, count: item.media?[safe: mediaIndex]?.parts?.count ?? 0)
        let facts = ExpectedMediaFacts.project(item, mediaIndex: mediaIndex, partIndex: partIndex)
        guard let partKey = facts.partKey, !partKey.isEmpty else {
            throw PlaybackPlanningError.noPlayablePart(ratingKey: item.ratingKey)
        }
        let headers = input.headers.isEmpty ? defaultHeaders(identity: input.identity, token: input.token) : input.headers
        let originalURL = resolve(partKey: partKey, baseURL: input.baseURL)
        let startPosition = startPosition(item: item, launch: launch)

        // Connection warnings apply to every plan built here.
        var baseWarnings: [PlaybackWarning] = []
        if input.relayConnection { baseWarnings.append(.relayConnection) }
        if input.remoteConnection { baseWarnings.append(.remoteConnection) }

        // P7 policy (only Profile 7 gets a conversion decision this phase).
        let p7 = p7Outcome(facts: facts, policy: settings.p7Policy)
        let share = EngineLoadPlan(
            source: .originalPart(originalURL),
            headers: headers,
            startPosition: startPosition,
            preferredAudioLanguages: settings.preferredAudioLanguages,
            preferredSubtitleLanguages: settings.preferredSubtitleLanguages,
            audioSourceStreamIndex: nil,
            warnings: baseWarnings + (p7?.warning.map { [$0] } ?? []),
            preferHDR10BaseLayer: p7?.preferHDR10BaseLayer ?? false
        )

        var decisionOutcome: DecisionOutcome? = input.decision
        var primary = share
        var warnings = share.warnings
        var fallbacks: [EngineLoadPlan] = []

        switch settings.sourcePolicy {
        case .originalOnly, .directOnly:
            primary = share
            fallbacks = rankedOriginalFallbacks(
                item: item, share: share, mediaIndex: mediaIndex, partIndex: partIndex,
                startPosition: startPosition, baseURL: input.baseURL, alternateBases: input.alternateBaseURLs,
                headers: headers, settings: settings, warnings: baseWarnings
            )

        case .allowPlexConversion:
            if facts.isDolbyVision {
                // Dolby Vision is never sent to a Plex video transcode.
                if let decision = input.decision {
                    switch decision {
                    case .transcode, .directStream:
                        decisionOutcome = .blocked(.dolbyVisionCannotTranscode)
                        warnings.append(.dolbyVisionNotTranscodable)
                    case .blocked(.dolbyVisionCannotTranscode):
                        warnings.append(.dolbyVisionNotTranscodable)
                    case .blocked, .directPlay, .error:
                        break
                    }
                }
                primary = share
            } else if let decision = input.decision {
                switch decision {
                case .transcode:
                    let hls = makeHLSPlan(
                        baseURL: input.baseURL, ratingKey: item.ratingKey, mediaIndex: mediaIndex,
                        partIndex: partIndex, startPosition: startPosition, headers: headers,
                        settings: settings, directPlay: false, directStream: false,
                        facts: facts, baseWarnings: baseWarnings,
                        extraWarnings: [.transcodeLosesHDR, .transcodeSessionUnverified]
                    )
                    primary = hls.plan
                    warnings = hls.warnings
                    fallbacks.append(share)
                case .directStream:
                    let hls = makeHLSPlan(
                        baseURL: input.baseURL, ratingKey: item.ratingKey, mediaIndex: mediaIndex,
                        partIndex: partIndex, startPosition: startPosition, headers: headers,
                        settings: settings, directPlay: false, directStream: true,
                        facts: facts, baseWarnings: baseWarnings,
                        extraWarnings: [.transcodeSessionUnverified]
                    )
                    primary = hls.plan
                    warnings = hls.warnings
                    fallbacks.append(share)
                case .directPlay:
                    primary = share
                case .blocked(.dolbyVisionCannotTranscode):
                    primary = share
                    warnings.append(.dolbyVisionNotTranscodable)
                case .blocked:
                    primary = share
                case .error:
                    primary = share
                    warnings.append(.decisionSkipped)
                }
            } else {
                // Allowed to convert, but no verdict was fetched: stay original.
                primary = share
                warnings.append(.decisionSkipped)
            }

            // Ranked original fallbacks first (alternate connections, then
            // alternate versions/parts).
            fallbacks.append(contentsOf: rankedOriginalFallbacks(
                item: item, share: share, mediaIndex: mediaIndex, partIndex: partIndex,
                startPosition: startPosition, baseURL: input.baseURL, alternateBases: input.alternateBaseURLs,
                headers: headers, settings: settings, warnings: baseWarnings
            ))
            // Non-DV Plex HLS stays a ranked fallback behind the experimental mode.
            if !facts.isDolbyVision {
                let hls = makeHLSPlan(
                    baseURL: input.baseURL, ratingKey: item.ratingKey, mediaIndex: mediaIndex,
                    partIndex: partIndex, startPosition: startPosition, headers: headers,
                    settings: settings, directPlay: false, directStream: true,
                    facts: facts, baseWarnings: baseWarnings,
                    extraWarnings: [.transcodeSessionUnverified]
                )
                fallbacks.append(hls.plan)
            }
        }

        // Deduplicate fallbacks against the primary and each other (same source URL).
        let primaryURL = primary.source.url.absoluteString
        var seen = Set<String>([primaryURL])
        fallbacks = fallbacks.filter { seen.insert($0.source.url.absoluteString).inserted }

        let labels = PlanLabels(
            source: primary.source.kindLabel,
            conversion: p7?.outcome.label,
            audio: plannedAudioLabel(facts),
            dynamicRange: dynamicRangeLabel(facts)
        )

        return PlaybackPlan(
            ratingKey: item.ratingKey,
            load: primary,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            expected: facts,
            p7: p7?.outcome,
            decision: decisionOutcome,
            warnings: dedupeWarnings(warnings),
            fallbacks: fallbacks,
            labels: labels
        )
    }

    /// Offline/local-file seam: a downloaded or user-picked file plays through
    /// the same engine path with empty headers and the user's language prefs.
    public static func localFile(url: URL, settings: PlaybackSettings = .verifiedDefault,
                                 startPosition: Double = 0) -> PlaybackPlan {
        let load = EngineLoadPlan(
            source: .localFile(url),
            headers: RedactedHeaders([:]),
            startPosition: max(0, startPosition),
            preferredAudioLanguages: settings.preferredAudioLanguages,
            preferredSubtitleLanguages: settings.preferredSubtitleLanguages
        )
        return PlaybackPlan(
            ratingKey: "",
            load: load,
            mediaIndex: 0,
            partIndex: 0,
            expected: ExpectedMediaFacts(),
            labels: PlanLabels(source: load.source.kindLabel)
        )
    }

    /// Offline download playback (Phase 6 PLAN §7 Step 8): the same engine
    /// path as the basic `localFile` seam, but the plan carries the
    /// snapshot's projected facts so the P7 policy, warnings and labels
    /// apply to local files exactly as they do to live originals. No
    /// fallbacks (offline has no alternate sources) and no headers (a local
    /// file needs no auth).
    ///
    /// - Parameter item: the snapshot item the facts were projected from
    ///   (`ExpectedMediaFacts.project(item:mediaIndex:partIndex:)`); carried
    ///   explicitly so the caller controls the media/part selection.
    /// - Parameter facts: that projection — drives P7 outcome, audio and
    ///   dynamic-range labels.
    public static func localFile(url: URL, settings: PlaybackSettings,
                                 startPosition: Double,
                                 item: PlexMetadata, facts: ExpectedMediaFacts,
                                 ratingKey: String, mediaIndex: Int, partIndex: Int) -> PlaybackPlan {
        let p7 = p7Outcome(facts: facts, policy: settings.p7Policy)
        let warnings: [PlaybackWarning] = p7?.warning.map { [$0] } ?? []
        let load = EngineLoadPlan(
            source: .localFile(url),
            headers: RedactedHeaders([:]),
            startPosition: max(0, startPosition),
            preferredAudioLanguages: settings.preferredAudioLanguages,
            preferredSubtitleLanguages: settings.preferredSubtitleLanguages,
            warnings: warnings,
            preferHDR10BaseLayer: p7?.preferHDR10BaseLayer ?? false
        )
        return PlaybackPlan(
            ratingKey: ratingKey,
            load: load,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            expected: facts,
            p7: p7?.outcome,
            decision: nil,
            warnings: dedupeWarnings(warnings),
            fallbacks: [],
            labels: PlanLabels(
                source: load.source.kindLabel,
                conversion: p7?.outcome.label,
                audio: plannedAudioLabel(facts),
                dynamicRange: dynamicRangeLabel(facts)
            )
        )
    }

    // MARK: - P7

    struct P7Result {
        var outcome: P7PolicyOutcome
        var warning: PlaybackWarning?
        var preferHDR10BaseLayer: Bool
    }

    static func p7Outcome(facts: ExpectedMediaFacts, policy: P7Policy) -> P7Result? {
        guard case .profile7(let enhancement) = facts.dvProfile else { return nil }
        switch policy {
        case .convertToP81:
            let felDropped: Bool
            switch enhancement {
            case .mel: felDropped = false
            case .fel, .unknown: felDropped = true
            }
            let label = felDropped
                ? "Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)"
                : "Dolby Vision P7 → P8.1 (MEL lossless)"
            let outcome = P7PolicyOutcome(policy: .convertToP81, route: .convertToP81,
                                          felDropped: felDropped, label: label)
            return P7Result(outcome: outcome, warning: .p7ConvertedToP81(felDropped: felDropped),
                            preferHDR10BaseLayer: false)
        case .hdr10Base:
            // AetherEngine's verified switch: LoadOptions.dolbyVisionHandling =
            // .baseLayerOnlyForProfile7 presents the HDR10 base layer of P7 and
            // leaves the Dolby Vision out of the container.
            let label = "HDR10 base layer — Dolby Vision enhancement layer not used"
            let outcome = P7PolicyOutcome(policy: .hdr10Base, route: .hdr10Base,
                                          felDropped: true, label: label)
            return P7Result(outcome: outcome, warning: .p7Hdr10BaseFallback,
                            preferHDR10BaseLayer: true)
        }
    }

    // MARK: - Labels

    static func plannedAudioLabel(_ facts: ExpectedMediaFacts) -> String? {
        if facts.isTrueHD {
            return facts.isTrueHDAtmos ? "TrueHD Atmos → PCM" : "TrueHD → PCM"
        }
        if facts.isEAC3JOC {
            return "Dolby Atmos (E-AC-3 JOC)"
        }
        if facts.isLosslessAudio, let codec = PlaybackBadges.displayCodec(facts.audioCodec) {
            return "\(codec) → PCM"
        }
        return nil
    }

    static func dynamicRangeLabel(_ facts: ExpectedMediaFacts) -> String? {
        switch facts.dynamicRange {
        case .dolbyVision:
            switch facts.dvProfile {
            case .profile5: return "Dolby Vision Profile 5"
            case .profile7: return "Dolby Vision Profile 7"
            case .profile81: return "Dolby Vision Profile 8.1"
            case .profile82: return "Dolby Vision Profile 8.2"
            case .profile84: return "Dolby Vision Profile 8.4"
            case .profile10: return "Dolby Vision Profile 10"
            case .unknown(let number):
                return number == 0 ? "Dolby Vision Profile unknown" : "Dolby Vision Profile \(number)"
            case .none: return "Dolby Vision"
            }
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        case .sdr: return "SDR"
        case .unknown: return nil
        }
    }

    // MARK: - Fallback builders

    private static func rankedOriginalFallbacks(
        item: PlexMetadata, share: EngineLoadPlan, mediaIndex: Int, partIndex: Int,
        startPosition: Double, baseURL: URL, alternateBases: [URL], headers: RedactedHeaders,
        settings: PlaybackSettings, warnings: [PlaybackWarning]
    ) -> [EngineLoadPlan] {
        var result: [EngineLoadPlan] = []
        // 1. Alternate connection base URLs, same source path.
        for base in alternateBases where base != baseURL {
            var plan = share
            plan.source = .originalPart(share.source.url.rebased(from: baseURL, to: base))
            result.append(plan)
        }
        // 2. Alternate versions / parts.
        result.append(contentsOf: alternateVersionPlans(
            item: item, mediaIndex: mediaIndex, partIndex: partIndex, startPosition: startPosition,
            baseURL: baseURL, headers: headers, settings: settings, warnings: warnings
        ))
        return result
    }

    private static func alternateVersionPlans(
        item: PlexMetadata, mediaIndex: Int, partIndex: Int, startPosition: Double,
        baseURL: URL, headers: RedactedHeaders, settings: PlaybackSettings, warnings: [PlaybackWarning]
    ) -> [EngineLoadPlan] {
        var result: [EngineLoadPlan] = []
        guard let mediaList = item.media else { return result }
        for (mIndex, media) in mediaList.enumerated() {
            guard let parts = media.parts, !parts.isEmpty else { continue }
            for (pIndex, part) in parts.enumerated() {
                guard mIndex != mediaIndex || pIndex != partIndex else { continue }
                guard let key = part.key, !key.isEmpty else { continue }
                // P7 policy is version-specific. Do not propagate the selected
                // version's P7 warning/base-layer choice to a different version.
                let alternateFacts = ExpectedMediaFacts.project(item, mediaIndex: mIndex,
                                                                partIndex: pIndex)
                let alternateP7 = p7Outcome(facts: alternateFacts, policy: settings.p7Policy)
                var alternateWarnings = warnings
                if let warning = alternateP7?.warning { alternateWarnings.append(warning) }
                result.append(EngineLoadPlan(
                    source: .originalPart(resolve(partKey: key, baseURL: baseURL)),
                    headers: headers,
                    startPosition: startPosition,
                    preferredAudioLanguages: settings.preferredAudioLanguages,
                    preferredSubtitleLanguages: settings.preferredSubtitleLanguages,
                    warnings: dedupeWarnings(alternateWarnings),
                    preferHDR10BaseLayer: alternateP7?.preferHDR10BaseLayer ?? false,
                    note: "Alternate version (media \(mIndex), part \(pIndex))"
                ))
            }
        }
        return result
    }

    // MARK: - HLS (experimental, non-DV only)

    private static func makeHLSPlan(
        baseURL: URL, ratingKey: String, mediaIndex: Int, partIndex: Int, startPosition: Double,
        headers: RedactedHeaders, settings: PlaybackSettings, directPlay: Bool, directStream: Bool,
        facts: ExpectedMediaFacts, baseWarnings: [PlaybackWarning], extraWarnings: [PlaybackWarning]
    ) -> (plan: EngineLoadPlan, warnings: [PlaybackWarning]) {
        let session = UUID()
        let url = PlexPlaybackRequestBuilder.transcodeStartURL(
            baseURL: baseURL, ratingKey: ratingKey, mediaIndex: mediaIndex, partIndex: partIndex,
            session: session, offsetSeconds: startPosition, location: settings.hlsLocation,
            directPlay: directPlay, directStream: directStream, hasMDE: true
        ) ?? baseURL.appendingPathComponent("video/:/transcode/universal/start.m3u8")
        var warnings = baseWarnings + extraWarnings
        if !directStream && facts.isHDR && !warnings.contains(.transcodeLosesHDR) {
            warnings.append(.transcodeLosesHDR)
        }
        let plan = EngineLoadPlan(
            source: directStream ? .plexDirect(url) : .plexHLS(url),
            headers: headers,
            startPosition: startPosition,
            preferredAudioLanguages: settings.preferredAudioLanguages,
            preferredSubtitleLanguages: settings.preferredSubtitleLanguages,
            warnings: warnings,
            transcodeSessionID: session,
            note: "Experimental Plex HLS source (requires live smoke)"
        )
        return (plan, dedupeWarnings(warnings))
    }

    // MARK: - Helpers

    static func defaultHeaders(identity: PlexIdentity, token: String) -> RedactedHeaders {
        var headers = identity.headers(token: token)
        headers["Accept"] = "*/*"
        return RedactedHeaders(headers)
    }

    static func resolve(partKey: String, baseURL: URL) -> URL {
        if let absolute = URL(string: partKey), absolute.scheme != nil { return absolute }
        if let resolved = URL(string: partKey, relativeTo: baseURL)?.absoluteURL { return resolved }
        return baseURL.appendingPathComponent(partKey)
    }

    public static func startPosition(item: PlexMetadata, launch: PlaybackLaunch) -> Double {
        if launch.startFromBeginning { return 0 }
        // `startAtMs` is an explicit start coordinate, including zero. A
        // version switch at the playhead zero must not fall back to the item's
        // old server resume offset.
        if let ms = launch.startAtMs { return Double(max(0, ms)) / 1000 }
        guard let offset = item.viewOffset, offset > 0 else { return 0 }
        if let duration = item.duration, duration > 0, offset >= duration { return 0 }
        return Double(offset) / 1000
    }

    private static func clamp(_ index: Int, count: Int) -> Int {
        guard count > 0, index >= 0, index < count else { return 0 }
        return index
    }

    private static func dedupeWarnings(_ warnings: [PlaybackWarning]) -> [PlaybackWarning] {
        var seen = Set<PlaybackWarning>()
        return warnings.filter { seen.insert($0).inserted }
    }
}

private extension PlaybackSource {
    var isOriginalPart: Bool {
        if case .originalPart = self { return true }
        return false
    }
}

private extension URL {
    /// Same path/query on another connection base (scheme/host/port swap).
    func rebased(from oldBase: URL, to newBase: URL) -> URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.scheme = newBase.scheme ?? components.scheme
        components.host = newBase.host ?? components.host
        components.port = newBase.port ?? components.port
        return components.url ?? self
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
