import AVFAudio
import XCTest
@testable import LarmindonKit

/// 04D: a saved recording plays through the live pipeline in place of a microphone.
@MainActor
final class RecordingReplayTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appending(path: "Replay-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// Two segments at different rates, as a recording that changed input mid-session has.
    private func makeRecording(writeSecondSegment: Bool = true) throws -> URL {
        let folder = directory.appending(path: "2026-12-08T09-00-00-000 apple", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var segments: [AudioRecordingMetadata.Segment] = []
        for (index, (rate, frames)) in [(16_000.0, 1_600), (48_000.0, 2_400)].enumerated() {
            let file = index == 0 ? "audio.caf" : "audio-\(index + 1).caf"
            segments.append(.init(file: file, sampleRate: rate, channels: 1, frames: frames))
            if index == 1, !writeSecondSegment { continue }
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let output = try AVAudioFile(forWriting: folder.appending(path: file), settings: format.settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            buffer.frameLength = AVAudioFrameCount(frames)
            for frame in 0..<frames { buffer.floatChannelData![0][frame] = 0.1 }
            try output.write(from: buffer)
        }
        var metadata = AudioRecordingMetadata(
            startedAt: AudioRecordingMetadata.timestamp(.now),
            appVersion: "1", appBuild: "1", device: "iPhone", operatingSystem: "test",
            provider: "apple", encoding: "float32", voiceProcessingRequested: false,
            route: ["active_input_kind": "CarAudio"], microphone: [:]
        )
        metadata.voiceProcessingActive = true
        metadata.segments = segments
        try AudioRecordingMetadata.write(metadata, to: folder)
        return folder
    }

    func testRequestReadsInputKindAndVoiceProcessing() throws {
        let request = try ReplayRequest(folder: makeRecording())
        XCTAssertEqual(request.inputKind, "CarAudio")
        XCTAssertTrue(request.voiceProcessingInAudio, "active wins over requested")
        XCTAssertEqual(request.segmentURLs.count, 2)
    }

    func testMissingSegmentIsReportedBeforeStarting() throws {
        let folder = try makeRecording(writeSecondSegment: false)
        XCTAssertThrowsError(try ReplayRequest(folder: folder)) { error in
            XCTAssertEqual(error as? ReplayError, .missingSegment("audio-2.caf"))
        }
    }

    func testDriverPlaysEverySegmentThenTrailingSilenceThenFinishes() async throws {
        let request = try ReplayRequest(folder: makeRecording())
        let finished = expectation(description: "finished")
        let counter = FrameCounter()
        let driver = RecordingReplayDriver(request: request, pace: .unpaced, trailingSilence: 0.1) {
            finished.fulfill()
        }
        let info = try driver.start { buffer in counter.add(buffer) }
        XCTAssertEqual(info.fields["strategy"], "replay")
        XCTAssertEqual(info.fields["input_kind"], "CarAudio")
        XCTAssertTrue(info.voiceProcessingEnabled)
        await fulfillment(of: [finished], timeout: 5)
        let totals = counter.totals
        XCTAssertEqual(totals[16_000], 1_600)
        XCTAssertEqual(totals[48_000], 2_400 + 4_800, "segment two, then 0.1 s of silence at its rate")
    }

    func testSessionReplayRunsToTheEndAndWritesARun() async throws {
        let folder = try makeRecording()
        let session = CaptionSession(
            selectedSourceKind: .live,
            requestedMode: .soniox,
            diagnostics: DiagnosticRecorder(capacity: 200),
            credentialStore: StubCredentials()
        )
        let source = CountingSource()
        session.sourceFactory = { _, _ in source }
        session.replayPace = .unpaced
        let defaults = UserDefaults(suiteName: "ReplayTests-\(UUID().uuidString)")!
        var settings = SessionSettings.load(from: defaults)
        settings.provider = .soniox
        settings.recording.enabled = true

        try session.startReplay(of: folder, settings: settings)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if session.replayingRecordingName == nil, source.frames > 0, session.canStartIfIdle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(source.frames, 0)
        XCTAssertNil(session.replayingRecordingName, "a replay stops itself at the end")
        XCTAssertFalse(session.isRecording, "a replay is never recorded")

        let runs = try FileManager.default.contentsOfDirectory(
            at: folder.appending(path: "replays"), includingPropertiesForKeys: nil)
        XCTAssertEqual(runs.count, 1)
        let data = try Data(contentsOf: runs[0].appending(path: "replay.json"))
        let run = try JSONDecoder().decode(ReplayRunMetadata.self, from: data)
        XCTAssertEqual(run.endReason, "completed")
        XCTAssertEqual(run.provider, TranscriptionMode.soniox.diagnosticProviderID)
        XCTAssertEqual(run.processing["input_kind"], "CarAudio")
        XCTAssertEqual(run.processing["source"], "replay")
        XCTAssertEqual(run.processing["voice_processing_requested"], "true")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: runs[0].appending(path: "captions.jsonl").path(percentEncoded: false)))
    }

    /// Issue #30: a replay link runs with its overrides, tags the run with its request ID,
    /// and a second link while it runs is refused rather than replacing it.
    func testReplayLinkStartsTaggedRunAndRefusesWhileBusy() async throws {
        let folder = try makeRecording()
        let session = CaptionSession(
            selectedSourceKind: .live,
            diagnostics: DiagnosticRecorder(capacity: 200),
            credentialStore: StubCredentials()
        )
        let source = CountingSource()
        session.sourceFactory = { _, _ in source }
        session.replayPace = .unpaced
        let defaults = UserDefaults(suiteName: "ReplayLinkTests-\(UUID().uuidString)")!
        var components = URLComponents()
        components.scheme = "larmindon"
        components.host = "replay"
        components.queryItems = [
            URLQueryItem(name: "source", value: folder.path(percentEncoded: false)),
            URLQueryItem(name: "request", value: "first"),
            URLQueryItem(name: "provider", value: "soniox"),
            URLQueryItem(name: "encoding", value: "opus"),
        ]

        XCTAssertEqual(ReplayLaunchHandler.handle(components.url!, session: session, defaults: defaults), .started)
        components.queryItems![1].value = "second"
        guard case .refused = ReplayLaunchHandler.handle(components.url!, session: session, defaults: defaults) else {
            return XCTFail("a link must not replace a running session")
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if session.replayingRecordingName == nil, source.frames > 0, session.canStartIfIdle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let replays = folder.appending(path: "replays")
        let entries = try FileManager.default.contentsOfDirectory(at: replays, includingPropertiesForKeys: nil)
        let runs = entries.filter(\.hasDirectoryPath)
        XCTAssertEqual(runs.count, 1)
        let run = try JSONDecoder().decode(
            ReplayRunMetadata.self, from: Data(contentsOf: runs[0].appending(path: "replay.json")))
        XCTAssertEqual(run.requestID, "first")
        XCTAssertEqual(run.endReason, "completed")
        XCTAssertEqual(run.provider, "soniox")
        XCTAssertEqual(run.providerSettings["audio_encoding"], "opus")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: replays.appending(path: "rejected-second.json").path))
    }

    private struct StubCredentials: ProviderCredentialStore {
        func hasCredential(for provider: TranscriptionMode) -> Bool { true }
        func credential(for provider: TranscriptionMode) throws -> String? { "test-key" }
        func saveCredential(_ credential: String, for provider: TranscriptionMode) throws {}
        func removeCredential(for provider: TranscriptionMode) throws {}
    }

    private final class CountingSource: SessionAudioTranscriptionSource {
        let name = "Counting"
        let results = AsyncStream<CaptionResult> { _ in }
        let levelUpdates = AsyncStream<AudioLevelSnapshot> { _ in }
        private(set) var frames = 0
        func start() async throws {}
        func start(audioFrames: AsyncStream<CapturedAudioFrame>) async throws {
            Task { @MainActor [weak self] in
                for await frame in audioFrames { self?.frames += Int(frame.buffer.frameLength) }
            }
        }
        func stop() async {}
    }
}

private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var byRate: [Double: Int] = [:]
    func add(_ buffer: AVAudioPCMBuffer) {
        lock.withLock { byRate[buffer.format.sampleRate, default: 0] += Int(buffer.frameLength) }
    }
    var totals: [Double: Int] { lock.withLock { byRate } }
}
