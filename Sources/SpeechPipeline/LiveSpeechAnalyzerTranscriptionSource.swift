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
    public let levelUpdates: AsyncStream<AudioLevelSnapshot>

    private let continuation: AsyncStream<CaptionResult>.Continuation
    private let failureReporter: TranscriptionFailureReporter
    private let levelContinuation: AsyncStream<AudioLevelSnapshot>.Continuation
    private let sensitivity: VADSensitivity
    private let inputDeviceID: UInt32?
    private let bufferFrameCount: AVAudioFrameCount
    public let requestedVoiceProcessingEnabled: Bool
    public private(set) var activeVoiceProcessingEnabled: Bool?
    private let profanityFilterEnabled: Bool
    /// Only the old capture path creates it; under session capture it never exists.
    private lazy var audioEngine = AVAudioEngine()
    private var usesOwnCapture = false
    /// The old capture path's frame stream, finished on stop.
    private var ownFrameContinuation: AsyncStream<CapturedAudioFrame>.Continuation?
    private let audioState = LiveAudioState()
    private let diagnostics: DiagnosticRecorder
    private let telemetry: AudioCaptureTelemetry
    private var isCaptureRunning = false

    private var analyzerTask: Task<Void, Never>?
    private var audioConversionTask: Task<Void, Never>?
    private var transcriberTask: Task<Void, Never>?
    private var detectorTask: Task<Void, Never>?
    private var stopPipeline: (() async -> Void)?
    private var reservedLocale: Locale?
    private var stallCheckTask: Task<Void, Never>?
    private var isAudioEngineTapInstalled = false

    #if os(macOS)
    private var directAudioDeviceCapture: MacOSDirectAudioDeviceCapture?
    #endif

    public init(
        sensitivity: VADSensitivity = .medium,
        inputDeviceID: UInt32? = nil,
        bufferFrameCount: Int = AudioCaptureBufferFrames.defaultValue,
        voiceProcessingEnabled: Bool = VoiceProcessingPreference.defaultValue,
        profanityFilterEnabled: Bool = false,
        diagnostics: DiagnosticRecorder = .shared
    ) {
        self.sensitivity = sensitivity
        self.inputDeviceID = inputDeviceID
        self.bufferFrameCount = AVAudioFrameCount(
            AudioCaptureBufferFrames.clamped(bufferFrameCount)
        )
        self.requestedVoiceProcessingEnabled = voiceProcessingEnabled
        self.profanityFilterEnabled = profanityFilterEnabled
        self.diagnostics = diagnostics
        self.telemetry = AudioCaptureTelemetry(diagnostics: diagnostics)

        var capturedContinuation: AsyncStream<CaptionResult>.Continuation!
        self.results = AsyncStream { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation
        failureReporter = TranscriptionFailureReporter(continuation: capturedContinuation)

        var capturedLevelContinuation: AsyncStream<AudioLevelSnapshot>.Continuation!
        self.levelUpdates = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            capturedLevelContinuation = continuation
        }
        self.levelContinuation = capturedLevelContinuation
    }

    /// Old path: opens the microphone itself. Kept until shared capture is verified on
    /// hardware (plan 04A), then deleted.
    public func start() async throws {
        try await MicrophonePermission.ensureGranted()
        try await startSpeechAnalyzerPipeline()
    }

    /// Shared capture: `CaptionSession` owns the microphone and passes its frames here. Called
    /// before capture starts, so the analyzer is prepared before the first frame arrives.
    /// The session's capture drives the level meter (`LevelMeterMeaning.speechActivity`), so
    /// this source publishes no levels of its own.
    func start(audioFrames: AsyncStream<CapturedAudioFrame>) async throws {
        try await startRecognizer(
            hintFormat: Self.sessionCaptureHintFormat(inputDeviceID: inputDeviceID),
            audioFrames: audioFrames,
            reportsSpeechActivity: false
        )
    }

    /// What capture is likely to deliver, so the analyzer can pick a close analysis format.
    /// Only a hint: the converter adapts to whatever format actually arrives.
    private static func sessionCaptureHintFormat(inputDeviceID: UInt32?) -> AVAudioFormat? {
        #if os(macOS)
        guard let inputDeviceID else { return nil }
        let deviceID = AudioDeviceID(inputDeviceID)
        if MacOSAudioCaptureStrategy.forDevice(deviceID) == .coreAudioDevice {
            return try? MacOSDirectAudioDeviceCapture.captureFormat(deviceID: deviceID)
        }
        return try? macOSInputDeviceCaptureFormat(deviceID: deviceID)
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
        stallCheckTask?.cancel()
        stallCheckTask = nil

        #if os(macOS)
        directAudioDeviceCapture?.stop()
        directAudioDeviceCapture = nil
        #endif

        ownFrameContinuation?.finish()
        ownFrameContinuation = nil
        if usesOwnCapture {
            if isAudioEngineTapInstalled {
                audioEngine.inputNode.removeTap(onBus: 0)
                isAudioEngineTapInstalled = false
            }
            audioEngine.stop()
        }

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

        if isCaptureRunning {
            isCaptureRunning = false
            await diagnostics.record(
                category: "audio",
                name: "capture_stopped",
                fields: telemetry.snapshot().diagnosticFields
            )
        }
    }

    private func startSpeechAnalyzerPipeline() async throws {
        usesOwnCapture = true
        let inputNode = audioEngine.inputNode
        var usesDirectMacOSCapture = false
        var directCaptureFormat: AVAudioFormat?
        // macOS device format, used as the analyzer hint and as a fallback if the input
        // node reports an unusable format once the device is selected.
        var selectedDeviceFormat: AVAudioFormat?

        #if os(macOS)
        if let inputDeviceID,
            MacOSAudioCaptureStrategy.forDevice(AudioDeviceID(inputDeviceID)) == .coreAudioDevice
        {
            usesDirectMacOSCapture = true
            directCaptureFormat = try MacOSDirectAudioDeviceCapture.captureFormat(
                deviceID: AudioDeviceID(inputDeviceID)
            )
        } else if let inputDeviceID {
            selectedDeviceFormat = try macOSInputDeviceCaptureFormat(
                deviceID: AudioDeviceID(inputDeviceID)
            )
        }
        #endif

        // Only a hint for picking the analysis format. Everything from here to the engine
        // block awaits, so the engine must not be mutated yet: configuring the input node
        // and starting the engine have to stay adjacent, or an intervening HAL change
        // invalidates the configuration and `start()` fails with -10875.
        let hintFormat =
            directCaptureFormat
            ?? selectedDeviceFormat
            ?? inputNode.outputFormat(forBus: 0)

        let (ownFrames, ownFrameContinuation) = AsyncStream.makeStream(
            of: CapturedAudioFrame.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        self.ownFrameContinuation = ownFrameContinuation
        let captureContinuation = ownFrameContinuation
        try await startRecognizer(
            hintFormat: hintFormat,
            audioFrames: ownFrames,
            reportsSpeechActivity: true
        )

        let audioSink = AudioTapSink(
            levelContinuation: levelContinuation,
            audioState: audioState,
            captureContinuation: captureContinuation,
            telemetry: telemetry
        )

        // Engine configuration and start, with no `await` in between. See `hintFormat`.
        let strategy: String
        let captureFormat: AVAudioFormat
        var configuration: AudioEngineInputConfiguration?

        do {
            #if os(macOS)
            if usesDirectMacOSCapture, let inputDeviceID, let directCaptureFormat {
                strategy = "core_audio_device"
                captureFormat = directCaptureFormat
                activeVoiceProcessingEnabled = false
                let capture = try MacOSDirectAudioDeviceCapture(
                    deviceID: AudioDeviceID(inputDeviceID),
                    captureFormat: directCaptureFormat,
                    sink: audioSink
                )
                directAudioDeviceCapture = capture
                try capture.start()
            } else {
                strategy = "audio_engine"
                let resolved = try AudioEngineInputConfigurator.configure(
                    inputNode: inputNode,
                    requestedVoiceProcessingEnabled: requestedVoiceProcessingEnabled
                )
                configuration = resolved
                captureFormat = resolved.nodeFormat
                activeVoiceProcessingEnabled = resolved.activeVoiceProcessingEnabled
                try installEngineTap(on: inputNode, sink: audioSink)
            }
            #else
            strategy = "audio_engine"
            let resolved = try AudioEngineInputConfigurator.configure(
                inputNode: inputNode,
                requestedVoiceProcessingEnabled: requestedVoiceProcessingEnabled
            )
            configuration = resolved
            captureFormat = resolved.nodeFormat
            activeVoiceProcessingEnabled = resolved.activeVoiceProcessingEnabled
            try installEngineTap(on: inputNode, sink: audioSink)
            #endif
        } catch {
            await recordCaptureFailure(error, hintFormat: hintFormat)
            throw error
        }

        isCaptureRunning = true
        stallCheckTask = telemetry.scheduleStallCheck(
            fields: [
                "strategy": strategy,
                "sample_rate": String(captureFormat.sampleRate),
                "channels": String(captureFormat.channelCount),
                "voice_processing_active":
                    activeVoiceProcessingEnabled.map(String.init) ?? "false",
            ]
        )

        await diagnostics.record(
            category: "audio",
            name: "capture_started",
            fields: [
                "strategy": strategy,
                "sample_rate": String(captureFormat.sampleRate),
                "channels": String(captureFormat.channelCount),
                "format": String(describing: captureFormat.commonFormat),
                "buffer_frames": String(bufferFrameCount),
                "voice_processing_requested": String(requestedVoiceProcessingEnabled),
                "voice_processing_active":
                    activeVoiceProcessingEnabled.map(String.init) ?? "false",
                "voice_processing_skipped":
                    configuration?.voiceProcessingSkippedReason ?? "none",
                "hint_sample_rate": String(hintFormat.sampleRate),
                "hint_channels": String(hintFormat.channelCount),
            ]
        )
    }

    /// Prepares SpeechAnalyzer and starts feeding it `audioFrames`, whichever capture path
    /// produces them.
    private func startRecognizer(
        hintFormat: AVAudioFormat?,
        audioFrames: AsyncStream<CapturedAudioFrame>,
        reportsSpeechActivity: Bool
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
                "capture": usesOwnCapture ? "source" : "session",
            ]
        )

        var capturedInputContinuation: AsyncStream<AnalyzerInput>.Continuation!
        let inputStream = AsyncStream(
            bufferingPolicy: .bufferingNewest(32)
        ) { continuation in
            capturedInputContinuation = continuation
        }

        var onSpeech: (@Sendable () -> Void)?
        if reportsSpeechActivity {
            onSpeech = { @Sendable [audioState, levelContinuation] in
                levelContinuation.yield(audioState.updateSpeechActivity())
            }
        }
        let speechHandler = onSpeech
        transcriberTask = Task { [continuation, transcriber, failureReporter] in
            do {
                try await Self.forwardResults(of: transcriber, to: continuation, onSpeech: speechHandler)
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

        audioConversionTask = Task { [audioFrames, bufferConverter, analyzerInputContinuation] in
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
        to continuation: AsyncStream<CaptionResult>.Continuation,
        onSpeech: (@Sendable () -> Void)?
    ) async throws {
        var finalizedRanges = Set<String>()
        for try await result in transcriber.results {
            let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            onSpeech?()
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

    /// Installs the tap with a nil format so the node's own format is used verbatim.
    /// Passing a format that disagrees with the bus makes `installTap` raise an
    /// Objective-C exception, which Swift cannot catch and which takes the app down.
    private func installEngineTap(
        on inputNode: AVAudioInputNode,
        sink: AudioTapSink
    ) throws {
        inputNode.installTap(
            onBus: 0,
            bufferSize: bufferFrameCount,
            format: nil,
            block: makeAudioTapHandler(sink: sink)
        )
        isAudioEngineTapInstalled = true

        do {
            try audioEngine.start()
        } catch {
            throw AudioEngineConfigurationFailure(step: "engine_start", underlying: error)
        }
    }

    private func recordCaptureFailure(
        _ error: Error,
        hintFormat: AVAudioFormat
    ) async {
        let nodeFormat = audioEngine.inputNode.outputFormat(forBus: 0)
        await diagnostics.record(
            category: "error",
            name: "capture_failed",
            fields: [
                "step": (error as? AudioEngineConfigurationFailure)?.step ?? "unknown",
                "message": error.localizedDescription,
                "voice_processing_requested": String(requestedVoiceProcessingEnabled),
                "node_sample_rate": String(nodeFormat.sampleRate),
                "node_channels": String(nodeFormat.channelCount),
                "hint_sample_rate": String(hintFormat.sampleRate),
                "hint_channels": String(hintFormat.channelCount),
            ]
        )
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

struct AudioTapSink: @unchecked Sendable {
    let levelContinuation: AsyncStream<AudioLevelSnapshot>.Continuation
    let audioState: LiveAudioState
    let captureContinuation: AsyncStream<CapturedAudioFrame>.Continuation
    let telemetry: AudioCaptureTelemetry

    func handle(buffer: AVAudioPCMBuffer) {
        // One measurement pass serves both the meter and telemetry; this runs on the
        // real-time audio thread, so the buffer is walked once.
        let measurement = AudioLevelMeter.measure(from: buffer)
        if let snapshot = audioState.updateRawLevel(
            AudioLevelMeter.displayLevel(for: measurement),
            observedCallbackFrameLength: Int(buffer.frameLength)
        ) {
            levelContinuation.yield(snapshot)
        }

        let frameCount = Int(buffer.frameLength)
        guard let copiedBuffer = buffer.copyPCMBuffer() else {
            telemetry.record(
                frameCount: frameCount,
                dropped: true,
                measurement: measurement
            )
            return
        }

        let result = captureContinuation.yield(CapturedAudioFrame(buffer: copiedBuffer))
        if case .dropped = result {
            telemetry.record(
                frameCount: frameCount,
                dropped: true,
                measurement: measurement
            )
        } else {
            telemetry.record(
                frameCount: frameCount,
                dropped: false,
                measurement: measurement
            )
        }
    }
}

private func makeAudioTapHandler(
    sink: AudioTapSink
) -> (AVAudioPCMBuffer, AVAudioTime) -> Void {
    { buffer, _ in
        sink.handle(buffer: buffer)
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
