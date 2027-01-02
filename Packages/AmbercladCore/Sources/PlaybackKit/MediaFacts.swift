import Foundation
import PlexKit

/// Pure projection of Plex metadata into the media facts the planner and
/// badges reason about. Tolerant of absent fields (absent = unknown, never a
/// guessed Dolby Vision claim).
public struct ExpectedMediaFacts: Sendable, Equatable {
    public enum DolbyVisionProfileKind: Sendable, Equatable {
        case none
        case profile5
        case profile7(enhancement: EnhancementLayer)
        case profile81
        case profile82
        case profile84
        case profile10
        case unknown(Int)

        public var isDolbyVision: Bool {
            if case .none = self { return false }
            return true
        }

        public var isProfile7: Bool {
            if case .profile7 = self { return true }
            return false
        }

        public var label: String {
            switch self {
            case .none: return "None"
            case .profile5: return "Profile 5"
            case .profile7(let enhancement):
                switch enhancement {
                case .mel: return "Profile 7 (MEL)"
                case .fel: return "Profile 7 (FEL)"
                case .unknown: return "Profile 7"
                }
            case .profile81: return "Profile 8.1"
            case .profile82: return "Profile 8.2"
            case .profile84: return "Profile 8.4"
            case .profile10: return "Profile 10"
            case .unknown(let number): return number == 0 ? "Profile unknown" : "Profile \(number)"
            }
        }
    }

    public enum EnhancementLayer: Sendable, Equatable {
        case unknown
        case mel
        case fel
    }

    public enum DynamicRange: String, Sendable, Equatable {
        case unknown
        case sdr
        case hdr10
        case hdr10Plus
        case hlg
        case dolbyVision
    }

    public var container: String?
    public var videoCodec: String?
    public var width: Int?
    public var height: Int?
    public var bitDepth: Int?
    public var videoProfile: String?
    public var videoFrameRate: String?
    /// Plex media-level resolution label ("4k", "1080", "720", …); preferred
    /// over decoded height when present (4K scope films have heights < 2160).
    public var videoResolution: String?
    public var dynamicRange: DynamicRange
    public var colorTrc: String?
    public var dvProfile: DolbyVisionProfileKind
    public var elPresent: Bool
    public var audioCodec: String?
    public var audioChannels: Int?
    public var audioProfile: String?
    public var audioChannelLayout: String?
    public var partSize: Int64?
    public var partKey: String?

    public init(container: String? = nil, videoCodec: String? = nil, width: Int? = nil, height: Int? = nil,
                bitDepth: Int? = nil, videoProfile: String? = nil, videoFrameRate: String? = nil,
                videoResolution: String? = nil,
                dynamicRange: DynamicRange = .unknown, colorTrc: String? = nil,
                dvProfile: DolbyVisionProfileKind = .none, elPresent: Bool = false,
                audioCodec: String? = nil, audioChannels: Int? = nil, audioProfile: String? = nil,
                audioChannelLayout: String? = nil, partSize: Int64? = nil, partKey: String? = nil) {
        self.container = container
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.bitDepth = bitDepth
        self.videoProfile = videoProfile
        self.videoFrameRate = videoFrameRate
        self.videoResolution = videoResolution
        self.dynamicRange = dynamicRange
        self.colorTrc = colorTrc
        self.dvProfile = dvProfile
        self.elPresent = elPresent
        self.audioCodec = audioCodec
        self.audioChannels = audioChannels
        self.audioProfile = audioProfile
        self.audioChannelLayout = audioChannelLayout
        self.partSize = partSize
        self.partKey = partKey
    }

    public var isDolbyVision: Bool { dvProfile.isDolbyVision }
    public var isHDR: Bool {
        switch dynamicRange {
        case .hdr10, .hdr10Plus, .hlg, .dolbyVision: return true
        case .sdr, .unknown: return false
        }
    }
    public var isEAC3JOC: Bool {
        guard audioCodec?.lowercased() == "eac3" || audioCodec?.lowercased() == "e-ac-3" else { return false }
        let profile = (audioProfile ?? "").lowercased()
        let layout = (audioChannelLayout ?? "").lowercased()
        return profile.contains("joc") || profile.contains("atmos") || layout.contains("joc")
            || profile.contains("dolby digital plus + dolby atmos")
    }
    public var isTrueHD: Bool {
        (audioCodec ?? "").lowercased() == "truehd"
    }
    public var isTrueHDAtmos: Bool {
        guard isTrueHD else { return false }
        let profile = (audioProfile ?? "").lowercased()
        return profile.contains("atmos")
    }
    public var isLosslessAudio: Bool {
        guard let codec = audioCodec?.lowercased() else { return false }
        return ["truehd", "dts", "dts-hd", "flac", "alac", "pcm", "lpcm"].contains(codec)
    }

    public var resolutionLabel: String? {
        // Prefer Plex's media-level resolution label: scope 4K masters
        // (e.g. 3840×1594) are "4k" even though height < 2160.
        if let raw = videoResolution?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty {
            switch raw {
            case "4k", "uhd", "2160": return "4K"
            case "1440": return "1440p"
            case "1080": return "1080p"
            case "720": return "720p"
            case "480", "sd": return "SD"
            default: break
            }
        }
        if let height {
            if height >= 2160 { return "4K" }
            if height >= 1440 { return "1440p" }
            if height >= 1080 { return "1080p" }
            if height >= 720 { return "720p" }
        }
        guard let width, let height else { return nil }
        return "\(width)×\(height)"
    }

