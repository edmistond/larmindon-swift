import AVFAudio
import CoreMedia
import Foundation
import Speech

#if os(macOS)
import AudioToolbox
#endif

@available(iOS 26.0, macOS 26.0, *)
public final class LiveSpeechAnalyzerTranscriptionSource: SessionAudioTranscriptionSource {
    public let name = "Live SpeechAnalyzer"
    public let results: AsyncStream<CaptionResult>
    /// Never yields: the session's shared capture drives the meter
    /// (`LevelMeterMeaning.speechActivity`). Finished on stop.
    public let levelUpdates: AsyncStream<AudioLevelSnapshot>

    private let continuation: AsyncStream<CaptionResult>.Continuation
    private let failureReporter: TranscriptionFailureReporter
    private let levelContinuation: AsyncStream<AudioLevelSnapshot>.Continuation
    private let sensitivity: VADSensitivity
    private let inputDeviceID: UInt32?
    private let profanityFilterEnabled: Bool
    private let diagnostics: DiagnosticRecorder

    private var analyzerTask: Task<Void, Never>?
    private var audioConversionTask: Task<Void, Never>?
    private var transcriberTask: Task<Void, Never>?
    private var detectorTask: Task<Void, Never>?
    private var stopPipeline: (() async -> Void)?
    private var reservedLocale: Locale?

    public init(
        sensitivity: VADSensitivity = .medium,
        inputDeviceID: UInt32? = nil,
        profanityFilterEnabled: Bool = false,
        diagnostics: DiagnosticRecorder = .shared
    ) {
        self.sensitivity = sensitivity
        self.inputDeviceID = inputDeviceID
        self.profanityFilterEnabled = profanityFilterEnabled
        self.diagnostics = diagnostics

        var capturedContinuation: AsyncStream<CaptionResult>.Continuation!
        self.results = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation
        failureReporter = TranscriptionFailureReporter(continuation: capturedContinuation)

        (levelUpdates, levelContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Apple's recognizer takes its audio from the session's shared capture; see
    /// `start(audioFrames:)`.
    public func start() async throws {
        throw TranscriptionSourceError.unavailable(
            "Apple speech recognition requires an AudioCaptureSession input stream."
        )
    }

    /// `CaptionSession` owns the microphone and passes its frames here. Called before capture
    /// starts, so the analyzer is prepared before the first frame arrives.
    func start(audioFrames: AsyncStream<CapturedAudioFrame>) async throws {
        try await startRecognizer(
            hintFormat: Self.captureHintFormat(inputDeviceID: inputDeviceID),
            audioFrames: audioFrames
        )
    }

    /// What capture is likely to deliver, so the analyzer can pick a close analysis format.
    /// Only a hint: the converter adapts to whatever format actually arrives.
    private static func captureHintFormat(inputDeviceID: UInt32?) -> AVAudioFormat? {
        #if os(macOS)
        guard
            let deviceID = inputDeviceID.map({ AudioDeviceID($0) }) ?? macOSDefaultInputDeviceID(),
            let sampleRate = try? macOSNominalSampleRate(deviceID: deviceID)
        else { return nil }
        return AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
        #else
        let session = AVAudioSession.sharedInstance()
        return AVAudioFormat(
            standardFormatWithSampleRate: session.sampleRate,
            channels: AVAudioChannelCount(max(1, session.inputNumberOfChannels))
        )
        #endif
    }

    public func stop() async {
        failureReporter.stop()
        // A source is single-use (each start builds a new one), so ending the level stream
        // lets any consumer's `for await` finish instead of waiting on cancellation.
        levelContinuation.finish()

        transcriberTask?.cancel()
        detectorTask?.cancel()
        audioConversionTask?.cancel()
        analyzerTask?.cancel()
        transcriberTask = nil
        detectorTask = nil
        audioConversionTask = nil
        analyzerTask = nil

        await stopPipeline?()
        stopPipeline = nil

        if let reservedLocale {
            await AssetInventory.release(reservedLocale: reservedLocale)
            self.reservedLocale = nil
        }
    }

    /// Prepares SpeechAnalyzer and starts feeding it `audioFrames`.
    private func startRecognizer(
        hintFormat: AVAudioFormat?,
        audioFrames: AsyncStream<CapturedAudioFrame>
    ) async throws {
        let locale = try await prepareTranscriberLocale()
        await recordStage(
            "locale_reserved",
            fields: ["locale": locale.identifier, "reserved": String(reservedLocale != nil)]
        )

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: profanityFilterEnabled ? [.etiquetteReplacements] : [],
            reportingOptions: [.fastResults, .volatileResults],
            attributeOptions: [.audioTimeRange]
        )
        // Kept for its documented job, gating the transcriber on speech to save power. Its
        // results aren't used: on iOS 27 it never reports any here (the Microphone panel never
        // showed "Speech detected"). `reportResults` stays true because Apple doesn't document
        // whether false also disables the gating. See plans/vad-gating-plan.md.
        let detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: sensitivity.speechDetectorSensitivityLevel),
            reportResults: true
        )

