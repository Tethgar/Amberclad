import XCTest
@testable import PlaybackKit

final class AdvisoryStatusChipTests: XCTestCase {
    private typealias IDs = PresentationAdvisory.IDs
    private let recordingNote = "Screen recording is not detected — static note (no detection is performed)."

    func testNoEligibleRowsMeansNoChip() {
        XCTAssertNil(AdvisoryStatusChip.summary(from: []))
        // Only the static recording note: always present, never a chip.
        let noteOnly = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .sdr, screenRecordingNote: recordingNote
        ))
        XCTAssertEqual(noteOnly.map(\.id), [IDs.screenRecording])
        XCTAssertNil(AdvisoryStatusChip.summary(from: noteOnly))
        XCTAssertTrue(AdvisoryStatusChip.eligibleRows(from: noteOnly).isEmpty)
    }

    func testStaticNoteNeverRaisesOrBeatsActiveRows() {
        let rows = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .hdr10, displayEligible: true, edrHeadroom: 1.5,
            lowPowerMode: true, screenRecordingNote: recordingNote
        ))
        // Compute's documented order puts active HDR rows before the note.
        XCTAssertEqual(rows.map(\.id), [IDs.lowPowerToneMap, IDs.screenRecording])
        let summary = AdvisoryStatusChip.summary(from: rows)
        XCTAssertEqual(summary?.primary.id, IDs.lowPowerToneMap)
        XCTAssertEqual(summary?.count, 1)
        XCTAssertEqual(summary?.additionalCount, 0)
        XCTAssertEqual(summary?.label, "Low Power Mode may tone-map HDR to SDR.")
        XCTAssertEqual(summary?.systemImage, "info.circle.fill")
        XCTAssertEqual(summary?.help, "Low Power Mode may tone-map HDR to SDR.")
    }

    func testWarningBeatsInfoAndMultipleRowsStayOneChip() {
        let rows = [
            Advisory(id: IDs.screenRecording, text: recordingNote, severity: .info),
            Advisory(id: IDs.lowPowerToneMap, text: "Low Power Mode may tone-map HDR to SDR.", severity: .info),
            Advisory(id: IDs.pipSDRComposite, text: "Picture in Picture composites video in SDR.", severity: .info),
            Advisory(id: IDs.softwareRoute,
                     text: "Software decode route — video is CPU-decoded; HDR presentation may vary.",
                     severity: .info),
            Advisory(id: "\(IDs.planWarning).0",
                     text: "Connected through Plex Relay — bandwidth may be limited.",
                     severity: .warning),
            Advisory(id: "\(IDs.planWarning).1",
                     text: "HDR10 base layer — Dolby Vision enhancement layer not used",
                     severity: .warning),
        ]
        let summary = AdvisoryStatusChip.summary(from: rows)
        XCTAssertEqual(summary?.primary.id, "\(IDs.planWarning).0")
        XCTAssertEqual(summary?.count, 5)
        XCTAssertEqual(summary?.additionalCount, 4)
        XCTAssertEqual(summary?.label, "Connected through Plex Relay")
        XCTAssertEqual(summary?.systemImage, "exclamationmark.triangle.fill")
        // Every eligible row's full text is in the tooltip; the static note is not.
        XCTAssertEqual(summary?.help.components(separatedBy: "\n").count, 5)
        XCTAssertTrue(summary?.help.contains("Picture in Picture composites video in SDR.") ?? false)
        XCTAssertTrue(summary?.help.contains("Dolby Vision enhancement layer not used") ?? false)
        XCTAssertFalse(summary?.help.contains(recordingNote) ?? true)
    }

    func testWarningOrderDoesNotDependOnSeverityPosition() {
        let info = Advisory(id: IDs.lowPowerToneMap, text: "Low Power Mode may tone-map HDR to SDR.", severity: .info)
        let warning = Advisory(id: "\(IDs.planWarning).0", text: "Connected through Plex Relay — bandwidth may be limited.",
                               severity: .warning)
        let summary = AdvisoryStatusChip.summary(from: [info, warning])
        XCTAssertEqual(summary?.primary, warning)
        XCTAssertEqual(summary?.label, "Connected through Plex Relay")
        XCTAssertEqual(summary?.help, "\(info.text)\n\(warning.text)")
    }

    func testDolbyVisionNotPresentedChipLabelAndFullHelp() {
        let rows = PresentationAdvisory.compute(PresentationAdvisoryInputs(
            engineFormat: .dolbyVision, displayEligible: true, edrHeadroom: 1.0,
            lowPowerMode: true, pipActive: true, screenRecordingNote: recordingNote
        ))
        let summary = AdvisoryStatusChip.summary(from: rows)
        XCTAssertEqual(summary?.primary.id, IDs.dolbyVisionNotPresented)
        XCTAssertEqual(summary?.label, "Dolby Vision not presented")
        XCTAssertEqual(summary?.count, 3)
        XCTAssertEqual(summary?.additionalCount, 2)
        XCTAssertEqual(summary?.help.components(separatedBy: "\n"), [
            "Dolby Vision not presented — display EDR unavailable.",
            "Low Power Mode may tone-map HDR to SDR.",
            "Picture in Picture composites video in SDR.",
        ])
    }

    func testCompactLabelEdgeCases() {
        XCTAssertEqual(AdvisoryStatusChip.compactLabel("  HDR10 not presented — display is not HDR eligible.  "),
                       "HDR10 not presented")
        XCTAssertEqual(AdvisoryStatusChip.compactLabel("Plain note"), "Plain note")
        XCTAssertEqual(AdvisoryStatusChip.compactLabel(" — leading qualifier"), "— leading qualifier")
        XCTAssertEqual(AdvisoryStatusChip.compactLabel(""), "")
    }
}
