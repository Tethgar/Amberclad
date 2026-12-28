import XCTest
@testable import PlaybackKit

final class PresentationAdvisoryTests: XCTestCase {
    private typealias IDs = PresentationAdvisory.IDs

    // MARK: - No false HDR claims

    func testSDRAndUnknownFormatsProduceNoDisplayOrToneMapAdvisories() {
        XCTAssertEqual(PresentationAdvisory.compute(PresentationAdvisoryInputs(engineFormat: .sdr)), [])

        let sdrFlags = PresentationAdvisoryInputs(
            engineFormat: .sdr, route: .loopback, displayEligible: false, edrHeadroom: 1.0,
            lowPowerMode: true, pipActive: true, screenRecordingNote: nil
        )
        XCTAssertEqual(PresentationAdvisory.compute(sdrFlags), [])

        let unknownFlags = PresentationAdvisoryInputs(lowPowerMode: true, pipActive: true)
        XCTAssertEqual(PresentationAdvisory.compute(unknownFlags), [])

        XCTAssertNil(PresentationAdvisory.resolvedFormat(PresentationAdvisoryInputs()))
        XCTAssertFalse(PresentationAdvisory.isHDRDisplayAvailable(PresentationAdvisoryInputs()))
    }

    func testDolbyVisionNotPresentedWhenEDRUnavailableUnknownOrIneligible() {
        let expectedUnavailable = Advisory(
            id: IDs.dolbyVisionNotPresented,
            text: "Dolby Vision not presented — display EDR unavailable.",
            severity: .warning
        )
        let expectedIneligible = Advisory(
            id: IDs.dolbyVisionNotPresented,
            text: "Dolby Vision not presented — display is not HDR eligible.",
            severity: .warning
        )
        let expectedEligibilityUnknown = Advisory(
            id: IDs.dolbyVisionNotPresented,
            text: "Dolby Vision not presented — display HDR eligibility unknown.",
            severity: .warning
        )

        // EDR headroom unknown: never claimed.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .dolbyVision, displayEligible: true
            )),
            [expectedUnavailable]
        )
        // EDR headroom at SDR (1.0): not above SDR, never claimed.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.0
            )),
            [expectedUnavailable]
        )
        // Display explicitly ineligible even with headroom: honest reason.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .dolbyVision, displayEligible: false, edrHeadroom: 2.0
            )),
            [expectedIneligible]
        )
        // Eligibility unknown (even with headroom reported): not treated as
        // capable, and the reason names the unknown fact (eligibility).
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .dolbyVision, edrHeadroom: 2.0
            )),
            [expectedEligibilityUnknown]
        )
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(engineFormat: .dolbyVision)),
            [expectedEligibilityUnknown]
        )

        // Only explicit eligibility and headroom above SDR count as capable.
        XCTAssertFalse(PresentationAdvisory.isHDRDisplayAvailable(
            PresentationAdvisoryInputs(engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.0)
        ))
        XCTAssertTrue(PresentationAdvisory.isHDRDisplayAvailable(
            PresentationAdvisoryInputs(engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.01)
        ))
    }

    func testHDRFormatsAreNotClaimedWithoutCapableDisplay() {
        // Capable display: no display advisory for DV or any HDR format.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .hdr10, displayEligible: true, edrHeadroom: 1.6
            )),
            []
        )
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 4.0
            )),
            []
        )

        // Both eligibility and headroom unknown: the eligibility is what is unknown.
        let hdr10Unknown = PresentationAdvisory.compute(PresentationAdvisoryInputs(engineFormat: .hdr10))
        XCTAssertEqual(hdr10Unknown, [Advisory(
            id: IDs.hdrNotPresented,
            text: "HDR10 not presented — display HDR eligibility unknown.",
            severity: .warning
        )])

        // Eligible display but no EDR headroom reported → names EDR.
        let hdr10 = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hdr10, displayEligible: true
        ))
        XCTAssertEqual(hdr10, [Advisory(
            id: IDs.hdrNotPresented,
            text: "HDR10 not presented — display EDR unavailable.",
            severity: .warning
        )])

        let hdr10Plus = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hdr10Plus, displayEligible: false, edrHeadroom: 3.0
        ))
        XCTAssertEqual(hdr10Plus, [Advisory(
            id: IDs.hdrNotPresented,
            text: "HDR10+ not presented — display is not HDR eligible.",
            severity: .warning
        )])

        let hlg = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hlg, displayEligible: true, edrHeadroom: 1.0
        ))
        XCTAssertEqual(hlg, [Advisory(
            id: IDs.hdrNotPresented,
            text: "HLG not presented — display EDR unavailable.",
            severity: .warning
        )])

        // Unknown headroom / unknown eligibility never produce a positive HDR claim.
        for rows in [hdr10Unknown, hdr10, hdr10Plus, hlg] {
            for row in rows {
                XCTAssertTrue(row.text.contains("not presented"), row.text)
                XCTAssertFalse(row.text.lowercased().contains("hdr is presented"))
                XCTAssertNotEqual(row.severity, .info)
            }
        }
    }

    // MARK: - Context notes

    func testLowPowerAndPiPNotesOnlyApplyToHDRContent() {
        let lowPower = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hdr10, displayEligible: true, edrHeadroom: 1.5, lowPowerMode: true
        ))
        XCTAssertEqual(lowPower, [Advisory(
            id: IDs.lowPowerToneMap,
            text: "Low Power Mode may tone-map HDR to SDR.",
            severity: .info
        )])

        let pip = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 3.0, pipActive: true
        ))
        XCTAssertEqual(pip, [Advisory(
            id: IDs.pipSDRComposite,
            text: "Picture in Picture composites video in SDR.",
            severity: .info
        )])

        // Order: DV/HDR not presented, Low Power, PiP.
        let all = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.0,
            lowPowerMode: true, pipActive: true
        ))
        XCTAssertEqual(all.map(\.id), [
            IDs.dolbyVisionNotPresented, IDs.lowPowerToneMap, IDs.pipSDRComposite,
        ])

        // SDR content: neither note is relevant, even on a capable display.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .sdr, displayEligible: true, edrHeadroom: 1.5,
                lowPowerMode: true, pipActive: true
            )),
            []
        )
        // Unknown format: same silence rather than an imagined HDR claim.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                lowPowerMode: true, pipActive: true
            )),
            []
        )
    }

    func testScreenRecordingSoftwareRouteAndPlanWarningsPassThrough() {
        let inputs = PresentationAdvisoryInputs(
            engineFormat: .sdr,
            route: .software,
            planWarnings: [
                "Connected through Plex Relay — bandwidth may be limited.",
                "   ",
                "HDR10 base layer — Dolby Vision enhancement layer not used",
            ],
            screenRecordingNote: "  Screen recording composites video; HDR not claimed  "
        )
        let rows = PresentationAdvisory.compute(inputs)
        XCTAssertEqual(rows.map(\.id), [
            IDs.screenRecording, IDs.softwareRoute, "planWarning.0", "planWarning.2",
        ])
        XCTAssertEqual(rows[0], Advisory(
            id: IDs.screenRecording,
            text: "Screen recording composites video; HDR not claimed",
            severity: .info
        ))
        XCTAssertEqual(rows[1].severity, .info)
        XCTAssertTrue(rows[1].text.contains("Software decode route"))
        XCTAssertEqual(rows[2], Advisory(
            id: "planWarning.0",
            text: "Connected through Plex Relay — bandwidth may be limited.",
            severity: .warning
        ))
        XCTAssertEqual(rows[3], Advisory(
            id: "planWarning.2",
            text: "HDR10 base layer — Dolby Vision enhancement layer not used",
            severity: .warning
        ))

        // Blank notes, non-software routes, and no plan warnings add nothing.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .sdr, route: .loopback, screenRecordingNote: "   "
            )),
            []
        )
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(
                engineFormat: .sdr, route: .remoteBypass, planWarnings: ["", "  "]
            )),
            []
        )
    }

    // MARK: - Format resolution and status chip

    func testResolvedFormatFallsBackToDescriptionAndDrivesAdvisories() {
        // Explicit enum always wins over the description.
        XCTAssertEqual(
            PresentationAdvisory.resolvedFormat(PresentationAdvisoryInputs(
                engineFormat: .sdr, engineFormatDescription: "Dolby Vision"
            )),
            .sdr
        )
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "Dolby Vision, 3840×2160")
        ), .dolbyVision)
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "DoVi Profile 5")
        ), .dolbyVision)
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "HDR10+ ready")
        ), .hdr10Plus)
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "HDR10 4K")
        ), .hdr10)
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "HLG broadcast")
        ), .hlg)
        XCTAssertEqual(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "SDR 1080p")
        ), .sdr)
        XCTAssertNil(PresentationAdvisory.resolvedFormat(
            PresentationAdvisoryInputs(engineFormatDescription: "mystery")
        ))

        // Description-only Dolby Vision still yields the honest not-presented row.
        let rows = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormatDescription: "Dolby Vision, 3840×2160",
            displayEligible: true, edrHeadroom: 1.0
        ))
        XCTAssertEqual(rows.map(\.id), [IDs.dolbyVisionNotPresented])

        // An unknown description never claims anything.
        XCTAssertEqual(
            PresentationAdvisory.compute(PresentationAdvisoryInputs(engineFormatDescription: "mystery")),
            []
        )
    }

    func testStatusChipPrefersWarningsThenInfo() {
        XCTAssertNil(PresentationAdvisory.statusChip(for: []))
        let info = Advisory(id: "info", text: "info", severity: .info)
        let warning = Advisory(id: "warning", text: "warning", severity: .warning)
        let warning2 = Advisory(id: "warning2", text: "warning2", severity: .warning)
        XCTAssertEqual(PresentationAdvisory.statusChip(for: [info]), info)
        XCTAssertEqual(PresentationAdvisory.statusChip(for: [info, warning]), warning)
        XCTAssertEqual(PresentationAdvisory.statusChip(for: [info, warning, warning2]), warning)

        let infoChip = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hdr10, displayEligible: true, edrHeadroom: 1.5, lowPowerMode: true
        ))
        XCTAssertEqual(PresentationAdvisory.statusChip(for: infoChip)?.id, IDs.lowPowerToneMap)

        let warningChip = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.0, lowPowerMode: true
        ))
        XCTAssertEqual(PresentationAdvisory.statusChip(for: warningChip)?.id, IDs.dolbyVisionNotPresented)
    }
}
