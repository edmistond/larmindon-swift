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

    private static let v13 = LocalVQEConfiguration(checkpoint: .v13, chunk: .ms16)
    private static let allExports: [LocalVQEConfiguration] = [.v13, .v12].flatMap { checkpoint in
        LocalVQEChunk.allCases.map { LocalVQEConfiguration(checkpoint: checkpoint, chunk: $0) }
    }

    private func makeProcessor(_ configuration: LocalVQEConfiguration = v13) async throws -> LocalVQEProcessor {
        try LocalVQEProcessor(model: await LocalVQEModel.shared(configuration))
    }

    func testEveryExportIsBundledAndLoads() async throws {
        for configuration in Self.allExports {
            XCTAssertNotNil(LocalVQEModel.bundledURL(configuration), configuration.resourceName)
            let processor = try await makeProcessor(configuration)
            XCTAssertEqual(processor.samplesPerCall, configuration.chunk.samplesPerCall)
            XCTAssertEqual(processor.id, configuration.stageID)
        }
    }

    func testSettingsChooseTheExport() {
        XCTAssertNil(LocalVQEConfiguration(ProcessingSettings(noiseReduction: .off, localVQEChunk: .ms256)))
        XCTAssertEqual(
            LocalVQEConfiguration(ProcessingSettings(noiseReduction: .localVQESmall, localVQEChunk: .ms256)),
            LocalVQEConfiguration(checkpoint: .v12, chunk: .ms256)
        )
        XCTAssertEqual(Self.v13.stageID, "localvqe-v1.3-16ms")
        XCTAssertEqual(Self.v13.resourceName, "localvqe-v1.3-4.8M-16ms")
    }

    /// The chunk size changes how many calls are made, not the audio: the same input through
    /// the 16 ms and 256 ms exports of one checkpoint should match sample for sample, up to
    /// float rounding, over the samples both have emitted.
    func testChunkSizesGiveTheSameAudio() async throws {
        var generator = SystemRandomNumberGenerator()
        let input = (0..<Int(Self.captureRate * 2)).map { index in
            0.1 * sin(Float(index) * 0.03) + Float.random(in: -0.02...0.02, using: &generator)
        }
        for checkpoint in [LocalVQEConfiguration.Checkpoint.v13, .v12] {
            let short = try run(
                try await makeProcessor(LocalVQEConfiguration(checkpoint: checkpoint, chunk: .ms16)), input)
            let long = try run(
                try await makeProcessor(LocalVQEConfiguration(checkpoint: checkpoint, chunk: .ms256)), input)
            let shared = min(short.count, long.count)
            XCTAssertGreaterThan(shared, Int(LocalVQEProcessor.sampleRate))
            let worst = zip(short.prefix(shared), long.prefix(shared)).map { abs($0 - $1) }.max() ?? 0
            XCTAssertLessThan(worst, 1e-4, "\(checkpoint.rawValue) differs by \(worst)")
        }
    }

    func testOutputIs16kMonoAndKeepsPaceWithInput() async throws {
        let processor = try await makeProcessor()
        let seconds = 1.0
        let output = try run(processor, [Float](repeating: 0, count: Int(Self.captureRate * seconds)))

        // Whole hops only, less the one dropped for alignment and what the resampler holds.
        let expected = Int(LocalVQEProcessor.sampleRate * seconds)
        XCTAssertLessThanOrEqual(output.count, expected - LocalVQEProcessor.hopSize)
        XCTAssertGreaterThan(output.count, expected - 3 * LocalVQEProcessor.hopSize)
        XCTAssertEqual(processor.diagnosticFields["localvqe_failed_calls"], "0")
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
        let model = try await LocalVQEModel.shared(Self.v13)
        let diagnostics = DiagnosticRecorder(capacity: 100)
        let stage = AudioProcessingStage(
            voiceProcessingRequested: false,
            diagnostics: diagnostics,
            makeProcessors: { [(try? LocalVQEProcessor(model: model))].compactMap { $0 } }
        )
        XCTAssertEqual(stage.profile.diagnosticFields["stages"], "localvqe-v1.3-16ms")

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
        let calls = Int(stopped?.fields["localvqe_calls"] ?? "") ?? 0
        XCTAssertTrue((9...10).contains(calls), "calls \(calls)")
        XCTAssertEqual(stopped?.fields["localvqe_failed_calls"], "0")
    }
}
