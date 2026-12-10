import XCTest

@testable import LarmindonKit

final class MicrophoneConfigurationDraftTests: XCTestCase {
    private let cardioid = MicrophonePolarPatternOption(id: "cardioid", name: "Cardioid", pattern: .cardioid)
    private let omni = MicrophonePolarPatternOption(id: "omni", name: "Omni", pattern: .omnidirectional)
    private var dataSources: [MicrophoneDataSourceOption] {
        [
            MicrophoneDataSourceOption(id: "front", name: "Front", supportedPatterns: [cardioid, omni]),
            MicrophoneDataSourceOption(id: "bottom", name: "Bottom", supportedPatterns: [omni]),
        ]
    }

    func testANewDraftIsUnedited() {
        XCTAssertFalse(MicrophoneConfigurationDraft().isEdited)
    }

    func testChangingPositionDropsAPatternItDoesNotOffer() {
        var draft = MicrophoneConfigurationDraft()
        draft.selectDataSource("front", from: dataSources)
        draft.selectPattern("cardioid")
        draft.selectDataSource("bottom", from: dataSources)

        XCTAssertEqual(draft.configuration.dataSourceID, "bottom")
        XCTAssertNil(draft.configuration.polarPatternID)
        XCTAssertTrue(draft.isEdited)
    }

    func testChangingPositionKeepsAPatternItAlsoOffers() {
        var draft = MicrophoneConfigurationDraft()
        draft.selectDataSource("front", from: dataSources)
        draft.selectPattern("omni")
        draft.selectDataSource("bottom", from: dataSources)

        XCTAssertEqual(draft.configuration.polarPatternID, "omni")
        XCTAssertEqual(draft.selectedPattern(in: dataSources), omni)
    }

    func testOrientationIsAnEdit() {
        var draft = MicrophoneConfigurationDraft()
        draft.setStereoOrientation(.landscapeLeft)
        XCTAssertEqual(draft.configuration.stereoOrientation, .landscapeLeft)
        XCTAssertTrue(draft.isEdited)
    }

    func testResetShowsTheSavedConfigurationForThisInput() {
        var draft = MicrophoneConfigurationDraft()
        draft.selectPattern("omni")
        let saved = MicrophoneCaptureConfiguration(inputPortID: "built-in", dataSourceID: "front")
        draft.reset(to: saved, currentInputID: "built-in")

        XCTAssertEqual(draft.configuration, saved)
        XCTAssertFalse(draft.isEdited)
    }

    func testResetIgnoresASavedConfigurationForAnotherInput() {
        var draft = MicrophoneConfigurationDraft()
        let saved = MicrophoneCaptureConfiguration(inputPortID: "built-in", dataSourceID: "front")
        draft.reset(to: saved, currentInputID: "headset")

        XCTAssertEqual(draft.configuration, MicrophoneCaptureConfiguration(inputPortID: "headset"))
        XCTAssertFalse(draft.isEdited)
    }

    func testPickingAnotherInputStartsBlankAndOffersApply() {
        var draft = MicrophoneConfigurationDraft()
        draft.reset(
            to: MicrophoneCaptureConfiguration(inputPortID: "built-in", dataSourceID: "front"),
            currentInputID: "built-in"
        )
        draft.inputChanged(to: "headset")

        XCTAssertEqual(draft.configuration, MicrophoneCaptureConfiguration(inputPortID: "headset"))
        XCTAssertTrue(draft.isEdited)
    }
}
