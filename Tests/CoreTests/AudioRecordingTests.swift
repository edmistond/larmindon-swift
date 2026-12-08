import AVFAudio
import XCTest
@testable import LarmindonKit

final class AudioRecordingTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appending(path: "AudioRecordingTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func metadata() -> AudioRecordingMetadata {
        AudioRecordingMetadata(
            startedAt: AudioRecordingMetadata.timestamp(.now),
            appVersion: "1",
            appBuild: "1",
            device: "test",
            operatingSystem: "test",
            provider: "apple",
            encoding: "",
            voiceProcessingRequested: true,
            route: ["active_input_kind": "MicrophoneBuiltIn"],
            microphone: [:]
        )
    }

    private func frame(sampleRate: Double = 48_000, count: AVAudioFrameCount = 480, seed: Float = 0)
        -> CapturedAudioFrame
    {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        buffer.frameLength = count
        for index in 0..<Int(count) {
            buffer.floatChannelData![0][index] = sin(Float(index) * 0.05 + seed) * 0.37 + 0.000_123
        }
        return CapturedAudioFrame(buffer: buffer)
    }

    private func stream(_ frames: [CapturedAudioFrame]) -> AsyncStream<CapturedAudioFrame> {
        AsyncStream { continuation in
            frames.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    private func readMetadata() throws -> AudioRecordingMetadata {
        try JSONDecoder().decode(
            AudioRecordingMetadata.self,
            from: Data(contentsOf: folder.appending(path: "recording.json"))
        )
    }

    func testBitExactRecordingReadsBackSampleForSample() async throws {
        let sent = [frame(seed: 0), frame(seed: 1)]
        let writer = try AudioRecordingWriter(folder: folder, bitExact: true, metadata: metadata())
        await writer.run(frames: stream(sent))
        await writer.finish(framesLost: 0)

        let file = try AVAudioFile(forReading: folder.appending(path: "audio.caf"))
        XCTAssertEqual(file.length, 960)
        let readBack = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 960)!
        try file.read(into: readBack)
        for (offset, original) in sent.enumerated() {
            for index in 0..<480 {
                XCTAssertEqual(
                    readBack.floatChannelData![0][offset * 480 + index],
                    original.buffer.floatChannelData![0][index]
                )
            }
        }

        let metadata = try readMetadata()
        XCTAssertEqual(metadata.encoding, "float32")
        XCTAssertEqual(metadata.framesWritten, 960)
        XCTAssertEqual(metadata.segments.map(\.file), ["audio.caf"])
        XCTAssertEqual(metadata.durationSeconds, 0.02, accuracy: 0.0001)
        XCTAssertNotNil(metadata.endedAt)
    }

    func testLosslessRecordingIsWrittenAndReadable() async throws {
        let writer = try AudioRecordingWriter(folder: folder, bitExact: false, metadata: metadata())
        await writer.run(frames: stream([frame(), frame(seed: 2)]))
        await writer.finish(framesLost: 3)

        let file = try AVAudioFile(forReading: folder.appending(path: "audio.caf"))
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatAppleLossless)
        XCTAssertEqual(file.length, 960)
        let metadata = try readMetadata()
        XCTAssertEqual(metadata.encoding, "alac")
        XCTAssertEqual(metadata.framesLost, 3)
    }

    func testAFormatChangeStartsANewSegment() async throws {
        let writer = try AudioRecordingWriter(folder: folder, bitExact: true, metadata: metadata())
        await writer.run(frames: stream([frame(), frame(sampleRate: 16_000, count: 160), frame(sampleRate: 16_000)]))
        await writer.finish(framesLost: 0)

        let metadata = try readMetadata()
        XCTAssertEqual(metadata.segments.map(\.file), ["audio.caf", "audio-2.caf"])
        XCTAssertEqual(metadata.segments.map(\.sampleRate), [48_000, 16_000])
        XCTAssertEqual(metadata.segments.map(\.frames), [480, 640])
        XCTAssertEqual(try AVAudioFile(forReading: folder.appending(path: "audio-2.caf")).length, 640)
    }

    func testARecordingThatNeverReceivedAudioIsRemoved() async throws {
        let writer = try AudioRecordingWriter(folder: folder, bitExact: false, metadata: metadata())
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
        await writer.run(frames: stream([]))
        await writer.finish(framesLost: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    func testMetadataIsOnDiskBeforeTheRecordingEnds() throws {
        _ = try AudioRecordingWriter(folder: folder, bitExact: false, metadata: metadata())
        let metadata = try readMetadata()
        XCTAssertTrue(metadata.voiceProcessingRequested)
        XCTAssertEqual(metadata.route["active_input_kind"], "MicrophoneBuiltIn")
        XCTAssertNil(metadata.endedAt)
        XCTAssertTrue(metadata.startedAt.contains("."), "start time keeps milliseconds: \(metadata.startedAt)")
    }

    @MainActor
    func testCaptionLogWritesOneTimedLinePerCaption() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = ContinuousClock.now
        var log: RecordingCaptionLog? = RecordingCaptionLog(folder: folder, startedAt: start)
        log?.append("Hello there.", at: start + .milliseconds(1_250))
        log?.append("Second.", speaker: "2", at: start + .seconds(3))
        log?.appendUnfinalized(
            [VolatileCaption(id: "v", text: "still speaking", speakerID: nil, updatedAt: .now)],
            at: start + .seconds(4)
        )
        log = nil

        let lines = try String(contentsOf: folder.appending(path: "captions.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(String(lines[2]), #"{"final":false,"t_ms":4000,"text":"still speaking"}"#)
        XCTAssertEqual(String(lines[0]), #"{"t_ms":1250,"text":"Hello there."}"#)
        XCTAssertEqual(String(lines[1]), #"{"speaker":"2","t_ms":3000,"text":"Second."}"#)
    }

    func testFolderNamesSortByStartTimeAndNameTheProvider() {
        let date = Date(timeIntervalSince1970: 1_796_747_854.642)
        let name = AudioRecordingStore.folderName(startedAt: date, provider: .soniox)
        XCTAssertTrue(name.hasSuffix(" soniox"), name)
        XCTAssertTrue(name.contains("-642 "), "milliseconds in the name: \(name)")
    }
}
