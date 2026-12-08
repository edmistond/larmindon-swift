import XCTest
@testable import LarmindonKit

final class SessionSettingsTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SessionSettingsTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testEmptyStoreResolvesToTheDefaultsSettingsShows() {
        let settings = SessionSettings.load(from: defaults)

        XCTAssertEqual(settings, SessionSettings())
        XCTAssertEqual(settings.provider, .appleSpeech)
        XCTAssertEqual(settings.capture.bufferFrameCount, 768)
        XCTAssertTrue(settings.capture.voiceProcessingEnabled)
        XCTAssertEqual(settings.appleSpeech.vadSensitivity, .medium)
        XCTAssertFalse(settings.appleSpeech.profanityFilterEnabled)
        XCTAssertEqual(settings.soniox.audioEncoding, .pcm)
        XCTAssertEqual(settings.soniox.opusBitRate, .kbps32)
        XCTAssertEqual(settings.soniox.flacSampleRate, .hz16000)
    }

    /// The literal keys and value formats existing installs have on disk.
    func testStoredValuesResolveUnderTheirExistingKeys() {
        defaults.set("server", forKey: "transcriptionMode")
        defaults.set(512, forKey: "audioCaptureBufferFrameCount")
        defaults.set(false, forKey: "voiceProcessingEnabled")
        defaults.set("high", forKey: "vadSensitivity")
        defaults.set(true, forKey: "profanityFilterEnabled")
        defaults.set("opus", forKey: "sonioxAudioEncoding")
        defaults.set(80_000, forKey: "sonioxOpusBitRate")
        defaults.set(24_000, forKey: "sonioxFLACSampleRate")

        let settings = SessionSettings.load(from: defaults)

        XCTAssertEqual(settings.provider, .soniox)
        XCTAssertEqual(settings.capture.bufferFrameCount, 512)
        XCTAssertFalse(settings.capture.voiceProcessingEnabled)
        XCTAssertEqual(settings.appleSpeech.vadSensitivity, .high)
        XCTAssertTrue(settings.appleSpeech.profanityFilterEnabled)
        XCTAssertEqual(settings.soniox.audioEncoding, .opus)
        XCTAssertEqual(settings.soniox.opusBitRate, .kbps80)
        XCTAssertEqual(settings.soniox.flacSampleRate, .hz24000)
    }

    /// Recording is off unless switched on: a recording is other people's speech.
    func testRecordingIsOffByDefaultAndReadsItsKeys() {
        XCTAssertEqual(SessionSettings.load(from: defaults).recording, RecordingSettings())
        XCTAssertFalse(RecordingSettings().enabled)
        XCTAssertFalse(RecordingSettings().bitExact)

        defaults.set(true, forKey: "recordRawAudio")
        defaults.set(true, forKey: "recordingBitExact")
        XCTAssertEqual(SessionSettings.load(from: defaults).recording, RecordingSettings(enabled: true, bitExact: true))

        defaults.set("yes", forKey: "recordRawAudio")
        XCTAssertFalse(SessionSettings.load(from: defaults).recording.enabled)
    }

    /// Noise reduction is off unless chosen, and reads its key under its stored raw value.
    func testNoiseReductionIsOffByDefaultAndReadsItsKey() {
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.noiseReduction, .off)

        defaults.set("localvqe", forKey: "noiseReductionMode")
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.noiseReduction, .localVQE)

        defaults.set("localvqe_small", forKey: "noiseReductionMode")
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.noiseReduction, .localVQESmall)

        defaults.set("rnnoise", forKey: "noiseReductionMode")
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.noiseReduction, .off)

        XCTAssertEqual(SessionSettings.load(from: defaults).processing.localVQEChunk, .ms16)
        defaults.set("256ms", forKey: "localVQEChunk")
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.localVQEChunk, .ms256)
        defaults.set("1s", forKey: "localVQEChunk")
        XCTAssertEqual(SessionSettings.load(from: defaults).processing.localVQEChunk, .ms16)
    }

    func testMalformedValuesFallBackToDefaults() {
        defaults.set("cloud", forKey: "transcriptionMode")
        defaults.set("lots", forKey: "audioCaptureBufferFrameCount")
        defaults.set("loud", forKey: "vadSensitivity")
        defaults.set("mp3", forKey: "sonioxAudioEncoding")
        defaults.set(64_000, forKey: "sonioxOpusBitRate")
        defaults.set(44_100, forKey: "sonioxFLACSampleRate")

        XCTAssertEqual(SessionSettings.load(from: defaults), SessionSettings())
    }

    func testBufferFrameCountIsClampedWhenLoadedAndWhenSet() {
        defaults.set(10_000, forKey: "audioCaptureBufferFrameCount")
        var settings = SessionSettings.load(from: defaults)
        XCTAssertEqual(settings.capture.bufferFrameCount, AudioCaptureBufferFrames.max)

        settings.capture.bufferFrameCount = 1
        XCTAssertEqual(settings.capture.bufferFrameCount, AudioCaptureBufferFrames.min)
    }

    @MainActor
    func testLegacyStartArgumentsOverrideOnlyWhatTheyName() {
        let session = CaptionSession(
            selectedSourceKind: .fake,
            requestedMode: .soniox,
            vadSensitivity: .low,
            audioBufferFrameCount: 1_024,
            sonioxAudioEncoding: .flac,
            diagnostics: DiagnosticRecorder(capacity: 10)
        )
        session.start(kind: .fake, profanityFilterEnabled: true)

        XCTAssertEqual(session.settings.provider, .soniox)
        XCTAssertEqual(session.settings.appleSpeech.vadSensitivity, .low)
        XCTAssertTrue(session.settings.appleSpeech.profanityFilterEnabled)
        XCTAssertEqual(session.settings.capture.bufferFrameCount, 1_024)
        XCTAssertEqual(session.settings.soniox.audioEncoding, .flac)
    }
}
