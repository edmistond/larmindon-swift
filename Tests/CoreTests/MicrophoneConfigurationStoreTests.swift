import XCTest

@testable import LarmindonKit

final class MicrophoneConfigurationStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "MicrophoneConfigurationStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testAnInputWithNothingSavedGetsAFreshConfiguration() {
        let store = MicrophoneConfigurationStore(defaults: defaults)
        XCTAssertEqual(
            store.configuration(forInput: "built-in"),
            MicrophoneCaptureConfiguration(inputPortID: "built-in")
        )
    }

    func testEachInputKeepsItsOwnSavedConfiguration() {
        let store = MicrophoneConfigurationStore(defaults: defaults)
        let builtIn = MicrophoneCaptureConfiguration(
            inputPortID: "built-in", dataSourceID: "front", polarPatternID: "cardioid")
        let headset = MicrophoneCaptureConfiguration(inputPortID: "headset", dataSourceID: "boom")
        store.save(builtIn)
        store.save(headset)

        let reloaded = MicrophoneConfigurationStore(defaults: defaults)
        XCTAssertEqual(reloaded.configuration(forInput: "built-in"), builtIn)
        XCTAssertEqual(reloaded.configuration(forInput: "headset"), headset)
    }

    func testSavingReplacesThatInputsEarlierConfiguration() {
        let store = MicrophoneConfigurationStore(defaults: defaults)
        store.save(MicrophoneCaptureConfiguration(inputPortID: "built-in", dataSourceID: "front"))
        let replacement = MicrophoneCaptureConfiguration(inputPortID: "built-in", dataSourceID: "back")
        store.save(replacement)
        XCTAssertEqual(store.configuration(forInput: "built-in"), replacement)
    }

    func testAConfigurationWithoutAnInputIsNotSaved() {
        let store = MicrophoneConfigurationStore(defaults: defaults)
        store.save(MicrophoneCaptureConfiguration(dataSourceID: "front"))
        XCTAssertTrue(defaults.dictionaryRepresentation().keys.allSatisfy { $0 != "microphoneCaptureConfigurations" })
    }
}
