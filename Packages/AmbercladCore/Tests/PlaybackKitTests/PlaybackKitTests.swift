import XCTest
@testable import PlaybackKit
@testable import PlexKit

final class PlaybackKitTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PlaybackKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AmbercladCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // Amberclad root
    }

    private func data(_ relative: String) throws -> Data {
        let url = repoRoot.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("fixture missing: \(url.path)")
            throw PlexAPIError.decoding("missing \(relative)")
        }
        return try Data(contentsOf: url)
    }

    private func item(_ fixture: String) throws -> PlexMetadata {
        let response = try PlexJSON.decode(PlexMetadataResponse.self, from: try data("docs/phase-0/fixtures/\(fixture)"))
        return try XCTUnwrap(response.container.metadata?.first)
    }

    private let identity = PlexIdentity(
        clientIdentifier: "test-client-id", productName: "Amberclad", productVersion: "0.1.0",
        platform: "Mac", platformVersion: "26.4", deviceName: "Test Mac", deviceVendor: "Apple"
    )
    private let token = "tok-secret-XYZ-987"
    private let baseURL = URL(string: "https://172-16-0-1.test.plex.direct:32400")!

    private func input(item: PlexMetadata, startFromBeginning: Bool = false,
                       settings: PlaybackSettings = .verifiedDefault,
                       decision: DecisionOutcome? = nil,
                       alternateBaseURLs: [URL] = [],
                       relay: Bool = false, remote: Bool = false) -> PlaybackPlanInput {
        PlaybackPlanInput(item: item, baseURL: baseURL, headers: RedactedHeaders([:]),
                          identity: identity, token: token,
                          launch: PlaybackLaunch(ratingKey: item.ratingKey, startFromBeginning: startFromBeginning),
                          settings: settings, relayConnection: relay, remoteConnection: remote,
                          decision: decision, alternateBaseURLs: alternateBaseURLs)
    }

    // MARK: - Fixture plans

    func testRayGunnDefaultPlanOriginalOnly() throws {
        let ray = try item("item-ray-gunn.json")
        let plan = try PlaybackPlanner.plan(input: input(item: ray))
        XCTAssertEqual(plan.ratingKey, "20082")
        XCTAssertEqual(plan.mediaIndex, 0)
        XCTAssertEqual(plan.partIndex, 0)
        guard case .originalPart(let url) = plan.load.source else {
            return XCTFail("Ray Gunn must load the original part, got \(plan.load.source)")
        }
        XCTAssertEqual(url.host, "172-16-0-1.test.plex.direct")
        XCTAssertEqual(url.path, "/library/parts/26594/1797724200/file.mkv")
        XCTAssertNil(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(plan.load.startPosition, 138.348, accuracy: 0.001)
        XCTAssertEqual(plan.load.headers.count, 11)
        XCTAssertEqual(plan.load.headers.forTransport()["X-Plex-Token"], token)
        XCTAssertEqual(plan.load.headers.forTransport()["Accept"], "*/*")
        XCTAssertFalse(plan.load.headers.description.contains(token))
        XCTAssertNil(plan.p7)
        XCTAssertNil(plan.decision)
        XCTAssertTrue(plan.decision == nil, "original-only never calls decision")
        XCTAssertEqual(plan.fallbacks.count, 0)

        let facts = plan.expected
        XCTAssertEqual(facts.container, "mkv")
        XCTAssertEqual(facts.videoCodec, "hevc")
        XCTAssertEqual(facts.bitDepth, 10)
        XCTAssertEqual(facts.height, 1594)
        XCTAssertEqual(facts.resolutionLabel, "4K")
        XCTAssertEqual(facts.dynamicRange, .hdr10)
        XCTAssertEqual(facts.dvProfile, .none)
        XCTAssertFalse(facts.isDolbyVision)
        XCTAssertEqual(facts.audioCodec, "aac")
        XCTAssertEqual(facts.audioChannels, 6)
        XCTAssertFalse(facts.isEAC3JOC)
        XCTAssertFalse(facts.isTrueHD)
        XCTAssertEqual(plan.labels.dynamicRange, "HDR10")
        XCTAssertEqual(plan.labels.source, "Original part")
        XCTAssertNil(plan.labels.audio)
        XCTAssertFalse(plan.warnings.contains(.decisionSkipped))
        XCTAssertEqual(plan.load.preferHDR10BaseLayer, false)
        XCTAssertNil(plan.load.transcodeSessionID)
    }

    func testInterstellarAV1PGSFixture() throws {
        let item = try item("item-interstellar.json")
        let plan = try PlaybackPlanner.plan(input: input(item: item))
        XCTAssertEqual(plan.expected.videoCodec, "av1")
        XCTAssertEqual(plan.expected.dynamicRange, .hdr10)
        XCTAssertEqual(plan.expected.bitDepth, 10)
        XCTAssertEqual(plan.expected.audioCodec, "opus")
        XCTAssertEqual(plan.load.startPosition, 4502.0, accuracy: 0.001)
        XCTAssertEqual(plan.load.source.url.path, "/library/parts/2347/1788393746/file.mkv")
        XCTAssertEqual(plan.labels.dynamicRange, "HDR10")
        let markers = PlaybackMarkers.markers(from: item)
        XCTAssertEqual(markers.first?.kind, .credits)
        XCTAssertEqual(markers.first?.startMs, 9841804)
    }

    func testCloneWarsVC1TrueHDPlan() throws {
        let item = try item("item-clone-wars.json")
        let plan = try PlaybackPlanner.plan(input: input(item: item))
        XCTAssertEqual(plan.expected.videoCodec, "vc1")
        XCTAssertEqual(plan.expected.audioCodec, "truehd")
        XCTAssertTrue(plan.expected.isTrueHD)
        XCTAssertTrue(plan.expected.isLosslessAudio)
        XCTAssertFalse(plan.expected.isEAC3JOC)
        XCTAssertEqual(plan.expected.dynamicRange, .sdr)
        XCTAssertEqual(plan.labels.audio, "TrueHD → PCM")
        XCTAssertEqual(plan.load.startPosition, 195.852, accuracy: 0.001)
        XCTAssertEqual(PlaybackMarkers.markers(from: item).first?.startMs, 5639068)
        XCTAssertEqual(PlaybackMarkers.chapters(from: item).count, 46)
        XCTAssertEqual(PlanLabels(source: "Original part", audio: plan.labels.audio).audio, "TrueHD → PCM")
    }

    func testCrossingEpisodeResumeMarkersChapters() throws {
        let episode = try item("episode-crossing.json")
        let plan = try PlaybackPlanner.plan(input: input(item: episode))
        XCTAssertEqual(plan.load.startPosition, 1082.0, accuracy: 0.001)
        let markers = PlaybackMarkers.markers(from: episode)
        XCTAssertEqual(markers.map(\.kind), [.intro, .credits], "sorted by start offset, not id")
        XCTAssertEqual(markers[0].startMs, 60414)
        XCTAssertEqual(markers[0].endMs, 145183)
        XCTAssertEqual(markers[1].startMs, 2518251)
        XCTAssertEqual(PlaybackMarkers.activeMarker(atMs: 70000, in: markers)?.kind, .intro)
        XCTAssertNil(PlaybackMarkers.activeMarker(atMs: 200000, in: markers))
        XCTAssertEqual(PlaybackMarkers.skipTargetMs(for: markers[0], durationMs: 2573627), 145183)
        XCTAssertEqual(PlaybackMarkers.skipTargetMs(for: markers[1], durationMs: 2573627), 2573613)
        XCTAssertEqual(PlaybackMarkers.chapters(from: episode).count, 7)
        XCTAssertEqual(PlaybackMarkers.chapters(from: episode).first?.title, "Chapter 1")

        let fromBeginning = try PlaybackPlanner.plan(input: input(item: episode, startFromBeginning: true))
        XCTAssertEqual(fromBeginning.load.startPosition, 0)
    }

    func testMarkerToleranceForStartTimeFallback() {
        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"9","type":"episode","duration":100000,"Marker":[
          {"id":9,"type":"credits","startTimeOffset":90000,"endTimeOffset":100000,"final":true},
          {"id":9,"type":"intro","startTime":1000,"endTime":5000}
        ]}]}}
        """
        let item = try! PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8)).container.metadata!.first!
        let markers = PlaybackMarkers.markers(from: item)
        XCTAssertEqual(markers.count, 2)
        XCTAssertEqual(markers[0].kind, .intro, "startTime fallback, sorted by offset")
        XCTAssertEqual(markers[0].startMs, 1000)
        XCTAssertEqual(markers[1].startMs, 90000)
        XCTAssertTrue(markers[1].final)
    }

    // MARK: - Badges / labels truth table

    func testBadgesRayGunnLoopbackHDR10() throws {
        let plan = try PlaybackPlanner.plan(input: input(item: try item("item-ray-gunn.json")))
        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                            audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(badges.contains("HDR10"))
        XCTAssertTrue(badges.contains("Direct Play · Original"))
        XCTAssertFalse(badges.contains { $0.hasPrefix("Dolby Vision") }, "HDR10 must never claim Dolby Vision")
        XCTAssertFalse(badges.contains("Playing in Picture in Picture"))

        let pip = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                         audioDelivery: .streamCopy, isPiP: true)
        XCTAssertTrue(pip.contains("Playing in Picture in Picture"))
        let audio = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                           audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(audio.contains("AAC stream copy"))
    }

    func testBadgesCloneWarsSoftwareTrueHD() throws {
        let plan = try PlaybackPlanner.plan(input: input(item: try item("item-clone-wars.json")))
        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .sdr, route: .software,
                                            audioDelivery: .decoded, isPiP: false)
        XCTAssertTrue(badges.contains("SDR"))
        XCTAssertTrue(badges.contains("TrueHD → PCM"))
        XCTAssertTrue(badges.contains("Direct Play · Original"))
        let bridged = PlaybackBadges.compute(plan: plan, engineFormat: .sdr, route: .loopback,
                                             audioDelivery: .bridged, isPiP: false)
        XCTAssertTrue(bridged.contains("TrueHD bridged"))
        let dropped = PlaybackBadges.compute(plan: plan, engineFormat: .sdr, route: .loopback,
                                             audioDelivery: .droppedNoPipeline, isPiP: false)
        XCTAssertTrue(dropped.contains("No audio — video only"))
        let inter = try PlaybackPlanner.plan(input: input(item: try item("item-interstellar.json")))
        let interBridged = PlaybackBadges.compute(plan: inter, engineFormat: .hdr10, route: .loopback,
                                                  audioDelivery: .bridged, isPiP: false)
        XCTAssertTrue(interBridged.contains("Opus bridged"))
    }

    func testBadgesAtmosEAC3JOCStreamCopy() {
        let facts = ExpectedMediaFacts(container: "mkv", videoCodec: "hevc", width: 3840, height: 2160,
                                       bitDepth: 10, dynamicRange: .hdr10,
                                       audioCodec: "eac3", audioChannels: 6, audioProfile: "Dolby Digital Plus + Dolby Atmos",
                                       audioChannelLayout: "5.1(side)", partKey: "/library/parts/1/x.mkv")
        XCTAssertTrue(facts.isEAC3JOC)
        let plan = PlaybackPlan(ratingKey: "1", load: EngineLoadPlan(source: .originalPart(URL(string: "https://h/p")!),
                                                                     headers: RedactedHeaders()),
                                mediaIndex: 0, partIndex: 0, expected: facts,
                                labels: PlanLabels(source: "Original part", audio: "Dolby Atmos (E-AC-3 JOC)"))
        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                            audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(badges.contains("Dolby Atmos (E-AC-3 JOC)"))
    }

    // MARK: - Synthetic Dolby Vision facts

    private func dvItem(profile: Int, compatID: Int? = nil, elPresent: Bool? = nil,
                        codec: String = "hevc", audioCodec: String = "eac3") -> PlexMetadata {
        var stream: [String: Any] = [
            "streamType": 1, "codec": codec, "bitDepth": 10, "width": 3840, "height": 2160,
            "colorTrc": "smpte2084", "colorPrimaries": "bt2020", "colorSpace": "bt2020nc",
            "profile": "main 10", "displayTitle": "4K Dolby Vision",
            "DOVIPresent": true, "DOVIProfile": profile, "DOVIRPUPresent": true,
        ]
        if let compatID { stream["DOVIBLCompatID"] = compatID }
        if let elPresent { stream["DOVIELPresent"] = elPresent; stream["DOVIBLPresent"] = true }
        let audio: [String: Any] = [
            "streamType": 2, "codec": audioCodec, "channels": 6, "selected": true,
            "profile": "joc", "audioChannelLayout": "5.1(side)",
        ]
        let object: [String: Any] = [
            "ratingKey": "9001", "type": "movie", "title": "DV Synthetic", "duration": 7_200_000,
            "Media": [[
                "id": 1, "container": "mkv", "videoCodec": codec, "videoProfile": "main 10",
                "videoBitDepth": 10, "videoDynamicRangeType": "dolbyvision", "audioCodec": audioCodec,
                "audioChannels": 6, "audioProfile": "joc", "duration": 7_200_000,
                "Part": [[
                    "id": 1, "key": "/library/parts/1/999/file.mkv", "container": "mkv",
                    "duration": 7_200_000, "size": 1_000_000,
                    "Stream": [stream, audio],
                ]],
            ]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: ["MediaContainer": ["Metadata": [object]]])
        return try! PlexJSON.decode(PlexMetadataResponse.self, from: data).container.metadata!.first!
    }

    func testSyntheticDVProfilesAndLabels() throws {
        // P5
        let p5 = dvItem(profile: 5)
        let p5Plan = try PlaybackPlanner.plan(input: input(item: p5))
        XCTAssertEqual(p5Plan.expected.dvProfile, .profile5)
        XCTAssertTrue(p5Plan.expected.isDolbyVision)
        XCTAssertNil(p5Plan.p7, "only Profile 7 gets a P7 policy outcome")
        let p5DV = PlaybackBadges.compute(plan: p5Plan, engineFormat: .dolbyVision, route: .loopback,
                                          audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p5DV.contains("Dolby Vision (Profile 5)"))
        XCTAssertTrue(p5DV.contains("Dolby Atmos (E-AC-3 JOC)"), "E-AC-3 JOC stream copy")
        let p5HDR = PlaybackBadges.compute(plan: p5Plan, engineFormat: .hdr10, route: .loopback,
                                           audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p5HDR.contains("HDR10 fallback — Dolby Vision not presented"))
        XCTAssertFalse(p5HDR.contains { $0.hasPrefix("Dolby Vision") })
        let p5SDR = PlaybackBadges.compute(plan: p5Plan, engineFormat: .sdr, route: .loopback,
                                           audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p5SDR.contains("SDR fallback — Dolby Vision not presented"))
        XCTAssertFalse(p5SDR.contains { $0.hasPrefix("Dolby Vision") })

        // P8.1 and P8.4 (compat id splits the 8.x sub-profile)
        let p81Plan = try PlaybackPlanner.plan(input: input(item: dvItem(profile: 8, compatID: 1)))
        XCTAssertEqual(p81Plan.expected.dvProfile, .profile81)
        let p81Badges = PlaybackBadges.compute(plan: p81Plan, engineFormat: .dolbyVision, route: .loopback,
                                               audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p81Badges.contains("Dolby Vision (Profile 8.1)"))
        let p84Plan = try PlaybackPlanner.plan(input: input(item: dvItem(profile: 8, compatID: 4)))
        XCTAssertEqual(p84Plan.expected.dvProfile, .profile84)
        let p84Badges = PlaybackBadges.compute(plan: p84Plan, engineFormat: .dolbyVision, route: .loopback,
                                               audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p84Badges.contains("Dolby Vision (Profile 8.4)"))
        XCTAssertNil(p84Plan.p7)

        // P7 (Plex does not expose MEL/FEL → conservative FEL residual note)
        let p7 = dvItem(profile: 7, elPresent: true)
        let p7Plan = try PlaybackPlanner.plan(input: input(item: p7))
        XCTAssertEqual(p7Plan.expected.dvProfile, .profile7(enhancement: .unknown))
        let p7Outcome = try XCTUnwrap(p7Plan.p7)
        XCTAssertEqual(p7Outcome.route, .convertToP81)
        XCTAssertTrue(p7Outcome.felDropped)
        XCTAssertEqual(p7Outcome.label, "Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)")
        XCTAssertTrue(p7Plan.warnings.contains(.p7ConvertedToP81(felDropped: true)))
        XCTAssertEqual(p7Plan.load.preferHDR10BaseLayer, false)
        XCTAssertEqual(p7Plan.expected.dynamicRange, .dolbyVision)
        let p7Badges = PlaybackBadges.compute(plan: p7Plan, engineFormat: .dolbyVision, route: .loopback,
                                              audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p7Badges.contains("Dolby Vision P8.1 (from P7; MEL lossless, FEL residual dropped)"))
        XCTAssertFalse(p7Badges.contains { $0.hasPrefix("Dolby Vision (Profile 7)") })
        let p7HDR = PlaybackBadges.compute(plan: p7Plan, engineFormat: .hdr10, route: .loopback,
                                           audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(p7HDR.contains("HDR10 fallback — Dolby Vision not presented"))
        XCTAssertFalse(p7HDR.contains { $0.hasPrefix("Dolby Vision") })
        XCTAssertFalse(p7HDR.contains { $0.contains("Dolby Vision P8.1") }, "P8.1 badge only when engine reports DV")

        // Direct planner-level outcome checks for explicit MEL/FEL.
        let melFacts = ExpectedMediaFacts(dynamicRange: .dolbyVision, dvProfile: .profile7(enhancement: .mel))
        let felFacts = ExpectedMediaFacts(dynamicRange: .dolbyVision, dvProfile: .profile7(enhancement: .fel))
        XCTAssertEqual(PlaybackPlanner.p7Outcome(facts: melFacts, policy: .convertToP81)?.outcome.felDropped, false)
        XCTAssertEqual(PlaybackPlanner.p7Outcome(facts: melFacts, policy: .convertToP81)?.outcome.label,
                       "Dolby Vision P7 → P8.1 (MEL lossless)")
        XCTAssertEqual(PlaybackPlanner.p7Outcome(facts: felFacts, policy: .convertToP81)?.outcome.felDropped, true)
        XCTAssertEqual(PlaybackPlanner.p7Outcome(facts: felFacts, policy: .convertToP81)?.warning,
                       .p7ConvertedToP81(felDropped: true))
    }

    func testP7Hdr10BasePolicyUsesEngineSwitchLabel() throws {
        let p7 = dvItem(profile: 7, elPresent: true)
        var settings = PlaybackSettings.verifiedDefault
        settings.p7Policy = .hdr10Base
        let plan = try PlaybackPlanner.plan(input: input(item: p7, settings: settings))
        let p7Outcome = try XCTUnwrap(plan.p7)
        XCTAssertEqual(p7Outcome.policy, .hdr10Base)
        XCTAssertEqual(p7Outcome.route, .hdr10Base)
        XCTAssertEqual(p7Outcome.label, "HDR10 base layer — Dolby Vision enhancement layer not used")
        XCTAssertTrue(plan.load.preferHDR10BaseLayer)
        XCTAssertTrue(plan.warnings.contains(.p7Hdr10BaseFallback))
        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                            audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(badges.contains("Dolby Vision P7 → HDR10 base layer (enhancement layer not used)"),
                      "explicit .hdr10Base reads as intentional, not as a fallback")
        XCTAssertFalse(badges.contains("HDR10 fallback — Dolby Vision not presented"),
                       "fallback wording is reserved for unintentional HDR10 on a DV plan")
        XCTAssertFalse(badges.contains { $0.hasPrefix("Dolby Vision (") || $0.contains("P8.1") })
        let sdrBadges = PlaybackBadges.compute(plan: plan, engineFormat: .sdr, route: .loopback,
                                               audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(sdrBadges.contains("SDR fallback — Dolby Vision not presented"),
                      "engine reporting SDR against an HDR10 base-layer request is still a fallback")
        // Default policy keeps the unintentional-fallback wording.
        let defaultPlan = try PlaybackPlanner.plan(input: input(item: p7))
        let defaultBadges = PlaybackBadges.compute(plan: defaultPlan, engineFormat: .hdr10,
                                                   route: .loopback, audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(defaultBadges.contains("HDR10 fallback — Dolby Vision not presented"))
        XCTAssertFalse(defaultBadges.contains { $0.contains("HDR10 base layer") })
        // Not applicable to non-P7 DV.
        let p5 = dvItem(profile: 5)
        let p5Plan = try PlaybackPlanner.plan(input: input(item: p5, settings: settings))
        XCTAssertNil(p5Plan.p7)
        XCTAssertFalse(p5Plan.load.preferHDR10BaseLayer)
    }

    func testEngineReportedFormatKeepsSingleConversionTruth() throws {
        // Verifier m3: once the engine reports the presented format, the
        // dynamic-range badge already carries the full conversion truth — the
        // planned P7 label must not be appended beside it (duplication) or in
        // contradiction (e.g. "request not honoured" + "base layer not used").
        let p7 = dvItem(profile: 7, elPresent: true)
        let plan = try PlaybackPlanner.plan(input: input(item: p7))
        let dvBadges = PlaybackBadges.compute(plan: plan, engineFormat: .dolbyVision, route: .loopback,
                                              audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(dvBadges.contains("Dolby Vision P8.1 (from P7; MEL lossless, FEL residual dropped)"))
        XCTAssertFalse(dvBadges.contains { $0.hasPrefix("Dolby Vision P7 →") },
                       "planned P7 label must not duplicate engine-reported truth")

        var settings = PlaybackSettings.verifiedDefault
        settings.p7Policy = .hdr10Base
        let basePlan = try PlaybackPlanner.plan(input: input(item: p7, settings: settings))
        let notHonoured = PlaybackBadges.compute(plan: basePlan, engineFormat: .dolbyVision, route: .loopback,
                                                 audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(notHonoured.contains("Dolby Vision (HDR10 base-layer request not honoured by the engine)"))
        XCTAssertFalse(notHonoured.contains { $0.contains("enhancement layer not used") },
                       "contradictory base-layer label must not appear beside engine DV truth")

        // The pre-report window still shows the planned label.
        let preReport = PlaybackBadges.compute(plan: basePlan, engineFormat: nil, route: EngineVideoRoute.none,
                                               audioDelivery: nil, isPiP: false)
        XCTAssertTrue(preReport.contains(try XCTUnwrap(basePlan.p7).label))
    }

    // MARK: - Decision contract

    func testDecisionContractLegacyCodes() {
        let dv = ExpectedMediaFacts(dynamicRange: .dolbyVision, dvProfile: .profile5)
        let sdr = ExpectedMediaFacts(dynamicRange: .sdr)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(directPlayCode: 1000, transcodeCode: 1001, generalCode: 1001), facts: sdr),
            .directPlay)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(directPlayCode: 3000, transcodeCode: 1001,
                                     transcodeText: "Conversion OK", generalCode: 1001), facts: sdr),
            .transcode)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(directPlayCode: 3000, transcodeCode: 1001, generalCode: 1001), facts: dv),
            .blocked(.dolbyVisionCannotTranscode), "DV never transcodes")
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(generalCode: 2003, generalText: "DoVi (Profile 5) color space is not supported"), facts: dv),
            .blocked(.dolbyVisionCannotTranscode))
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(generalCode: 2003, generalText: "DoVi (Profile 5) color space is not supported"), facts: sdr),
            .error(text: "DoVi (Profile 5) color space is not supported"))
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(directPlayCode: 3000, transcodeCode: 4005,
                                     transcodeText: "No conversion profile found", generalCode: 1001), facts: sdr),
            .error(text: "No conversion profile found"))
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(generalCode: 2000), facts: dv),
            .blocked(.dolbyVisionCannotTranscode))
    }

    func testDecisionContractMDE() {
        let dv = ExpectedMediaFacts(dynamicRange: .dolbyVision, dvProfile: .profile81)
        let hdr = ExpectedMediaFacts(dynamicRange: .hdr10)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(mdeCode: 1000, mdeText: "Direct play OK.", partDecision: "directplay"), facts: hdr),
            .directPlay)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(partDecision: "directstream"), facts: hdr), .directStream)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(mdeCode: 1000, partDecision: "transcode"), facts: hdr), .transcode)
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(mdeCode: 1000, partDecision: "transcode"), facts: dv),
            .blocked(.dolbyVisionCannotTranscode))
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(mdeCode: 2000, mdeText: "DoVi not supported"), facts: hdr),
            .blocked(.dolbyVisionCannotTranscode), "2000/2003 are the DV color-space codes")
        XCTAssertEqual(PlaybackDecisionContract.evaluate(
            verdict: DecisionVerdict(mdeCode: 1000), facts: hdr), .directPlay)
    }

    // MARK: - Plex HLS mode (experimental, non-DV only)

    func testAllowPlexConversionTranscodeSelectsHLSForNonDV() throws {
        let ray = try item("item-ray-gunn.json")
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .allowPlexConversion
        let plan = try PlaybackPlanner.plan(input: input(item: ray, settings: settings, decision: .transcode))

        guard case .plexHLS(let url) = plan.load.source else {
            return XCTFail("expected Plex HLS source, got \(plan.load.source)")
        }
        XCTAssertEqual(plan.decision, .transcode)
        XCTAssertNotNil(plan.load.transcodeSessionID)
        XCTAssertTrue(plan.warnings.contains(.transcodeLosesHDR))
        XCTAssertTrue(plan.warnings.contains(.transcodeSessionUnverified))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path,
                       "/video/:/transcode/universal/start.m3u8")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery ?? ""
        XCTAssertTrue(query.contains("path=/library/metadata/20082"))
        XCTAssertTrue(query.contains("mediaIndex=0"))
        XCTAssertTrue(query.contains("partIndex=0"))
        XCTAssertTrue(query.contains("protocol=hls"))
        XCTAssertTrue(query.contains("session=\(plan.load.transcodeSessionID!.uuidString)"))
        XCTAssertTrue(query.contains("directPlay=0"))
        XCTAssertTrue(query.contains("directStream=0"))
        XCTAssertTrue(query.contains("offset=138"))
        XCTAssertFalse(query.contains(token))
        XCTAssertFalse(query.contains("X-Plex-Token"))
        XCTAssertEqual(plan.load.headers.forTransport()["X-Plex-Token"], token)
        // Original file stays the first-ranked fallback.
        XCTAssertEqual(plan.fallbacks.first?.source.url.path, "/library/parts/26594/1797724200/file.mkv")
        XCTAssertTrue(plan.labels.source.contains("Plex"))

        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .loopback,
                                            audioDelivery: .streamCopy, isPiP: false)
        XCTAssertTrue(badges.contains("Plex Transcode · HLS"))
        XCTAssertFalse(badges.contains("Direct Play · Original"))
        XCTAssertTrue(badges.contains("HDR10"))
        XCTAssertFalse(badges.contains { $0.hasPrefix("Dolby Vision") })

        // Direct stream → Plex direct HLS kind, no transcode loss warning.
        let direct = try PlaybackPlanner.plan(input: input(item: ray, settings: settings, decision: .directStream))
        guard case .plexDirect(let directURL) = direct.load.source else {
            return XCTFail("expected plexDirect")
        }
        XCTAssertEqual(URLComponents(url: directURL, resolvingAgainstBaseURL: false)?.path,
                       "/video/:/transcode/universal/start.m3u8")
        XCTAssertFalse(direct.warnings.contains(.transcodeLosesHDR))
        XCTAssertTrue(direct.warnings.contains(.transcodeSessionUnverified))
        XCTAssertNotNil(direct.load.transcodeSessionID)
    }

    func testAllowPlexConversionDirectPlayStaysOriginalWithHLSFallback() throws {
        let ray = try item("item-ray-gunn.json")
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .allowPlexConversion
        let plan = try PlaybackPlanner.plan(input: input(item: ray, settings: settings, decision: .directPlay))
        guard case .originalPart = plan.load.source else {
            return XCTFail("direct play must stay on the original part")
        }
        XCTAssertEqual(plan.decision, .directPlay)
        XCTAssertTrue(plan.fallbacks.contains {
            if case .plexDirect = $0.source { return true }
            if case .plexHLS = $0.source { return true }
            return false
        })
    }

    func testAllowPlexConversionDVNeverTranscodes() throws {
        let p5 = dvItem(profile: 5)
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .allowPlexConversion

        let plan = try PlaybackPlanner.plan(input: input(item: p5, settings: settings, decision: .transcode))
        guard case .originalPart = plan.load.source else {
            return XCTFail("DV must remain on the original part")
        }
        XCTAssertEqual(plan.decision, .blocked(.dolbyVisionCannotTranscode))
        XCTAssertTrue(plan.warnings.contains(.dolbyVisionNotTranscodable))
        for fallback in plan.fallbacks {
            XCTAssertFalse(fallback.source.url.path.contains("/video/:/transcode/universal/start"),
                           "DV plan must not carry an HLS transcode fallback")
        }

        let p7 = dvItem(profile: 7, elPresent: true)
        let p7Plan = try PlaybackPlanner.plan(input: input(item: p7, settings: settings, decision: .blocked(.dolbyVisionCannotTranscode)))
        XCTAssertEqual(p7Plan.decision, .blocked(.dolbyVisionCannotTranscode))
        XCTAssertTrue(p7Plan.warnings.contains(.dolbyVisionNotTranscodable))
        guard case .originalPart = p7Plan.load.source else { return XCTFail("DV P7 original only") }

        // Direct-play verdict on DV is allowed (still the original part).
        let p8 = dvItem(profile: 8, compatID: 1)
        let p8Plan = try PlaybackPlanner.plan(input: input(item: p8, settings: settings, decision: .directPlay))
        XCTAssertEqual(p8Plan.decision, .directPlay)
        guard case .originalPart = p8Plan.load.source else { return XCTFail("DV direct play original") }
    }

    func testAllowPlexConversionWithoutDecisionSkipsDecision() throws {
        let ray = try item("item-ray-gunn.json")
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .allowPlexConversion
        let plan = try PlaybackPlanner.plan(input: input(item: ray, settings: settings, decision: nil))
        guard case .originalPart = plan.load.source else { return XCTFail("no verdict → original") }
        XCTAssertTrue(plan.warnings.contains(.decisionSkipped))
        XCTAssertTrue(plan.fallbacks.contains {
            if case .plexDirect = $0.source { return true }
            return false
        })
    }

    // MARK: - Fallbacks / connection warnings / local file

    func testAlternateConnectionFallbackRebasesHost() throws {
        let ray = try item("item-ray-gunn.json")
        let backup = URL(string: "https://172-17-0-1.test.plex.direct:32400")!
        let plan = try PlaybackPlanner.plan(input: input(item: ray, alternateBaseURLs: [backup]))
        XCTAssertEqual(plan.fallbacks.count, 1)
        let fallback = try XCTUnwrap(plan.fallbacks.first)
        XCTAssertEqual(fallback.source.url.host, "172-17-0-1.test.plex.direct")
        XCTAssertEqual(fallback.source.url.path, "/library/parts/26594/1797724200/file.mkv")

        let connectionPlan = try PlaybackPlanner.plan(input: input(item: ray, relay: true, remote: true))
        XCTAssertTrue(connectionPlan.warnings.contains(.relayConnection))
        XCTAssertTrue(connectionPlan.warnings.contains(.remoteConnection))
        XCTAssertEqual(connectionPlan.load.warnings, connectionPlan.warnings)
    }

    func testAlternateVersionFallback() throws {
        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"77","type":"movie","duration":600000,"Media":[
          {"id":1,"container":"mkv","videoCodec":"hevc","Part":[{"id":1,"key":"/library/parts/1/a/file.mkv","container":"mkv","duration":600000}]},
          {"id":2,"container":"mp4","videoCodec":"h264","Part":[{"id":2,"key":"/library/parts/2/b/file.mp4","container":"mp4","duration":600000}]}
        ]}]}}
        """
        let item = try XCTUnwrap(try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8)).container.metadata?.first)
        let plan = try PlaybackPlanner.plan(input: input(item: item))
        XCTAssertEqual(plan.load.source.url.path, "/library/parts/1/a/file.mkv")
        XCTAssertEqual(plan.fallbacks.count, 1)
        XCTAssertEqual(plan.fallbacks.first?.source.url.path, "/library/parts/2/b/file.mp4")
        XCTAssertTrue(plan.fallbacks.first?.note?.contains("Alternate version") ?? false)
    }

    func testMissingMediaThrowsNoPlayablePart() throws {
        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"55","type":"show","title":"No Media"}]}}
        """
        let item = try XCTUnwrap(try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8)).container.metadata?.first)
        XCTAssertThrowsError(try PlaybackPlanner.plan(input: input(item: item))) { error in
            XCTAssertEqual(error as? PlaybackPlanningError, .noPlayablePart(ratingKey: "55"))
        }
    }

    func testLocalFilePlanUsesEmptyHeadersAndPrefs() {
        var settings = PlaybackSettings.verifiedDefault
        settings.preferredAudioLanguages = ["eng", "jpn"]
        settings.preferredSubtitleLanguages = ["eng"]
        let url = URL(fileURLWithPath: "/Users/test/Downloads/Ray Gunn.mkv")
        let plan = PlaybackPlanner.localFile(url: url, settings: settings, startPosition: 42.5)
        guard case .localFile(let plannedURL) = plan.load.source else {
            return XCTFail("expected local file source")
        }
        XCTAssertEqual(plannedURL, url)
        XCTAssertTrue(plan.load.headers.forTransport().isEmpty)
        XCTAssertEqual(plan.load.headers.count, 0)
        XCTAssertEqual(plan.load.headers.description, "<redacted: 0 headers>")
        XCTAssertEqual(plan.load.startPosition, 42.5)
        XCTAssertEqual(plan.load.preferredAudioLanguages, ["eng", "jpn"])
        XCTAssertEqual(plan.load.preferredSubtitleLanguages, ["eng"])
        let badges = PlaybackBadges.compute(plan: plan, engineFormat: .hdr10, route: .software,
                                            audioDelivery: .decoded, isPiP: false)
        XCTAssertTrue(badges.contains("Local File"))
    }

    // MARK: - Offline download playback plan (Phase 6 Step 8)

    /// The download-playback `localFile` overload carries the snapshot's
    /// projected facts so the P7 policy, warnings and labels apply to local
    /// files exactly as they do to live originals — empty headers, no
    /// fallbacks, caller-controlled media/part selection.
    func testLocalFilePlanCarriesSnapshotFactsAndP7Outcome() throws {
        let item = dvItem(profile: 7, elPresent: true)
        let facts = ExpectedMediaFacts.project(item)
        var settings = PlaybackSettings.verifiedDefault
        settings.p7Policy = .convertToP81
        settings.preferredAudioLanguages = ["eng"]
        settings.preferredSubtitleLanguages = ["eng"]
        let url = URL(fileURLWithPath: "/Users/test/Downloads/DV Synthetic.mkv")
        let plan = PlaybackPlanner.localFile(url: url, settings: settings, startPosition: 61.5,
                                             item: item, facts: facts,
                                             ratingKey: item.ratingKey, mediaIndex: 0, partIndex: 0)
        guard case .localFile(let plannedURL) = plan.load.source else {
            return XCTFail("expected local file source")
        }
        XCTAssertEqual(plannedURL, url)
        XCTAssertEqual(plan.expected, facts, "the plan carries the snapshot's projected facts")
        XCTAssertEqual(plan.ratingKey, item.ratingKey)
        XCTAssertEqual(plan.mediaIndex, 0)
        XCTAssertEqual(plan.partIndex, 0)
        XCTAssertTrue(plan.load.headers.forTransport().isEmpty)
        XCTAssertEqual(plan.load.startPosition, 61.5)
        // P7 applies to local files exactly like live originals.
        let p7 = try XCTUnwrap(plan.p7)
        XCTAssertEqual(p7.label, "Dolby Vision P7 → P8.1 (MEL lossless; FEL residual dropped)")
        XCTAssertTrue(plan.load.warnings.contains(.p7ConvertedToP81(felDropped: true)))
        XCTAssertTrue(plan.warnings.contains(.p7ConvertedToP81(felDropped: true)))
        XCTAssertEqual(plan.labels.conversion, p7.label)
        XCTAssertEqual(plan.labels.dynamicRange, "Dolby Vision Profile 7")
        XCTAssertEqual(plan.labels.audio, "Dolby Atmos (E-AC-3 JOC)")
        XCTAssertTrue(plan.fallbacks.isEmpty, "offline has no alternate sources")
    }

    func testLocalFilePlanHdr10BasePolicyUsesEngineSwitch() throws {
        let item = dvItem(profile: 7, elPresent: true)
        let facts = ExpectedMediaFacts.project(item)
        var settings = PlaybackSettings.verifiedDefault
        settings.p7Policy = .hdr10Base
        let plan = PlaybackPlanner.localFile(url: URL(fileURLWithPath: "/tmp/dv.mkv"),
                                             settings: settings, startPosition: 0,
                                             item: item, facts: facts,
                                             ratingKey: item.ratingKey, mediaIndex: 0, partIndex: 0)
        XCTAssertTrue(plan.load.preferHDR10BaseLayer, "the HDR10-base switch reaches the engine load")
        XCTAssertEqual(plan.p7?.label, "HDR10 base layer — Dolby Vision enhancement layer not used")
        XCTAssertTrue(plan.warnings.contains(.p7Hdr10BaseFallback))
    }

    func testLocalFilePlanNonDVHasNoP7AndClampsPosition() throws {
        let json = """
        {"MediaContainer":{"Metadata":[{"ratingKey":"77","type":"movie","title":"SDR Synthetic","duration":600000,"Media":[
          {"id":1,"container":"mkv","videoCodec":"h264","videoDynamicRangeType":"sdr",
           "Part":[{"id":1,"key":"/library/parts/1/a/file.mkv","container":"mkv","duration":600000,"size":500000,
             "Stream":[{"streamType":1,"codec":"h264","width":1920,"height":1080,"colorTrc":"bt709"},
                       {"streamType":2,"codec":"aac","channels":2,"selected":true}]}]}]}]}}
        """
        let item = try XCTUnwrap(try PlexJSON.decode(PlexMetadataResponse.self, from: Data(json.utf8)).container.metadata?.first)
        let facts = ExpectedMediaFacts.project(item)
        let plan = PlaybackPlanner.localFile(url: URL(fileURLWithPath: "/tmp/sdr.mkv"),
                                             settings: .verifiedDefault, startPosition: -5,
                                             item: item, facts: facts,
                                             ratingKey: "77", mediaIndex: 0, partIndex: 0)
        XCTAssertNil(plan.p7, "non-DV never gets a P7 outcome")
        XCTAssertNil(plan.labels.conversion)
        XCTAssertNil(plan.labels.audio, "AAC is not a lossless/Atmos source")
        XCTAssertEqual(plan.labels.dynamicRange, "SDR")
        XCTAssertEqual(plan.load.startPosition, 0, "a negative start clamps to 0")
        XCTAssertTrue(plan.fallbacks.isEmpty)
        XCTAssertEqual(plan.load.headers.count, 0)
    }

    // MARK: - Token non-leak in every description form

    func testNoTokenInAnyPlanRepresentation() throws {
        let ray = try item("item-ray-gunn.json")
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .allowPlexConversion
        let hls = try PlaybackPlanner.plan(input: input(item: ray, settings: settings, decision: .transcode))
        let original = try PlaybackPlanner.plan(input: input(item: ray))
        let local = PlaybackPlanner.localFile(url: URL(fileURLWithPath: "/tmp/a.mkv"))

        for plan in [hls, original, local] {
            let texts: [String] = [
                String(describing: plan),
                String(reflecting: plan),
                String(describing: plan.load),
                String(reflecting: plan.load),
                String(describing: plan.load.headers),
                String(reflecting: plan.load.headers),
                "\(plan.load.headers)",
                String(reflecting: Mirror(reflecting: plan.load.headers)),
                String(reflecting: Mirror(reflecting: plan.load)),
                String(describing: plan.labels),
                "\(plan.labels)",
            ]
            for text in texts {
                XCTAssertFalse(text.contains(token), "token leaked: \(text)")
                XCTAssertFalse(text.lowercased().contains("x-plex-token\u{3d}"), "token header value printed: \(text)")
            }
            // URLs carry no token query either.
            XCTAssertFalse(plan.load.source.url.absoluteString.contains(token))
            XCTAssertNil(URLComponents(url: plan.load.source.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "X-Plex-Token" })
        }
        // Even a transport dictionary's description must not appear via plan descriptions.
        XCTAssertFalse("\(hls)".contains("X-Plex-Token"), "plan descriptions never include header names/values")
    }

    func testRedactedHeadersContract() {
        let headers = RedactedHeaders(["X-Plex-Token": token, "Accept": "*/*"])
        XCTAssertEqual(headers.count, 2)
        XCTAssertFalse(headers.isEmpty)
        XCTAssertEqual(headers.forTransport()["X-Plex-Token"], token)
        XCTAssertEqual(headers.description, "<redacted: 2 headers>")
        XCTAssertEqual(headers.debugDescription, "<redacted: 2 headers>")
        let dumped = String(reflecting: Mirror(reflecting: headers))
        XCTAssertFalse(dumped.contains(token))
        XCTAssertEqual(headers.headerNames, ["Accept", "X-Plex-Token"])
    }

    func testProfile82AndMissingProfileLabelsAreExplicit() throws {
        let plan = try PlaybackPlanner.plan(input: input(item: dvItem(profile: 8, compatID: 2)))
        XCTAssertEqual(plan.expected.dvProfile, .profile82)
        XCTAssertEqual(plan.labels.dynamicRange, "Dolby Vision Profile 8.2")
        XCTAssertEqual(ExpectedMediaFacts.DolbyVisionProfileKind.unknown(0).label, "Profile unknown")
    }

    func testVersionSwitchAtZeroUsesExplicitStartInsteadOfServerOffset() throws {
        var item = dvItem(profile: 7)
        item.viewOffset = 123_000
        let launch = PlaybackLaunch(ratingKey: item.ratingKey, startFromBeginning: false,
                                    mediaIndex: 0, partIndex: 0, startAtMs: 0)
        XCTAssertEqual(PlaybackPlanner.startPosition(item: item, launch: launch), 0)
        let switched = try XCTUnwrap(PlaybackVersionListing.switchLaunch(
            ratingKey: item.ratingKey, item: item, mediaIndex: 0, partIndex: 0,
            playheadSeconds: 0))
        XCTAssertEqual(switched.startAtMs, 0)
        XCTAssertEqual(PlaybackPlanner.startPosition(item: item, launch: switched), 0)
    }

    func testAlternateVersionDoesNotInheritPrimaryP7Policy() throws {
        var item = dvItem(profile: 7, elPresent: true)
        guard let primary = item.media?.first else {
            return XCTFail("synthetic item has no media")
        }
        var alternate = primary
        alternate.id = 2
        alternate.videoDynamicRangeType = "hdr10"
        alternate.videoDynamicRange = "hdr10"
        alternate.streams = []
        var alternatePart = try XCTUnwrap(alternate.parts?.first)
        alternatePart.key = "/library/parts/2/999/file.mkv"
        alternatePart.streams = []
        alternate.parts = [alternatePart]
        item.media = [primary, alternate]
        var settings = PlaybackSettings.verifiedDefault
        settings.sourcePolicy = .originalOnly
        settings.p7Policy = .hdr10Base

        let plan = try PlaybackPlanner.plan(input: input(item: item, settings: settings))
        XCTAssertTrue(plan.load.preferHDR10BaseLayer)
        let fallback = try XCTUnwrap(plan.fallbacks.first)
        XCTAssertFalse(fallback.preferHDR10BaseLayer)
        XCTAssertFalse(fallback.warnings.contains(.p7Hdr10BaseFallback),
                       "a non-DV alternate must not inherit the primary P7 warning")
    }
}