        let modules: [any SpeechModule] = [detector, transcriber]
        let analyzer = SpeechAnalyzer(modules: modules)
        guard
            let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: modules,
                considering: hintFormat
            ) ?? hintFormat
        else {
            throw TranscriptionSourceError.unavailable("No speech analysis audio format is available.")
        }
        // The real capture format is resolved later and may differ from the hint; the
        // converter re-creates itself whenever its input format changes, so conversion to
        // `analysisFormat` holds either way.
        let bufferConverter = DynamicAudioBufferConverter(outputFormat: analysisFormat)

        try await analyzer.prepareToAnalyze(in: analysisFormat)
        await recordStage(
            "analyzer_prepared",
            fields: [
                "analysis_sample_rate": String(analysisFormat.sampleRate),
                "analysis_channels": String(analysisFormat.channelCount),
                "hint_sample_rate": hintFormat.map { String($0.sampleRate) } ?? "none",
                "hint_channels": hintFormat.map { String($0.channelCount) } ?? "none",
            ]
        )

        var capturedInputContinuation: AsyncStream<AnalyzerInput>.Continuation!
        let inputStream = AsyncStream(
            bufferingPolicy: .bufferingNewest(32)
        ) { continuation in
            capturedInputContinuation = continuation
        }

        transcriberTask = Task { [continuation, transcriber, failureReporter] in
            do {
                try await Self.forwardResults(of: transcriber, to: continuation)
            } catch {
                failureReporter.report(error, context: "Speech transcriber error")
            }
        }

        // Drained only so any results don't pile up unread.
        detectorTask = Task { [detector] in
            do {
                for try await _ in detector.results {}
            } catch {}
        }

        let analyzerInputContinuation = capturedInputContinuation!
        stopPipeline = {
            analyzerInputContinuation.finish()
            await analyzer.cancelAndFinishNow()
        }

        // Detached: this source is main-actor isolated, and a plain Task would convert every
        // buffer on the main actor. The converter is used only by this task.
        audioConversionTask = Task.detached(priority: .userInitiated) {
            [audioFrames, bufferConverter, analyzerInputContinuation] in
            for await packet in audioFrames {
                if Task.isCancelled {
                    break
                }

                guard let analyzerBuffer = bufferConverter.convert(packet.buffer) else {
                    continue
                }

                analyzerInputContinuation.yield(
                    AnalyzerInput(buffer: analyzerBuffer)
                )
            }

            analyzerInputContinuation.finish()
        }

        analyzerTask = Task { [analyzer, inputStream, failureReporter] in
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                failureReporter.report(error, context: "SpeechAnalyzer error")
            }
        }
    }

    /// Yields each non-empty result as volatile or finalized text, each finalized range once.
    private static func forwardResults(
        of transcriber: SpeechTranscriber,
        to continuation: AsyncStream<CaptionResult>.Continuation
    ) async throws {
        var finalizedRanges = Set<String>()
        for try await result in transcriber.results {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let finalized = SpeechResultFinalization.isFinalized(
                range: result.range,
                resultsFinalizationTime: result.resultsFinalizationTime
            )
            if !finalized {
                continuation.yield(.volatile(text))
            } else if finalizedRanges.insert(result.range.stableKey).inserted {
                continuation.yield(.finalized(text))
            }
        }
    }

    private func recordStage(_ stage: String, fields: [String: String] = [:]) async {
        var fields = fields
        fields["stage"] = stage
        await diagnostics.record(
            category: "state",
            name: "speech_pipeline_stage",
            fields: fields
        )
    }

    private func prepareTranscriberLocale() async throws -> Locale {
        let requestedLocale = Locale.current.identifier.isEmpty ? Locale(identifier: "en_US") : Locale.current
        var supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        if supportedLocale == nil {
            supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US"))
        }

        guard let supportedLocale else {
            let supportedLocales = await SpeechTranscriber.supportedLocales
                .map(\.identifier)
                .sorted()
                .joined(separator: ", ")
            throw TranscriptionSourceError.unavailable(
                "SpeechTranscriber does not support \(requestedLocale.identifier). Supported locales: \(supportedLocales)"
            )
        }

        // Two failure shapes, deliberately kept apart. A *thrown* error is a real asset
        // problem and still aborts the start. A `false` return is not: it means the OS
        // declined the reservation without saying why, and it is what a long-idle process
        // starts doing after a session has been stopped — see the `larmindon-diagnostics-
        // C0F09A8C` bundle, where every start after a >75 minute background stretch failed
        // this way while `reservedLocales` was empty and en_US was installed. A reservation
        // only keeps the OS from purging assets that are already on disk, so a refusal is
        // recorded and the pipeline continues unreserved rather than refusing to start.
        let didReserve: Bool
        do {
            didReserve = try await AssetInventory.reserve(locale: supportedLocale)
        } catch {
            await recordReservationDiagnostics(
                name: "locale_reservation_failed",
                category: "error",
                locale: supportedLocale,
                extra: ["error": error.localizedDescription]
            )
            let installedLocales = await SpeechTranscriber.installedLocales
                .map(\.identifier)
                .sorted()
                .joined(separator: ", ")
            throw TranscriptionSourceError.unavailable(
                "Could not reserve SpeechAnalyzer assets for \(supportedLocale.identifier): \(error.localizedDescription). Installed SpeechTranscriber locales: \(installedLocales.isEmpty ? "none" : installedLocales)"
            )
        }

        let reservedLocales = await AssetInventory.reservedLocales
        guard didReserve || reservedLocales.contains(where: { $0.identifier == supportedLocale.identifier }) else {
            await recordReservationDiagnostics(
                name: "locale_reservation_refused",
                category: "state",
                locale: supportedLocale,
                extra: ["did_reserve": String(didReserve)]
            )
            // `reservedLocale` stays nil, so `stop()` will not release a reservation we
            // never held.
            return supportedLocale
        }

        reservedLocale = supportedLocale
        return supportedLocale
    }

    /// Everything the Speech framework will tell us about why a reservation did not happen.
    /// The previous wording nested our own guard message inside the `catch`'s wrapper, which
    /// made a refusal and a thrown error indistinguishable in an exported bundle.
    private func recordReservationDiagnostics(
        name: String,
        category: String,
        locale: Locale,
        extra: [String: String]
    ) async {
        let reservedLocales = await AssetInventory.reservedLocales
            .map(\.identifier)
            .sorted()
            .joined(separator: ", ")
        let installedLocales = await SpeechTranscriber.installedLocales
            .map(\.identifier)
            .sorted()
            .joined(separator: ", ")
        let probe = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        let moduleStatus = await AssetInventory.status(forModules: [probe])

        var fields = extra
        fields["locale"] = locale.identifier
        fields["reserved_locales"] = reservedLocales.isEmpty ? "none" : reservedLocales
        fields["maximum_reserved_locales"] = String(AssetInventory.maximumReservedLocales)
        fields["module_status"] = String(describing: moduleStatus)
        fields["installed_locales"] = installedLocales.isEmpty ? "none" : installedLocales

        await diagnostics.record(category: category, name: name, fields: fields)
    }
}

