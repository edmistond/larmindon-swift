import AVFAudio
import CoreMedia
import Foundation
import Speech

/// One detector judgment: whether `start..<end` of the fed stream holds speech.
struct SpeechActivityResult: Equatable, Sendable {
    let start: Duration
    let end: Duration
    let speechDetected: Bool
    let finalizedThrough: Duration
}

struct SpeechActivityPreparation: @unchecked Sendable {
    let assetStatus: String
    let installedAssets: Bool
    let analysisFormat: AVAudioFormat
}

/// The seam `SpeechActivityShadow` uses, so tests can script detector results.
protocol SpeechActivityDetecting: AnyObject, Sendable {
    var results: AsyncThrowingStream<SpeechActivityResult, any Error> { get }
    func prepare(naturalFormat: AVAudioFormat) async throws -> SpeechActivityPreparation
    func feed(_ buffer: AVAudioPCMBuffer, at streamPosition: Duration) -> Bool
    /// Lets the detector judge everything fed so far, then ends `results`.
    func finish() async
}

/// Apple's voice-activity detector on its own: a `SpeechAnalyzer` holding only a
/// `SpeechDetector`, with no transcriber.
///
/// The SDK allows this (the detector is an ordinary `SpeechModule`), but whether the
/// runtime produces results without a transcriber is what phase 0 of `vad-gating-plan.md`
/// sets out to learn on hardware. Every stage reports what it saw so a silent failure shows
/// up in diagnostics instead of looking like a quiet room.
///
/// Callers stamp each buffer with its stream position, so results line up with the audio
/// exactly even if buffers are skipped. Use from one task at a time.
@available(iOS 26.0, macOS 26.0, *)
final class SpeechActivityDetector: SpeechActivityDetecting, @unchecked Sendable {
    private static let finishTimeout = Duration.seconds(5)

    let results: AsyncThrowingStream<SpeechActivityResult, any Error>

    private let detector: SpeechDetector
    private let analyzer: SpeechAnalyzer
    private let resultsContinuation: AsyncThrowingStream<SpeechActivityResult, any Error>.Continuation
    private let inputStream: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private var converter: DynamicAudioBufferConverter?
    private var resultsTask: Task<Void, Never>?
    private var analyzerTask: Task<Void, Never>?

    init(sensitivity: VADSensitivity) {
        detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: sensitivity.speechDetectorSensitivityLevel),
            reportResults: true
        )
        analyzer = SpeechAnalyzer(modules: [detector])
        (results, resultsContinuation) = AsyncThrowingStream.makeStream()
        (inputStream, inputContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// Installs assets if the detector needs any, then prepares the analyzer for a format
    /// close to `naturalFormat`.
    func prepare(naturalFormat: AVAudioFormat) async throws -> SpeechActivityPreparation {
        let status = await AssetInventory.status(forModules: [detector])
        var installedAssets = false
        if status != .installed, status != .unsupported,
            let request = try await AssetInventory.assetInstallationRequest(supporting: [detector])
        {
            try await request.downloadAndInstall()
            installedAssets = true
        }
        let analysisFormat =
            await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [detector],
                considering: naturalFormat
            ) ?? naturalFormat
        converter = DynamicAudioBufferConverter(outputFormat: analysisFormat)
        try await analyzer.prepareToAnalyze(in: analysisFormat)

        resultsTask = Task { [detector, resultsContinuation] in
            do {
                for try await result in detector.results {
                    resultsContinuation.yield(
                        SpeechActivityResult(
                            start: result.range.start.duration,
                            end: result.range.end.duration,
                            speechDetected: result.speechDetected,
                            finalizedThrough: result.resultsFinalizationTime.duration
                        )
                    )
                }
                resultsContinuation.finish()
            } catch {
                resultsContinuation.finish(throwing: error)
            }
        }
        analyzerTask = Task { [analyzer, inputStream, resultsContinuation] in
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                resultsContinuation.finish(throwing: error)
            }
        }
        return SpeechActivityPreparation(
            assetStatus: String(describing: status),
            installedAssets: installedAssets,
            analysisFormat: analysisFormat
        )
    }

    /// False if the buffer couldn't be converted to the analysis format.
    @discardableResult
    func feed(_ buffer: AVAudioPCMBuffer, at streamPosition: Duration) -> Bool {
        guard let converted = converter?.convert(buffer) else { return false }
        inputContinuation.yield(
            AnalyzerInput(buffer: converted, bufferStartTime: streamPosition.cmTime)
        )
        return true
    }

    func finish() async {
        inputContinuation.finish()
        // If the analyzer never ends its results, the shadow's summary would never be logged.
        let watchdog = Task { [analyzer] in
            try await Task.sleep(for: Self.finishTimeout)
            await analyzer.cancelAndFinishNow()
        }
        defer { watchdog.cancel() }
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer.cancelAndFinishNow()
        }
        _ = await analyzerTask?.value
        _ = await resultsTask?.value
        resultsContinuation.finish()
    }
}

extension CMTime {
    fileprivate var duration: Duration {
        guard isNumeric else { return .zero }
        return .microseconds(Int64((seconds * 1_000_000).rounded()))
    }
}

extension Duration {
    fileprivate var cmTime: CMTime {
        CMTime(value: wholeMicroseconds, timescale: 1_000_000)
    }
}
