import XCTest
@testable import LarmindonKit

final class LiveAudioStateTests: XCTestCase {
    func testPublishesFirstUpdateThenAtMostOncePerInterval() {
        let state = LiveAudioState(updateInterval: 0.05)

        XCTAssertNotNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10))
        XCTAssertNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10.016))
        XCTAssertNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10.049))
        XCTAssertNotNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10.05))
    }

    func testSixtyTwoCallbacksASecondPublishAboutSixteen() {
        let state = LiveAudioState(updateInterval: 0.05)
        let period = 768.0 / 48_000.0
        var published = 0
        for index in 0..<62 {
            let now = 100 + Double(index) * period
            if state.updateRawLevel(0.3, observedCallbackFrameLength: 768, at: now) != nil {
                published += 1
            }
        }
        // 16 ms callbacks against a 50 ms interval publish every fourth callback.
        XCTAssertEqual(published, 16)
    }

    func testCallbackSizeChangePublishesImmediately() {
        let state = LiveAudioState(updateInterval: 0.05)

        XCTAssertNotNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10))
        let snapshot = state.updateRawLevel(0.5, observedCallbackFrameLength: 1_024, at: 10.01)
        XCTAssertEqual(snapshot?.observedCallbackFrameLength, 1_024)
    }

    func testSpeechActivityAlwaysPublishesAndSpeechEndPublishesImmediately() throws {
        let state = LiveAudioState(updateInterval: 0.05)

        XCTAssertNotNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10))
        let speech = state.updateSpeechActivity(at: 10.01)
        XCTAssertTrue(speech.speechDetected)
        XCTAssertEqual(speech.vadState, "Speech recognized")

        // Still speaking, inside the interval: suppressed.
        XCTAssertNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 10.02))

        // The 1.2 s hold expires just after 11.21; the first callback that sees it publishes
        // even though the last publish was moments ago.
        XCTAssertNotNil(state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 11.2))
        let ended = try XCTUnwrap(
            state.updateRawLevel(0.5, observedCallbackFrameLength: 768, at: 11.22)
        )
        XCTAssertFalse(ended.speechDetected)
        XCTAssertEqual(ended.vadState, "No speech")
    }

    func testSmoothingRunsOnSuppressedCallbacks() throws {
        let throttled = LiveAudioState(updateInterval: 0.05)
        let unthrottled = LiveAudioState(updateInterval: 0)
        var lastThrottled: AudioLevelSnapshot?
        var lastUnthrottled: AudioLevelSnapshot?
        for index in 0...4 {
            let now = 10 + Double(index) * 0.0125
            if let snapshot = throttled.updateRawLevel(1, observedCallbackFrameLength: 768, at: now) {
                lastThrottled = snapshot
            }
            lastUnthrottled = unthrottled.updateRawLevel(1, observedCallbackFrameLength: 768, at: now)
        }
        // Both published at 10.05 after the same five smoothing steps.
        XCTAssertEqual(
            try XCTUnwrap(lastThrottled).rawInputLevel,
            try XCTUnwrap(lastUnthrottled).rawInputLevel,
            accuracy: 1e-12
        )
    }
}

final class CaptureLevelReportingTests: XCTestCase {
    func testEachProviderPicksItsMeterMeaning() {
        XCTAssertEqual(TranscriptionMode.appleSpeech.levelMeter, .speechActivity)
        XCTAssertEqual(TranscriptionMode.soniox.levelMeter, .providerActivity)
        XCTAssertTrue(LevelMeterMeaning.speechActivity.makeReporter() is LiveAudioState)
        XCTAssertTrue(LevelMeterMeaning.providerActivity.makeReporter() is ServerAudioLevelReporter)
    }

    /// 04A: every provider runs on the session's shared capture, so one processing stage
    /// can sit in front of all of them.
    func testEveryProviderConsumesSessionAudio() {
        for mode in TranscriptionMode.allCases {
            XCTAssertTrue(mode.consumesSessionAudio, "\(mode)")
        }
    }

    func testSpeechActivityMeterPublishesRecognizedSpeechAtOnce() {
        let reporter: any CaptureLevelReporting = LiveAudioState()
        _ = reporter.reportLevel(0.5, observedCallbackFrameLength: 768)
        let snapshot = reporter.reportProviderActivity()
        XCTAssertEqual(snapshot?.speechDetected, true)
        XCTAssertEqual(snapshot?.vadState, "Speech recognized")
    }

    func testProviderActivityMeterShowsActivityOnTheNextLevel() {
        let reporter: any CaptureLevelReporting = ServerAudioLevelReporter(updateInterval: 0)
        XCTAssertNil(reporter.reportProviderActivity())
        let snapshot = reporter.reportLevel(0.5, observedCallbackFrameLength: 768)
        XCTAssertEqual(snapshot?.speechDetected, true)
    }
}
