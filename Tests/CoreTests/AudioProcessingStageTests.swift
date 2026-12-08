import AVFAudio
import XCTest
@testable import LarmindonKit

final class AudioProcessingStageTests: XCTestCase {
    private func frame(_ value: Float, frames: AVAudioFrameCount = 4) -> CapturedAudioFrame {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = value }
        return CapturedAudioFrame(buffer: buffer)
    }

    private func input(_ frames: [CapturedAudioFrame]) -> AsyncStream<CapturedAudioFrame> {
        AsyncStream { continuation in
            frames.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    private func collect(_ stream: AsyncStream<CapturedAudioFrame>) async -> [CapturedAudioFrame] {
        var result: [CapturedAudioFrame] = []
        for await frame in stream { result.append(frame) }
        return result
    }

    private func stage(
        bufferLimit: Int = 32,
        _ makeProcessors: @escaping @Sendable () -> [any AudioFrameProcessor] = { [] }
    ) -> AudioProcessingStage {
        AudioProcessingStage(
            voiceProcessingRequested: false,
            bufferLimit: bufferLimit,
            diagnostics: DiagnosticRecorder(capacity: 100),
            makeProcessors: makeProcessors
        )
    }

    func testBypassPassesTheSameBuffersInOrderAndFinishes() async {
        let sent = (0..<5).map { frame(Float($0)) }
        let stage = stage()
        await stage.run(input: input(sent))
        let received = await collect(stage.frames)

        XCTAssertEqual(received.count, sent.count)
        for (out, original) in zip(received, sent) {
            XCTAssertTrue(out.buffer === original.buffer, "bypass must not copy or alter samples")
            XCTAssertEqual(out.capturedAt, original.capturedAt)
        }
        let statistics = await stage.currentStatistics()
        XCTAssertEqual(statistics.framesIn, 5)
        XCTAssertEqual(statistics.framesOut, 5)
        XCTAssertEqual(statistics.overflowed, 0)
        XCTAssertEqual(stage.profile.diagnosticFields["stages"], "bypass")
    }

    private final class Scale: AudioFrameProcessor {
        let id: String
        let apply: (Float) -> Float
        init(_ id: String, _ apply: @escaping (Float) -> Float) {
            self.id = id
            self.apply = apply
        }
        func process(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            for index in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![0][index] = apply(buffer.floatChannelData![0][index])
            }
            return buffer
        }
    }

    private final class DiscardAll: AudioFrameProcessor {
        let id = "discard"
        func process(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? { nil }
    }

    func testProcessorsRunInOrder() async {
        let stage = stage { [Scale("double") { $0 * 2 }, Scale("plus_one") { $0 + 1 }] }
        await stage.run(input: input([frame(3)]))
        let received = await collect(stage.frames)
        XCTAssertEqual(received.first?.buffer.floatChannelData?[0][0], 7, "(3 × 2) + 1")
        XCTAssertEqual(stage.profile.stageIDs, ["double", "plus_one"])
        XCTAssertEqual(stage.profile.diagnosticFields["stages"], "double,plus_one")
    }

    func testDiscardedFramesAreCountedNotPublished() async {
        let stage = stage { [DiscardAll()] }
        await stage.run(input: input([frame(1), frame(2)]))
        let received = await collect(stage.frames)
        XCTAssertTrue(received.isEmpty)
        let statistics = await stage.currentStatistics()
        XCTAssertEqual(statistics.discarded, 2)
        XCTAssertEqual(statistics.framesOut, 0)
    }

    func testRecordingTapGetsTheUnprocessedInput() async {
        let stage = AudioProcessingStage(
            voiceProcessingRequested: false,
            tapsInput: true,
            diagnostics: DiagnosticRecorder(capacity: 100),
            makeProcessors: { [Scale("double") { $0 * 2 }] }
        )
        await stage.run(input: input([frame(3)]))
        let processed = await collect(stage.frames)
        let recorded = await collect(stage.inputTap!)
        XCTAssertEqual(processed.first?.buffer.floatChannelData?[0][0], 6)
        XCTAssertEqual(recorded.first?.buffer.floatChannelData?[0][0], 3, "recording is taken before processing")
    }

    func testRecordingTapSharesTheBufferWhenBypassing() async {
        let sent = frame(1)
        let stage = AudioProcessingStage(
            voiceProcessingRequested: false,
            tapsInput: true,
            diagnostics: DiagnosticRecorder(capacity: 100)
        )
        await stage.run(input: input([sent]))
        let recorded = await collect(stage.inputTap!)
        XCTAssertTrue(recorded.first?.buffer === sent.buffer)
        XCTAssertNil(self.stage().inputTap, "no tap unless recording")
    }

    func testASlowProviderLosesTheOldestFramesAndTheLossIsCounted() async {
        let sent = (0..<5).map { frame(Float($0)) }
        let stage = stage(bufferLimit: 2)
        await stage.run(input: input(sent))
        let received = await collect(stage.frames)
        XCTAssertEqual(received.map { $0.buffer.floatChannelData![0][0] }, [3, 4])
        let overflowed = await stage.currentStatistics().overflowed
        XCTAssertEqual(overflowed, 3)
    }
}
