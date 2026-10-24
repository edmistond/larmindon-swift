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
    /// Extra fields for `vad_detector_prepared`.
    var details: [String: String] = [:]
}

/// Which module's results failed, plus the underlying error's domain and code: the bare
/// `localizedDescription` ("RecogRejected") doesn't say which side rejected.
struct SpeechModuleFailure: LocalizedError {
    let module: String
    let underlying: any Error

    var errorDescription: String? {
        let error = underlying as NSError
        return "\(module): \(error.localizedDescription) (\(error.domain) \(error.code))"
    }
}

/// The seam `SpeechActivityShadow` uses, so tests can script detector results.
protocol SpeechActivityDetecting: AnyObject, Sendable {
    var results: AsyncThrowingStream<SpeechActivityResult, any Error> { get }
    func prepare(naturalFormat: AVAudioFormat) async throws -> SpeechActivityPreparation
    func feed(_ buffer: AVAudioPCMBuffer, at streamPosition: Duration) -> Bool
    /// Lets the detector judge everything fed so far, then ends `results`.
    func finish() async
}

/// Apple's voice-activity detector, paired with a transcriber whose output is discarded.
///
/// A detector-only analyzer is not an option: on macOS 27 `prepareToAnalyze` hits a
/// `fatalError` inside Speech.framework ("Cannot create SpeechDetector-only worker; use with
/// a transcriber module"), which no `catch` can intercept, and the same build crashed on the
/// iPhone the moment a shadow run started. So the analyzer carries the cheapest
/// `SpeechTranscriber` we can configure: no volatile results, no attributes. Every stage
/// reports what it saw so a silent failure shows up in diagnostics instead of looking like a
/// quiet room.
///
/// Callers stamp each buffer with its stream position, so results line up with the audio
/// exactly even if buffers are skipped. Use from one task at a time.
@available(iOS 26.0, macOS 26.0, *)
final class SpeechActivityDetector: SpeechActivityDetecting, @unchecked Sendable {
    private static let finishTimeout = Duration.seconds(5)

    let results: AsyncThrowingStream<SpeechActivityResult, any Error>

    private let detector: SpeechDetector
    private let resultsContinuation: AsyncThrowingStream<SpeechActivityResult, any Error>.Continuation
    private let inputStream: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private var analyzer: SpeechAnalyzer?
    private var converter: DynamicAudioBufferConverter?
    private var resultsTask: Task<Void, Never>?
    private var transcriberTask: Task<Void, Never>?
    private var analyzerTask: Task<Void, Never>?

    init(sensitivity: VADSensitivity) {
        detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: sensitivity.speechDetectorSensitivityLevel),
            reportResults: true
        )
        (results, resultsContinuation) = AsyncThrowingStream.makeStream()
        (inputStream, inputContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
    }

    /// Picks and reserves a transcriber locale, installs assets if either module needs any,
    /// then prepares the analyzer for a format close to `naturalFormat`.
    func prepare(naturalFormat: AVAudioFormat) async throws -> SpeechActivityPreparation {
        let locale = try await Self.transcriberLocale()
        // The first paired run on the iPhone failed with `RecogRejected` while unreserved,
        // with assets only `supported`; the on-device path, which reserves, works on the same
        // phone. The reservation is kept after the run: it only stops the OS purging assets,
        // and releasing it could pull them out from under a later on-device session.
        let reservation: String
        do {
            reservation = String(try await AssetInventory.reserve(locale: locale))
        } catch {
            reservation = "error: \(error.localizedDescription)"
        }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        let modules: [any SpeechModule] = [detector, transcriber]
        let detectorStatus = await AssetInventory.status(forModules: [detector])
        let transcriberStatus = await AssetInventory.status(forModules: [transcriber])
        let status = await AssetInventory.status(forModules: modules)
        var installedAssets = false
        if status != .installed, status != .unsupported,
            let request = try await AssetInventory.assetInstallationRequest(supporting: modules)
        {
            try await request.downloadAndInstall()
            installedAssets = true
        }
        let analysisFormat =
            await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: modules,
                considering: naturalFormat
            ) ?? naturalFormat
        converter = DynamicAudioBufferConverter(outputFormat: analysisFormat)
        let analyzer = SpeechAnalyzer(modules: modules)
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: analysisFormat)

        // Drained only so its results don't pile up unread. A failure ends the detector's
        // results too, since the analyzer is shared.
        transcriberTask = Task { [transcriber, resultsContinuation] in
            do {
                for try await _ in transcriber.results {}
            } catch {
                resultsContinuation.finish(throwing: SpeechModuleFailure(module: "transcriber", underlying: error))
            }
        }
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
                resultsContinuation.finish(throwing: SpeechModuleFailure(module: "detector", underlying: error))
            }
        }
        analyzerTask = Task { [analyzer, inputStream, resultsContinuation] in
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                resultsContinuation.finish(throwing: SpeechModuleFailure(module: "analyzer", underlying: error))
            }
        }
        return SpeechActivityPreparation(
            assetStatus: String(describing: status),
            installedAssets: installedAssets,
            analysisFormat: analysisFormat,
            details: [
                "locale": locale.identifier,
                "reserved": reservation,
                "detector_asset_status": String(describing: detectorStatus),
                "transcriber_asset_status": String(describing: transcriberStatus),
                "installed_locales": await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
                    .joined(separator: ","),
            ]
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
        guard let analyzer else {
            resultsContinuation.finish()
            return
        }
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
        _ = await transcriberTask?.value
        resultsContinuation.finish()
    }

    /// The device locale if the transcriber supports it, else en_US. No reservation: the
    /// shadow is an experiment and only needs assets that are already on disk.
    private static func transcriberLocale() async throws -> Locale {
        let requested = Locale.current.identifier.isEmpty ? Locale(identifier: "en_US") : Locale.current
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) {
            return locale
        }
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) {
            return locale
        }
        throw TranscriptionSourceError.unavailable("SpeechTranscriber supports neither the device locale nor en_US")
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
