import Foundation
import PlexKit

/// One selectable media version/part of the current item for the player's
/// Version menu (Phase 5 Wave B Step 9). Pure description; never carries
/// tokens or URLs.
public struct PlaybackVersionOption: Sendable, Equatable, Identifiable, Hashable {
    public var mediaIndex: Int
    public var partIndex: Int
    public var title: String
    public var isDolbyVision: Bool
    public var isCurrent: Bool

    public var id: String { "\(mediaIndex)-\(partIndex)" }

    public init(mediaIndex: Int, partIndex: Int, title: String,
                isDolbyVision: Bool, isCurrent: Bool) {
        self.mediaIndex = mediaIndex
        self.partIndex = partIndex
        self.title = title
        self.isDolbyVision = isDolbyVision
        self.isCurrent = isCurrent
    }
}

/// Pure enumeration of an item's `Media`/`Part` versions and the launch
/// request that switches playback onto a selected one at a preserved
/// playhead. Dolby Vision policy stays with `PlaybackPlanner` (never a Plex
/// video transcode); this helper only chooses which original version to plan.
public enum PlaybackVersionListing {
    /// Every playable media/part pair in metadata order, with the active one
    /// flagged. Empty when the item exposes no parts.
    public static func options(item: PlexMetadata, currentMediaIndex: Int,
                               currentPartIndex: Int) -> [PlaybackVersionOption] {
        guard let mediaList = item.media, !mediaList.isEmpty else { return [] }
        var options: [PlaybackVersionOption] = []
        for (mediaIndex, media) in mediaList.enumerated() {
            guard let parts = media.parts, !parts.isEmpty else { continue }
            for (partIndex, part) in parts.enumerated() {
                let key = part.key?.trimmingCharacters(in: .whitespaces) ?? ""
                guard !key.isEmpty else { continue }
                let facts = ExpectedMediaFacts.project(item, mediaIndex: mediaIndex, partIndex: partIndex)
                options.append(PlaybackVersionOption(
                    mediaIndex: mediaIndex,
                    partIndex: partIndex,
                    title: title(for: media, facts: facts, partIndex: partIndex, partCount: parts.count),
                    isDolbyVision: facts.isDolbyVision,
                    isCurrent: mediaIndex == currentMediaIndex && partIndex == currentPartIndex
                ))
            }
        }
        return options
    }

    private static func title(for media: PlexMedia, facts: ExpectedMediaFacts,
                              partIndex: Int, partCount: Int) -> String {
        var pieces: [String] = []
        if let resolution = facts.resolutionLabel { pieces.append(resolution) }
        if let codec = facts.videoCodec?.trimmingCharacters(in: .whitespaces), !codec.isEmpty {
            pieces.append(codec.uppercased())
        }
        if let range = dynamicRangeText(facts) { pieces.append(range) }
        if let container = facts.container?.trimmingCharacters(in: .whitespaces), !container.isEmpty {
            pieces.append(container.uppercased())
        }
        if let bitrate = media.bitrate, bitrate > 0 {
            pieces.append(String(format: "%.1f Mbps", Double(bitrate) / 1_000_000))
        }
        if partCount > 1 { pieces.append("Part \(partIndex + 1)") }
        return pieces.isEmpty ? "Version" : pieces.joined(separator: " · ")
    }

    static func dynamicRangeText(_ facts: ExpectedMediaFacts) -> String? {
        switch facts.dynamicRange {
        case .dolbyVision:
            return facts.dvProfile == .none ? "Dolby Vision" : "Dolby Vision \(facts.dvProfile.label)"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .hlg: return "HLG"
        case .sdr: return "SDR"
        case .unknown: return nil
        }
    }

    /// A launch that selects `mediaIndex`/`partIndex` and resumes at the
    /// preserved playhead. Nil when the target media/part is missing or has
    /// no part key.
    public static func switchLaunch(ratingKey: String, item: PlexMetadata,
                                    mediaIndex: Int, partIndex: Int,
                                    playheadSeconds: Double) -> PlaybackLaunch? {
        guard let mediaList = item.media, mediaList.indices.contains(mediaIndex) else { return nil }
        let media = mediaList[mediaIndex]
        guard let parts = media.parts, parts.indices.contains(partIndex) else { return nil }
        let key = parts[partIndex].key?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !key.isEmpty else { return nil }
        let seconds = playheadSeconds.isFinite ? max(0, playheadSeconds) : 0
        return PlaybackLaunch(
            ratingKey: ratingKey,
            startFromBeginning: false,
            mediaIndex: mediaIndex,
            partIndex: partIndex,
            startAtMs: Int((seconds * 1000).rounded())
        )
    }
}