@available(iOS 26.0, macOS 26.0, *)
extension VADSensitivity {
    var speechDetectorSensitivityLevel: SpeechDetector.SensitivityLevel {
        switch self {
        case .low:
            return .low
        case .medium:
            return .medium
        case .high:
            return .high
        }
    }
}

/// The on-device level meter's state, shared by the audio tap and the transcriber task.
///
/// The tap calls `updateRawLevel` once per audio callback, about 62 times a second at 768
/// frames. Every snapshot it returns wakes the main actor, which only needs a few a second
/// for a meter and a status tracker whose thresholds are in seconds. So a snapshot is
/// returned immediately when speech state or callback size changes, and otherwise at most
/// once per `updateInterval`. Smoothing still runs on every callback, so the meter rises
/// and decays at the same speed as before; only how often it is reported changes.
final class LiveAudioState: @unchecked Sendable {
    private static let speechActivityHoldDuration: TimeInterval = 1.2
    static let defaultUpdateInterval: TimeInterval = 0.05

    private let lock = NSLock()
    private let updateInterval: TimeInterval
    private var rawInputLevel = 0.0
    private var processedInputLevel = 0.0
    private var speechActivityExpiresAt: TimeInterval?
    private var observedCallbackFrameLength: Int?
    private var lastPublishedAt: TimeInterval?
    private var lastPublishedSpeechDetected: Bool?
    private var lastPublishedFrameLength: Int?

