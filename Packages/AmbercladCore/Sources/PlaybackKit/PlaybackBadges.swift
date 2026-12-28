import Foundation
import PlexKit

/// Truthful badge computation from plan facts + engine-reported truth.
/// Hard rule: never claim "Dolby Vision" when the engine reports HDR10 / SDR.
public enum PlaybackBadges {
    public static func compute(plan: PlaybackPlan, engineFormat: EngineVideoFormat?,
                               route: EngineVideoRoute?, audioDelivery: EngineAudioDelivery?,
                               isPiP: Bool = false) -> [String] {
        var badges: [String] = []

        // MARK: Dynamic range / Dolby Vision (engine truth wins)
        let expected = plan.expected
        if let engineFormat {
            switch engineFormat {
            case .dolbyVision:
                if let p7 = plan.p7, p7.policy == .hdr10Base {
                    // The host explicitly asked for the HDR10 base layer, yet
                    // the engine reports Dolby Vision: report engine truth and
                    // say the request was not honoured (never hide it).
                    badges.append("Dolby Vision (HDR10 base-layer request not honoured by the engine)")
                } else if expected.isDolbyVision {
                    if case .profile7(let enhancement) = expected.dvProfile {
                        switch enhancement {
                        case .mel:
                            badges.append("Dolby Vision P8.1 (from P7 MEL — lossless)")
                        case .fel:
                            badges.append("Dolby Vision P8.1 (from P7; FEL residual dropped)")
                        case .unknown:
                            badges.append("Dolby Vision P8.1 (from P7; MEL lossless, FEL residual dropped)")
                        }
                    } else {
                        badges.append("Dolby Vision (\(expected.dvProfile.label))")
                    }
                } else {
                    // The engine reports Dolby Vision even though Plex metadata
                    // did not signal it: report engine truth, not a guess.
                    badges.append("Dolby Vision")
                }
            case .hdr10:
                if expected.isDolbyVision {
                    if let p7 = plan.p7, p7.policy == .hdr10Base {
                        // Intentional: the plan asked for the P7 HDR10 base layer.
                        badges.append("Dolby Vision P7 → HDR10 base layer (enhancement layer not used)")
                    } else {
                        // Unintentional HDR10 on a DV plan (engine/display could
                        // not present Dolby Vision).
                        badges.append("HDR10 fallback — Dolby Vision not presented")
                    }
                } else {
                    badges.append("HDR10")
                }
            case .hdr10Plus:
                if expected.isDolbyVision {
                    badges.append("HDR10+ fallback — Dolby Vision not presented")
                } else {
                    badges.append("HDR10+")
                }
            case .hlg:
                badges.append(expected.isDolbyVision ? "HLG fallback — Dolby Vision not presented" : "HLG")
            case .sdr:
                if expected.isDolbyVision {
                    badges.append("SDR fallback — Dolby Vision not presented")
                } else {
                    badges.append("SDR")
                }
            }
        } else if expected.isDolbyVision {
            // Before the engine reports a format, state only what the file is,
            // never that Dolby Vision is being presented.
            badges.append("Dolby Vision source (\(expected.dvProfile.label))")
        } else if let planned = plan.labels.dynamicRange {
            badges.append(planned)
        }

        // MARK: Source / route
        switch plan.load.source {
        case .originalPart:
            badges.append("Direct Play · Original")
        case .localFile:
            badges.append("Local File")
        case .plexDirect:
            badges.append("Plex Direct Stream · HLS")
        case .plexHLS:
            badges.append("Plex Transcode · HLS")
        }

        // MARK: Audio (engine delivery + source facts)
        if let audioBadge = audioBadge(plan: plan, delivery: audioDelivery) {
            badges.append(audioBadge)
        }

        // MARK: Conversion labels
        // Once the engine has reported the presented dynamic range, the badge
        // above already carries the full conversion truth (P8.1-from-P7,
        // HDR10-base, honoured/not-honoured). The planned labels only fill
        // the pre-report window; appending them alongside engine truth would
        // duplicate or contradict it.
        if engineFormat == nil {
            if let p7 = plan.p7 {
                badges.append(p7.label)
            } else if let conversion = plan.labels.conversion {
                badges.append(conversion)
            }
        }

        // MARK: Picture in Picture
        if isPiP {
            badges.append("Playing in Picture in Picture")
        }
        return dedupe(badges)
    }

    static func audioBadge(plan: PlaybackPlan, delivery: EngineAudioDelivery?) -> String? {
        let expected = plan.expected
        let codecName = displayCodec(expected.audioCodec)
        guard let delivery else { return nil }
        switch delivery {
        case .none:
            return nil
        case .noAudioInSource:
            return "No audio in source"
        case .streamCopy:
            if expected.isEAC3JOC { return "Dolby Atmos (E-AC-3 JOC)" }
            if expected.isTrueHD && expected.isTrueHDAtmos { return "Dolby Atmos (TrueHD)" }
            if let codecName { return "\(codecName) stream copy" }
            return nil
        case .bridged:
            if let codecName { return "\(codecName) bridged" }
            return "Audio bridged"
        case .decoded:
            if expected.isTrueHD {
                return expected.isTrueHDAtmos ? "TrueHD Atmos → PCM (objects not rendered)" : "TrueHD → PCM"
            }
            if let codecName { return "\(codecName) → PCM" }
            return "Decoded to PCM"
        case .droppedNoPipeline:
            return "No audio — video only"
        case .playerManaged:
            return nil
        }
    }

    static func displayCodec(_ codec: String?) -> String? {
        guard let raw = codec?.lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "truehd": return "TrueHD"
        case "eac3", "e-ac-3": return "E-AC-3"
        case "ac3": return "AC-3"
        case "dts": return "DTS"
        case "dtshd", "dts-hd": return "DTS-HD"
        case "aac": return "AAC"
        case "opus": return "Opus"
        case "flac": return "FLAC"
        case "alac": return "ALAC"
        case "pcm", "lpcm": return "PCM"
        case "mp3": return "MP3"
        case "vorbis": return "Vorbis"
        default: return raw.uppercased()
        }
    }

    private static func dedupe(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
