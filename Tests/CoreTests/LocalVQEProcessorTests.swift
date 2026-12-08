import AVFAudio
import XCTest
@testable import LarmindonKit

/// Runs the bundled LocalVQE model. These check plumbing and gross behaviour (format,
/// alignment, silence, steady noise), not recognition quality: that is judged by replay
/// scores (plan 04F).
final class LocalVQEProcessorTests: XCTestCase {
    private static let captureRate = 48_000.0
    private static let captureFrames: AVAudioFrameCount = 768

    private func buffer(_ samples: ArraySlice<Float>) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.captureRate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, value) in samples.enumerated() { buffer.floatChannelData![0][index] = value }
        return buffer
    }

    /// Feeds `samples` in capture-sized buffers and returns everything the processor emitted.
    private func run(_ processor: LocalVQEProcessor, _ samples: [Float]) throws -> [Float] {
        var output: [Float] = []
        var start = 0
        while start < samples.count {
            let end = min(start + Int(Self.captureFrames), samples.count)
            if let out = processor.process(buffer(samples[start..<end])) {
                XCTAssertEqual(out.format.sampleRate, LocalVQEProcessor.sampleRate)
                XCTAssertEqual(out.format.channelCount, 1)
                output.append(
                    contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
                )
            }
            start = end
        }
        return output
    }

    private func rms(_ samples: ArraySlice<Float>) -> Float {
        (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
    }

    private func makeProcessor() async throws -> LocalVQEProcessor {
        try LocalVQEProcessor(model: await LocalVQEModel.shared())
    }

    func testModelIsBundled() {
        XCTAssertNotNil(LocalVQEModel.bundledURL())
    }

    func testOutputIs16kMonoAndKeepsPaceWithInput() async throws {
        let processor = try await makeProcessor()
        let seconds = 1.0
        let output = try run(processor, [Float](repeating: 0, count: Int(Self.captureRate * seconds)))

        // Whole hops only, less the one dropped for alignment and what the resampler holds.
        let expected = Int(LocalVQEProcessor.sampleRate * seconds)
        XCTAssertLessThanOrEqual(output.count, expected - LocalVQEProcessor.hopSize)
        XCTAssertGreaterThan(output.count, expected - 3 * LocalVQEProcessor.hopSize)
        XCTAssertEqual(processor.diagnosticFields["localvqe_failed_hops"], "0")
    }

    func testSilenceStaysSilent() async throws {
        let processor = try await makeProcessor()
        let output = try run(processor, [Float](repeating: 0, count: Int(Self.captureRate)))
        XCTAssertLessThan(output.map(abs).max() ?? 0, 1e-3)
    }

    /// Steady white noise is what the model is built to remove. After a second to adapt,
    /// it should be well below its input level.
    func testSteadyNoiseIsReduced() async throws {
        let processor = try await makeProcessor()
        var generator = SystemRandomNumberGenerator()
        let input = (0..<Int(Self.captureRate * 3)).map { _ in Float.random(in: -0.05...0.05, using: &generator) }
        let output = try run(processor, input)

        let inputLevel = rms(input[...])
        let outputLevel = rms(output[Int(LocalVQEProcessor.sampleRate)...])
        XCTAssertLessThan(outputLevel, inputLevel * 0.5, "input RMS \(inputLevel), output RMS \(outputLevel)")
    }

    func testStageReportsTheProcessorAndItsCounters() async throws {
        let model = try await LocalVQEModel.shared()
        let diagnostics = DiagnosticRecorder(capacity: 100)
        let stage = AudioProcessingStage(
            voiceProcessingRequested: false,
            diagnostics: diagnostics,
            makeProcessors: { [(try? LocalVQEProcessor(model: model))].compactMap { $0 } }
        )
        XCTAssertEqual(stage.profile.diagnosticFields["stages"], "localvqe")

        let frames = (0..<10).map { _ in
            CapturedAudioFrame(buffer: buffer([Float](repeating: 0, count: Int(Self.captureFrames))[...]))
        }
        await stage.run(
            input: AsyncStream { continuation in
                frames.forEach { continuation.yield($0) }
                continuation.finish()
            })
        let stopped = await diagnostics.snapshot().last { $0.name == "processing_stopped" }
        // 7,680 samples at 48 kHz is ten hops at 16 kHz; the resampler may still hold part of one.
        let hops = Int(stopped?.fields["localvqe_hops"] ?? "") ?? 0
        XCTAssertTrue((9...10).contains(hops), "hops \(hops)")
        XCTAssertEqual(stopped?.fields["localvqe_failed_hops"], "0")
    }
}