    init(updateInterval: TimeInterval = defaultUpdateInterval) {
        self.updateInterval = max(0, updateInterval)
    }

    /// Returns a snapshot to publish, or nil when this callback's change is not worth a
    /// main-actor wakeup.
    func updateRawLevel(
        _ rawLevel: Double,
        observedCallbackFrameLength: Int,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AudioLevelSnapshot? {
        lock.lock()
        defer { lock.unlock() }

        rawInputLevel = AudioLevelMeter.smooth(previous: rawInputLevel, next: rawLevel)
        self.observedCallbackFrameLength = observedCallbackFrameLength
        let snapshot = makeSnapshot(now: now)

        let stateChanged =
            snapshot.speechDetected != lastPublishedSpeechDetected
            || observedCallbackFrameLength != lastPublishedFrameLength
        if !stateChanged, let lastPublishedAt {
            let elapsed = now - lastPublishedAt
            guard elapsed < 0 || elapsed >= updateInterval else { return nil }
        }
        markPublished(snapshot, at: now)
        return snapshot
    }

    /// Always returns a snapshot: a recognized result is a speech-state event, and results
    /// arrive far less often than audio callbacks.
    func updateSpeechActivity(
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> AudioLevelSnapshot {
        lock.lock()
        defer { lock.unlock() }

        speechActivityExpiresAt = now + Self.speechActivityHoldDuration
        let snapshot = makeSnapshot(now: now)
        markPublished(snapshot, at: now)
        return snapshot
    }

    private func markPublished(_ snapshot: AudioLevelSnapshot, at now: TimeInterval) {
        lastPublishedAt = now
        lastPublishedSpeechDetected = snapshot.speechDetected
        lastPublishedFrameLength = snapshot.observedCallbackFrameLength
    }

    private func makeSnapshot(now: TimeInterval) -> AudioLevelSnapshot {
        let speechDetected = isSpeechActive(now: now)
        let nextProcessedLevel = speechDetected ? rawInputLevel : 0
        processedInputLevel = AudioLevelMeter.smooth(previous: processedInputLevel, next: nextProcessedLevel)

        return AudioLevelSnapshot(
            rawInputLevel: rawInputLevel,
            processedInputLevel: processedInputLevel,
            speechDetected: speechDetected,
            vadState: speechDetected ? "Speech recognized" : "No speech",
            observedCallbackFrameLength: observedCallbackFrameLength
        )
    }

    private func isSpeechActive(now: TimeInterval) -> Bool {
        speechActivityExpiresAt.map { now < $0 } == true
    }
}

private extension CMTimeRange {
    var stableKey: String {
        [
            start.value,
            Int64(start.timescale),
            duration.value,
            Int64(duration.timescale),
        ]
        .map(String.init)
        .joined(separator: ":")
    }
}

extension AVAudioPCMBuffer {
    func copyPCMBuffer() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else {
            return nil
        }

        copy.frameLength = frameLength
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)

        for index in 0..<min(sourceBuffers.count, destinationBuffers.count) {
            guard let source = sourceBuffers[index].mData,
                let destination = destinationBuffers[index].mData
            else {
                continue
            }
            memcpy(destination, source, Int(sourceBuffers[index].mDataByteSize))
            destinationBuffers[index].mDataByteSize = sourceBuffers[index].mDataByteSize
        }

        return copy
    }
}