    /// Projects `PlexMetadata` + the selected `Media`/`Part`. `mediaIndex` and
    /// `partIndex` clamp into the available entries (first when absent).
    public static func project(_ item: PlexMetadata, mediaIndex: Int = 0, partIndex: Int = 0) -> ExpectedMediaFacts {
        let media = item.media?.indices.contains(mediaIndex) == true
            ? item.media?[mediaIndex] : item.media?.first
        let part: PlexPart? = {
            guard let parts = media?.parts, !parts.isEmpty else { return nil }
            return parts.indices.contains(partIndex) ? parts[partIndex] : parts.first
        }()
        let partStreams = part?.streams ?? media?.streams ?? []
        let video = partStreams.first { ($0.streamType ?? 0) == 1 }
            ?? partStreams.first { $0.height != nil || $0.width != nil }
        let audio = partStreams.first { ($0.streamType ?? 0) == 2 && $0.selected == true }
            ?? partStreams.first { ($0.streamType ?? 0) == 2 }

        let dv = Self.dolbyVisionProfile(stream: video)
        let range = Self.dynamicRange(media: media, video: video, dv: dv)

        return ExpectedMediaFacts(
            container: part?.container ?? media?.container,
            videoCodec: media?.videoCodec ?? video?.codec,
            width: video?.width ?? media?.width,
            height: video?.height ?? media?.height,
            bitDepth: media?.videoBitDepth ?? video?.bitDepth,
            videoProfile: media?.videoProfile ?? video?.profile,
            videoFrameRate: media?.videoFrameRate ?? video?.frameRate.map { String(format: "%g", $0) },
            videoResolution: media?.videoResolution,
            dynamicRange: range,
            colorTrc: video?.colorTrc,
            dvProfile: dv,
            elPresent: video?.DOVIELPresent == true,
            audioCodec: audio?.codec ?? media?.audioCodec,
            audioChannels: audio?.channels ?? media?.audioChannels,
            audioProfile: media?.audioProfile ?? audio?.profile,
            audioChannelLayout: audio?.audioChannelLayout,
            partSize: part?.size,
            partKey: part?.key
        )
    }

    static func dolbyVisionProfile(stream: PlexStream?) -> DolbyVisionProfileKind {
        guard let stream else { return .none }
        if stream.isDolbyVision {
            let number = stream.dolbyVisionProfile
            switch number {
            case 5: return .profile5
            case 7:
                // Plex does not expose the enhancement-layer type directly;
                // anything it does not tell us stays `.unknown` (conservative:
                // the P7 label keeps the FEL-residual note).
                let enhancement: EnhancementLayer
                switch stream.dolbyVisionEnhancementLayer {
                case .mel: enhancement = .mel
                case .fel: enhancement = .fel
                case .unknown: enhancement = .unknown
                }
                return .profile7(enhancement: enhancement)
            case 81: return .profile81
            case 82: return .profile82
            case 84: return .profile84
            case 10: return .profile10
            default:
                if let number { return .unknown(number) }
                return .unknown(0)
            }
        }
        // Some Plex agents omit DOVIPresent but set DOVIProfile; tolerate it.
        if let number = stream.DOVIProfile, number > 0 {
            return dolbyVisionProfile(stream: stream)
                .withFallback(profileNumber: number)
        }
        let text = (stream.displayTitle ?? "").lowercased()
        if text.contains("dolby vision") || text.contains("dovi") || text.contains("dv ") {
            return stream.dolbyVisionProfile.map { Self.kind(for: $0) } ?? .unknown(0)
        }
        return .none
    }

    private static func kind(for number: Int) -> DolbyVisionProfileKind {
        switch number {
        case 5: return .profile5
        case 7: return .profile7(enhancement: .unknown)
        case 8: return .profile81
        case 82: return .profile82
        case 10: return .profile10
        default: return .unknown(number)
        }
    }

    static func dynamicRange(media: PlexMedia?, video: PlexStream?, dv: DolbyVisionProfileKind) -> DynamicRange {
        if dv.isDolbyVision { return .dolbyVision }
        let raw = [media?.videoDynamicRangeType, media?.videoDynamicRange, video?.colorTrc, video?.displayTitle]
            .compactMap { $0?.lowercased() }.joined(separator: " ")
        if raw.contains("dovi") || raw.contains("dolby") || raw.contains("dvhe") || raw.contains("dvh1") {
            // A raw metadata mention without a parsed profile is still DV.
            return .dolbyVision
        }
        if raw.contains("hlg") || raw.contains("arib") { return .hlg }
        if raw.contains("hdr10+") || raw.contains("hdr10plus") || raw.contains("2094") { return .hdr10Plus }
        if raw.contains("hdr") || raw.contains("smpte2084") || raw.contains("pq") || raw.contains("bt2020") {
            return .hdr10
        }
        if raw.contains("sdr") || raw.contains("bt709") || raw.contains("bt.709") { return .sdr }
        return .unknown
    }
}

private extension ExpectedMediaFacts.DolbyVisionProfileKind {
    func withFallback(profileNumber: Int) -> ExpectedMediaFacts.DolbyVisionProfileKind {
        if isDolbyVision { return self }
        switch profileNumber {
        case 5: return .profile5
        case 7: return .profile7(enhancement: .unknown)
        case 8: return .profile81
        case 82: return .profile82
        case 10: return .profile10
        default: return .unknown(profileNumber)
        }
    }
}
