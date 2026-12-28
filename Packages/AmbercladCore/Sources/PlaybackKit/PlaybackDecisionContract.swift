import Foundation
import PlexKit

/// Pure decision-contract mapping lifted from the Phase 0b `amberprobe
/// decision` contract (verified live against PMS 1.43.6.11212, 2026-12-24).
///
/// Legacy verdicts are profile-sensitive: `1xxx` success, `2xxx` general /
/// `3xxx` direct-play errors (e.g. `3000` = no direct-play profile for this
/// container/codec), `4xxx` transcode errors, and `2000`/`2003` = "DoVi
/// (Profile 5) color space is not supported". MDE verdicts carry
/// `mdeDecisionCode` plus a `decision` attribute on `<Part>`.
///
/// The planner never sends Dolby Vision to a Plex video transcode: any
/// transcode verdict for a DV source becomes `.blocked(.dolbyVisionCannotTranscode)`.
public struct DecisionVerdict: Sendable, Equatable {
    public var directPlayCode: Int?
    public var directPlayText: String?
    public var transcodeCode: Int?
    public var transcodeText: String?
    public var generalCode: Int?
    public var generalText: String?
    public var mdeCode: Int?
    public var mdeText: String?
    public var partDecision: String?

    public init(directPlayCode: Int? = nil, directPlayText: String? = nil,
                transcodeCode: Int? = nil, transcodeText: String? = nil,
                generalCode: Int? = nil, generalText: String? = nil,
                mdeCode: Int? = nil, mdeText: String? = nil, partDecision: String? = nil) {
        self.directPlayCode = directPlayCode
        self.directPlayText = directPlayText
        self.transcodeCode = transcodeCode
        self.transcodeText = transcodeText
        self.generalCode = generalCode
        self.generalText = generalText
        self.mdeCode = mdeCode
        self.mdeText = mdeText
        self.partDecision = partDecision
    }

    public init(response: PlexDecisionResponse) {
        self.init(
            directPlayCode: response.directPlayCode,
            directPlayText: response.directPlayText,
            transcodeCode: response.transcodeCode,
            transcodeText: response.transcodeText,
            generalCode: response.generalCode,
            generalText: response.generalText,
            mdeCode: response.mdeCode,
            mdeText: response.mdeText,
            partDecision: response.partDecision
        )
    }

    public var mode: PlexDecisionMode {
        (mdeCode != nil || partDecision != nil) ? .mde : .legacy
    }
}

public enum DecisionOutcome: Sendable, Equatable {
    case directPlay
    case directStream
    case transcode
    case blocked(Block)
    case error(text: String)

    public enum Block: String, Sendable, Equatable {
        case dolbyVisionCannotTranscode

        public var message: String {
            switch self {
            case .dolbyVisionCannotTranscode:
                return "Dolby Vision cannot be transcoded by Plex — playing the original file instead."
            }
        }
    }

    public var label: String {
        switch self {
        case .directPlay: return "Direct play"
        case .directStream: return "Direct stream"
        case .transcode: return "Transcode"
        case .blocked(let block): return "Blocked — \(block.message)"
        case .error(let text): return "Error — \(text)"
        }
    }
}

public enum PlaybackDecisionContract {
    /// Pure evaluation: verdict + media facts → planner outcome.
    public static func evaluate(verdict: DecisionVerdict, facts: ExpectedMediaFacts) -> DecisionOutcome {
        if verdict.mode == .mde {
            return evaluateMDE(verdict: verdict, facts: facts)
        }
        return evaluateLegacy(verdict: verdict, facts: facts)
    }

    private static func evaluateMDE(verdict: DecisionVerdict, facts: ExpectedMediaFacts) -> DecisionOutcome {
        if let part = verdict.partDecision?.lowercased() {
            switch part {
            case "directplay", "direct_play", "direct play":
                return .directPlay
            case "directstream", "direct_stream", "direct stream":
                return .directStream
            case "transcode":
                return facts.isDolbyVision ? .blocked(.dolbyVisionCannotTranscode) : .transcode
            default:
                break
            }
        }
        if let code = verdict.mdeCode {
            if (1000...1999).contains(code) { return .directPlay }
            if code == 2000 || code == 2003 {
                return .blocked(.dolbyVisionCannotTranscode)
            }
            return .error(text: verdict.mdeText ?? codeText(code) ?? "Decision code \(code)")
        }
        return .error(text: verdict.partDecision ?? "Unrecognized decision response")
    }

    private static func evaluateLegacy(verdict: DecisionVerdict, facts: ExpectedMediaFacts) -> DecisionOutcome {
        let generalText = verdict.generalText
        if let general = verdict.generalCode {
            if general == 2000 || general == 2003 {
                // "DoVi (Profile 5) color space is not supported" — only
                // truthful for a DV source; otherwise surface the server text.
                if facts.isDolbyVision { return .blocked(.dolbyVisionCannotTranscode) }
                return .error(text: generalText ?? "Decision code \(general)")
            }
            if (2000...4999).contains(general) {
                return .error(text: generalText ?? "Decision code \(general)")
            }
        }
        if let directPlay = verdict.directPlayCode {
            if (1000...1999).contains(directPlay) { return .directPlay }
        }
        if let transcode = verdict.transcodeCode {
            if (1000...1999).contains(transcode) {
                return facts.isDolbyVision ? .blocked(.dolbyVisionCannotTranscode) : .transcode
            }
            return .error(text: verdict.transcodeText ?? "Decision code \(transcode)")
        }
        if let directPlay = verdict.directPlayCode {
            // A 3xxx direct-play code without a transcode verdict (e.g. 3000
            // "no direct-play profile") means the server offers no conversion.
            return .error(text: verdict.directPlayText ?? "Decision code \(directPlay)")
        }
        if let general = verdict.generalCode, (1000...1999).contains(general) {
            // General OK with no direct-play verdict: the profile must go
            // through conversion.
            return facts.isDolbyVision ? .blocked(.dolbyVisionCannotTranscode) : .transcode
        }
        return .error(text: "Decision response had no usable codes")
    }

    private static func codeText(_ code: Int) -> String? {
        switch code {
        case 1000: return "Direct play OK"
        case 1001: return "Conversion OK"
        case 2000, 2003: return "DoVi color space is not supported"
        case 3000: return "No direct-play profile"
        case 4005: return "No conversion profile found"
        default: return nil
        }
    }
}
