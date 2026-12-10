import AVFAudio
import Foundation
import Observation

@MainActor
@Observable
public final class CaptionSession {
    public let store: CaptionStore
    public let routeManager: AudioRouteManager
    public let microphoneCapabilities: MicrophoneCapabilityMonitor
    public let diagnostics: DiagnosticRecorder

    public private(set) var selectedSourceKind: TranscriptionSourceKind
    /// The settings the next Start uses, updated by each Start and by `requestMode` and
    /// `setVoiceProcessingPreference`. Running sessions keep what they started with.
    public private(set) var settings: SessionSettings
    public private(set) var requestedMode: TranscriptionMode {
        get { settings.provider }
        set { settings.provider = newValue }
    }
    public private(set) var activeMode: TranscriptionMode?
    public private(set) var phase: SessionPhase = .idle
    /// The banner above the captions, if any, and what raised it.
    public private(set) var notice: SessionNotice?
    /// `phase` as the text the Microphone panel shows.
    public var speechAnalyzerState: String { phase.title }
    /// The banner text, if any.
    public var lastError: String? { notice?.message }
    public private(set) var lastVolatileResult: String = ""
    public private(set) var audioLevels = AudioLevelSnapshot()
    public private(set) var activeAudioBufferFrameCount: Int?
    public private(set) var requestedVoiceProcessingEnabled: Bool {
        get { settings.capture.voiceProcessingEnabled }
        set { settings.capture.voiceProcessingEnabled = newValue }
    }
    public private(set) var activeVoiceProcessingEnabled: Bool?
    public private(set) var microphoneConfiguration = MicrophoneCaptureConfiguration()
    public private(set) var isApplyingMicrophoneConfiguration = false
    public private(set) var microphoneConfigurationError: String?
    /// True between an interruption starting and recovery resolving either way. The session
    /// is still nominally running, but no audio is arriving — without this the status line
    /// keeps claiming "Listening", and an empty caption view reads as a quiet room rather
    /// than a dead session. Always false on macOS.
    public private(set) var isInterrupted = false {
        didSet {
            if isInterrupted != oldValue { syncCaptureConnectionState() }
        }
    }
    /// True while a server provider has lost its connection and is reconnecting on its
    /// own. Capture is still running — which is what keeps a backgrounded iOS app alive
    /// long enough to reconnect — but no captions are arriving.
    public private(set) var isReconnecting = false {
        didSet {
            if isReconnecting != oldValue { syncCaptureConnectionState() }
        }
    }
    /// A low-update summary of capture health for the Start/Stop control. Written only when
    /// the state actually changes — a few times a minute at most — so, unlike `audioLevels`,
    /// it is cheap to observe from the main screen. See `CaptureStatusTracker`.
    public private(set) var captureStatus: CaptureStatus = .stopped

    /// Optional factory for exercising lifecycle transitions without live microphone access.
    @ObservationIgnored
    var sourceFactory: ((TranscriptionSourceKind, TranscriptionMode) throws -> any TranscriptionSource)?
    /// Test seam: builds the shared capture instead of opening a real input.
    @ObservationIgnored
    var captureFactory: ((TranscriptionMode) -> AudioCaptureSession)?
    private var localStopTask: Task<Void, Never>?
    private var activeSource: TranscriptionSource?
    private var activeCapture: AudioCaptureSession?
    /// Runs the processing stage between capture and the provider. It drains on its own
    /// when capture stops, so teardown only drops the reference.
    private var processingTask: Task<Void, Never>?
    /// The recording being played back instead of a microphone (plan 04D), if any.
    public private(set) var replayingRecordingName: String?
    private var activeReplay: ReplayRequest?
    private var replayRunFolder: URL?
    private var replayRun: ReplayRunMetadata?
    private var replayEndReason: String?
    /// Test seam: replay paces to real time unless a test asks otherwise.
    @ObservationIgnored
    var replayPace: RecordingReplayDriver.Pace = .realTime
    /// True while this session's audio is being saved (plan 04D). The main screen shows it.
    public private(set) var isRecording = false
    private var captionLog: RecordingCaptionLog?
    private var resultTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var captureLevelTask: Task<Void, Never>?
    private var vadSensitivity: VADSensitivity { settings.appleSpeech.vadSensitivity }
    private var audioBufferFrameCount: Int { settings.capture.bufferFrameCount }
    private var profanityFilterEnabled: Bool { settings.captions.profanityFilterEnabled }
    private var sonioxAudioEncoding: SonioxAudioEncoding { settings.soniox.audioEncoding }
    private var sonioxOpusBitRate: SonioxOpusBitRate { settings.soniox.opusBitRate }
    private var sonioxFLACSampleRate: SonioxFLACSampleRate { settings.soniox.flacSampleRate }
    private var audioRouteRecoveryTask: Task<Void, Never>?
    /// Device the running capture was started against, so device-list churn can be told
    /// apart from the selected input actually changing.
    private var activeInputDeviceID: UInt32?
    @ObservationIgnored
    var delay = AsyncDelay.continuous
    @ObservationIgnored
    private(set) var silentCaptureTask: Task<Void, Never>?
    private var didReceiveAudioSinceStart = false
    @ObservationIgnored
    private var captureStatusTracker = CaptureStatusTracker()
    /// Re-evaluates `captureStatus` while running, since several transitions are a
    /// threshold passing with no input event to trigger them.
    @ObservationIgnored
    private(set) var captureStatusTask: Task<Void, Never>?
    /// Time source for capture status thresholds; tests substitute a manual clock.
    @ObservationIgnored
    var captureStatusClock: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// When `audioLevels` was last written for a level-only change. See `publishAudioLevels`.
    private var lastLevelOnlyPublish: ContinuousClock.Instant?
    /// Minimum spacing between level-only writes. Capture delivers a snapshot per buffer
    /// (about 60/s at the default 768 frames); the meter reads fine at 20/s.
    private static let levelOnlyPublishInterval: Duration = .milliseconds(50)
    /// How long a Clear can be undone.
    public static let clearUndoWindow: Duration = .seconds(5)

    /// True from a Clear that removed finalized text until it is undone, the window
    /// expires, or another Clear replaces it.
    public private(set) var canUndoClear = false
    private var clearedChunks: [TranscriptChunk] = []
    private var clearedSpeakerNames: [SpeakerKey: String] = [:]
    @ObservationIgnored
    private(set) var clearUndoExpiryTask: Task<Void, Never>?
    private var transitionTask: Task<Void, Never>?
    private var transitionGeneration = 0
    private let credentialStore: any ProviderCredentialStore
    private let networkPathMonitor: NetworkPathDiagnosticMonitor
    private let environmentMonitor: AppEnvironmentDiagnosticMonitor
    private let failureNotifier: any CaptionFailureNotifying

    #if os(iOS)
    /// Captured when an interruption begins, because by the time it ends the session has
    /// already been torn down and `store.isRunning` can no longer answer "were we supposed
    /// to be captioning?". Without it, a call ending after the user had stopped captions
    /// would start recording on its own.
    private var wasRunningBeforeInterruption = false
    private var interruptionAttempt = 0
    @ObservationIgnored
    private(set) var interruptionRecoveryTask: Task<Void, Never>?
    private var didPrepareFailureNotifier = false
    #endif

    public init(
        store: CaptionStore = CaptionStore(),
        routeManager: AudioRouteManager = AudioRouteManager(),
        selectedSourceKind: TranscriptionSourceKind = .live,
        requestedMode: TranscriptionMode = .appleSpeech,
        vadSensitivity: VADSensitivity = .medium,
        audioBufferFrameCount: Int = AudioCaptureBufferFrames.defaultValue,
        voiceProcessingEnabled: Bool = VoiceProcessingPreference.defaultValue,
        profanityFilterEnabled: Bool = false,
        sonioxAudioEncoding: SonioxAudioEncoding = SonioxAudioEncoding.defaultValue,
        sonioxOpusBitRate: SonioxOpusBitRate = SonioxOpusBitRate.defaultValue,
        sonioxFLACSampleRate: SonioxFLACSampleRate = SonioxFLACSampleRate.defaultValue,
        diagnostics: DiagnosticRecorder = .shared,
        credentialStore: any ProviderCredentialStore =
            KeychainProviderCredentialStore(),
        failureNotifier: any CaptionFailureNotifying =
            UserNotificationCaptionFailureNotifier()
    ) {
        self.store = store
        self.routeManager = routeManager
        self.diagnostics = diagnostics
        self.credentialStore = credentialStore
        self.failureNotifier = failureNotifier
        self.networkPathMonitor = NetworkPathDiagnosticMonitor(
            recorder: diagnostics
        )
        self.environmentMonitor = AppEnvironmentDiagnosticMonitor(
            recorder: diagnostics
        )
        self.microphoneCapabilities = MicrophoneCapabilityMonitor(routeManager: routeManager)
        self.selectedSourceKind = selectedSourceKind
        self.settings = SessionSettings(
            provider: requestedMode,
            capture: CaptureSettings(
                bufferFrameCount: audioBufferFrameCount,
                voiceProcessingEnabled: voiceProcessingEnabled
            ),
            appleSpeech: AppleSpeechSettings(vadSensitivity: vadSensitivity),
            soniox: SonioxSettings(
                audioEncoding: sonioxAudioEncoding,
                opusBitRate: sonioxOpusBitRate,
                flacSampleRate: sonioxFLACSampleRate
            ),
            captions: CaptionSettings(profanityFilterEnabled: profanityFilterEnabled)
        )

        routeManager.onRouteChange = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.recordCurrentAudioRoute(reason: "route_change")
            }
        }

        #if os(macOS)
        routeManager.onInputAvailabilityChange = { [weak self] change in
            self?.handleAudioInputAvailabilityChange(change)
        }
        #endif

        #if os(iOS)
        routeManager.onAudioInterruption = { [weak self] event in
            self?.handleAudioInterruption(event)
        }
        #endif
    }

    /// Asks the session's credential store, the same one Start uses. A Keychain read, so
    /// call it when credentials may have changed, not from a view body.
    public func credentialReadiness(for provider: TranscriptionMode) -> CredentialReadiness {
        credentialStore.readiness(for: provider)
    }

    /// Includes transitions before `isRunning` becomes true and interrupted sessions.
    public var canStartIfIdle: Bool {
        !store.isRunning && transitionTask == nil && localStopTask == nil && !isInterrupted
    }

    /// A launcher must never turn an existing session into a restart or a Stop.
    @discardableResult
    public func startIfIdle(kind: TranscriptionSourceKind? = nil, settings: SessionSettings) -> Bool {
        guard canStartIfIdle else { return false }
        start(kind: kind, settings: settings)
        return true
    }

    /// Compatibility adapter: each non-nil argument overrides the current `settings`.
    @discardableResult
    public func startIfIdle(
        kind: TranscriptionSourceKind? = nil,
        mode: TranscriptionMode? = nil,
        vadSensitivity: VADSensitivity? = nil,
        audioBufferFrameCount: Int? = nil,
        voiceProcessingEnabled: Bool? = nil,
        profanityFilterEnabled: Bool? = nil,
        sonioxAudioEncoding: SonioxAudioEncoding? = nil,
        sonioxOpusBitRate: SonioxOpusBitRate? = nil,
        sonioxFLACSampleRate: SonioxFLACSampleRate? = nil
    ) -> Bool {
        guard canStartIfIdle else { return false }
        start(
            kind: kind, mode: mode, vadSensitivity: vadSensitivity,
            audioBufferFrameCount: audioBufferFrameCount,
            voiceProcessingEnabled: voiceProcessingEnabled,
            profanityFilterEnabled: profanityFilterEnabled,
            sonioxAudioEncoding: sonioxAudioEncoding,
            sonioxOpusBitRate: sonioxOpusBitRate,
            sonioxFLACSampleRate: sonioxFLACSampleRate)
        return true
    }

    /// Compatibility adapter: each non-nil argument overrides the current `settings`.
    public func start(
        kind: TranscriptionSourceKind? = nil,
        mode: TranscriptionMode? = nil,
        vadSensitivity: VADSensitivity? = nil,
        audioBufferFrameCount: Int? = nil,
        voiceProcessingEnabled: Bool? = nil,
        profanityFilterEnabled: Bool? = nil,
        sonioxAudioEncoding: SonioxAudioEncoding? = nil,
        sonioxOpusBitRate: SonioxOpusBitRate? = nil,
        sonioxFLACSampleRate: SonioxFLACSampleRate? = nil
    ) {
        var next = settings
        if let mode { next.provider = mode }
        if let vadSensitivity { next.appleSpeech.vadSensitivity = vadSensitivity }
        if let audioBufferFrameCount { next.capture.bufferFrameCount = audioBufferFrameCount }
        if let voiceProcessingEnabled { next.capture.voiceProcessingEnabled = voiceProcessingEnabled }
        if let profanityFilterEnabled { next.captions.profanityFilterEnabled = profanityFilterEnabled }
        if let sonioxAudioEncoding { next.soniox.audioEncoding = sonioxAudioEncoding }
        if let sonioxOpusBitRate { next.soniox.opusBitRate = sonioxOpusBitRate }
        if let sonioxFLACSampleRate { next.soniox.flacSampleRate = sonioxFLACSampleRate }
        start(kind: kind, settings: next)
    }

    /// Starts, or restarts, with `settings`. The values are captured now; later changes to
    /// preferences apply at the next Start.
    public func start(kind: TranscriptionSourceKind? = nil, settings: SessionSettings) {
        beginStart(kind: kind, settings: settings, replay: nil)
    }

    /// Plays a saved recording through the live pipeline in place of the microphone: the
    /// processing stage and the selected provider run exactly as they do live. Each run
    /// writes its captions and settings to `<recording>/replays/` for scoring. A replay is
    /// never itself recorded. It stops on its own at the end of the recording.
    public func startReplay(of folder: URL, settings: SessionSettings) throws {
        let request = try ReplayRequest(folder: folder)
        var settings = settings
        settings.recording.enabled = false
        beginStart(kind: .live, settings: settings, replay: request)
    }

    private func beginStart(kind: TranscriptionSourceKind?, settings: SessionSettings, replay: ReplayRequest?) {
        let sourceKind = kind ?? selectedSourceKind
        let requestedMode = settings.provider
        selectedSourceKind = sourceKind
        self.settings = settings

        #if os(iOS)
        // A deliberate Start supersedes whatever recovery was in flight.
        cancelInterruptionRecovery()
        #endif

        transitionGeneration += 1
        let generation = transitionGeneration
        transitionTask?.cancel()
        transitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if generation == transitionGeneration { transitionTask = nil }
            }
            await performStart(
                sourceKind: sourceKind,
                mode: requestedMode,
                generation: generation,
                replay: replay
            )
        }
    }

    private func performStart(
        sourceKind: TranscriptionSourceKind,
        mode: TranscriptionMode,
        generation: Int,
        preserveRunningState: Bool = false,
        replay: ReplayRequest? = nil
    ) async {
        // Recorded before the teardown rather than after it. `stopActive` can take seconds,
        // and if a provider teardown stalls this is the only evidence that Start was pressed
        // at all — otherwise a stuck stop looks like an empty log with nothing after it.
        await diagnostics.record(
            category: "state",
            name: "transcription_start_requested",
            fields: [
                "requested_mode": mode.rawValue,
                "generation": String(generation),
            ]
        )

        guard generation == transitionGeneration, !Task.isCancelled else { return }
        await stopActive(
            cancelAudioRouteRecovery: true,
            preserveRunningState: preserveRunningState
        )
        guard generation == transitionGeneration, !Task.isCancelled else {
            return
        }
        activeReplay = replay
        replayingRecordingName = replay?.name

        do {
            let source = try makeSource(kind: sourceKind, mode: mode)
            activeSource = source
            // Every source starts a new provider stream, restarts included.
            store.beginSpeakerScope()
            activeAudioBufferFrameCount = sourceKind == .live ? self.audioBufferFrameCount : nil
            store.isRunning = true
            notice = nil
            isReconnecting = false
            phase = .starting(sourceName: source.name)
            activeMode = nil
            captureStatusTracker.start(mode: mode, at: captureStatusClock())
            publishCaptureStatus()
            startCaptureStatusTicker(generation: generation)

            await diagnostics.record(
                category: "state",
                name: "transcription_starting",
                fields: [
                    "requested_mode": mode.rawValue,
                    "source": source.name,
                    "generation": String(generation),
                ]
            )

            guard generation == transitionGeneration, !Task.isCancelled else { return }
            resultTask = Task { @MainActor [weak self, source] in
                for await result in source.results {
                    guard let self, !Task.isCancelled,
                        generation == self.transitionGeneration
                    else { return }
                    self.handle(result)
                }
            }

            didReceiveAudioSinceStart = false
            levelTask = Task { @MainActor [weak self, source] in
                for await snapshot in source.levelUpdates {
                    guard let self, !Task.isCancelled,
                        generation == self.transitionGeneration
                    else { return }
                    self.receiveAudioLevels(snapshot)
                }
            }

            if sourceKind == .live, replay == nil {
                guard try await prepareLiveCaptureRoute(generation: generation) else { return }
            }

            guard generation == transitionGeneration, !Task.isCancelled else { return }
            if sourceKind == .live, mode.consumesSessionAudio {
                guard
                    try await startWithSessionCapture(
                        source: source,
                        mode: mode,
                        generation: generation
                    )
                else { return }
            } else {
                try await source.start()
            }

            guard generation == transitionGeneration,
                !Task.isCancelled
            else {
                await source.stop()
                return
            }
            activeMode = mode
            phase = .running(sourceName: source.name)
            startSilentCaptureWatchdog(generation: generation)
            captureStatusTracker.captureDidStart(at: captureStatusClock())
            refreshCaptureStatus()
            // Memory and thermal sampling runs only while captioning — that's the window
            // where a background kill would actually cost something.
            environmentMonitor.startSampling()
            #if os(iOS)
            prepareFailureNotifierIfNeeded(sourceKind: sourceKind)
            #endif
            microphoneCapabilities.refresh()
            await diagnostics.record(
                category: "state",
                name: "transcription_running",
                fields: [
                    "active_mode": mode.rawValue,
                    "provider": mode.diagnosticProviderID,
                ]
            )
        } catch {
            guard generation == transitionGeneration, !Task.isCancelled else { return }
            notice = SessionNotice(.error, error.localizedDescription)
            phase = .failed
            await diagnostics.record(
                category: "error",
                name: "transcription_start_failed",
                fields: [
                    "requested_mode": mode.rawValue,
                    "message": error.localizedDescription,
                ]
            )
            guard generation == transitionGeneration, !Task.isCancelled else { return }
            await stopActive(cancelAudioRouteRecovery: true)
            guard generation == transitionGeneration, !Task.isCancelled else { return }
            requestedMode = mode
            phase = .failed
            notice = SessionNotice(.error, error.localizedDescription)
        }
    }

    public func stop() async {
        transitionGeneration += 1
        transitionTask?.cancel()
        transitionTask = nil
        #if os(iOS)
        // Disarm any pending resume. Stopping captions *during* a phone call and having
        // them come back when the call ends would be the app deciding to record on its own.
        cancelInterruptionRecovery()
        #endif
        await stopActive(cancelAudioRouteRecovery: true)
    }

    #if os(iOS)
    /// Asks for notification permission the first time a live session actually runs.
    ///
    /// Not at launch — there's no reason to prompt for a permission that only matters once
    /// captions are running. Not on first backgrounding either, tempting as that is: the
    /// system prompt can't be presented while the app is in the background, so the request
    /// would be silently denied at exactly the moment it became relevant.
    private func prepareFailureNotifierIfNeeded(sourceKind: TranscriptionSourceKind) {
        guard sourceKind == .live, !didPrepareFailureNotifier else { return }
        didPrepareFailureNotifier = true
        Task { @MainActor [failureNotifier] in
            await failureNotifier.prepare()
        }
    }

    private func cancelInterruptionRecovery() {
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = nil
        wasRunningBeforeInterruption = false
        interruptionAttempt = 0
        isInterrupted = false
    }
    #endif

    private func stopActive(
        cancelAudioRouteRecovery: Bool,
        preserveRunningState: Bool = false
    ) async {
        if cancelAudioRouteRecovery {
            audioRouteRecoveryTask?.cancel()
            audioRouteRecoveryTask = nil
        }
        if !preserveRunningState {
            store.isRunning = false
            markCaptureStopped()
        }
        // Join only microphone/local teardown. This task owns all session-state writes,
        // so an older Stop cannot release the audio session belonging to a new Start.
        if let localStopTask {
            await localStopTask.value
            return
        }
        let task = Task { @MainActor in
            await self.performLocalStop(preserveRunningState: preserveRunningState)
            self.localStopTask = nil
        }
        localStopTask = task
        await task.value
    }

    private func performLocalStop(preserveRunningState: Bool) async {
        // Tearing a provider down can take seconds — Soniox waits on the server closing
        // the socket. The Start/Stop button reads `store.isRunning`, so clear the visible
        // state up front rather than after the teardown, or Stop looks like it did
        // nothing and gets pressed again.
        //
        // Interruption recovery is the exception: it stops and starts as one motion, and
        // flipping this would flash the button to Start mid-recovery for a session the
        // user never asked to stop.
        if !preserveRunningState {
            store.isRunning = false
        }
        // Same exception for the status: mid-recovery it reads Stalled (from
        // `isInterrupted`), never a Stopped the user didn't ask for.
        if !preserveRunningState || !store.isRunning {
            markCaptureStopped()
        }
        captureStatusTask?.cancel()
        captureStatusTask = nil
        audioLevels = AudioLevelSnapshot()
        lastLevelOnlyPublish = nil
        isReconnecting = false
        activeMode = nil
        activeInputDeviceID = nil
        activeAudioBufferFrameCount = nil
        activeVoiceProcessingEnabled = nil

        captureLevelTask?.cancel()
        captureLevelTask = nil
        silentCaptureTask?.cancel()
        silentCaptureTask = nil
        environmentMonitor.stopSampling()
        // Stop consuming results before the source shuts down, so anything it emits on
        // the way out cannot be mistaken for a live failure and restart the teardown.
        resultTask?.cancel()
        resultTask = nil
        levelTask?.cancel()
        levelTask = nil

        let capture = activeCapture
        let source = activeSource
        activeCapture = nil
        activeSource = nil
        processingTask = nil
        captionLog?.appendUnfinalized(store.volatileCaptions)
        captionLog = nil
        if isRecording { AudioRecordingStore.activeFolder = nil }
        isRecording = false
        if activeReplay != nil { finishReplayRun() }
        await CaptionSessionTeardown.stopLocalResources(capture: capture, source: source) {
            routeManager.releaseAudioSession()
        }
        if let source = source as? any BackgroundFinishingTranscriptionSource {
            // Captures only the retired provider: completion cannot touch this session,
            // its audio route, or the replacement provider. Soniox retains its watchdog.
            Task { await source.stop() }
        }
        if !preserveRunningState || !store.isRunning {
            phase = .stopped
            // These describe a live session; once it has stopped they are stale. Errors,
            // interruption give-up, and a disconnected input stay up to explain the stop.
            if let source = notice?.source, source == .reconnecting || source == .silentCapture {
                notice = nil
            }
        }
        microphoneCapabilities.refresh()
        await diagnostics.record(
            category: "state",
            name: "transcription_stopped",
            fields: ["requested_mode": requestedMode.rawValue]
        )
    }

    public func requestMode(_ mode: TranscriptionMode) {
        let didChange = requestedMode != mode
        requestedMode = mode
        if store.isRunning, didChange || activeMode != mode {
            start(kind: selectedSourceKind, mode: mode)
        }
    }

    public func inputSelectionDidChange() {
        adoptMicrophoneConfigurationForCurrentInput()
        microphoneConfigurationError = nil
        microphoneCapabilities.refresh()

        if store.isRunning, selectedSourceKind == .live {
            start(kind: selectedSourceKind, mode: requestedMode)
        }
    }

    public func setVoiceProcessingPreference(_ enabled: Bool) {
        requestedVoiceProcessingEnabled = enabled
    }

    /// Clears immediately. Finalized chunks are held for `clearUndoWindow` so `undoClear()`
    /// can bring them back. The volatile tail is not held: the provider keeps revising it
    /// and will resend that text.
    public func clear() {
        let cleared = store.finalizedChunks
        let clearedNames = store.speakerNames
        store.clear()
        lastVolatileResult = ""

        guard !cleared.isEmpty else {
            // Nothing to bring back, and a clear of an empty store must not leave an
            // earlier stash offered as if it belonged to this one.
            discardClearedChunks()
            return
        }

        clearedChunks = cleared
        clearedSpeakerNames = clearedNames
        setCanUndoClear(true)
        let chunkCount = cleared.count
        Task { @MainActor [weak self] in
            await self?.diagnostics.record(
                category: "state",
                name: "captions_cleared",
                fields: ["chunk_count": String(chunkCount)]
            )
        }

        clearUndoExpiryTask?.cancel()
        clearUndoExpiryTask = Task { @MainActor [weak self, delay] in
            try? await delay.sleep(Self.clearUndoWindow)
            guard let self, !Task.isCancelled else { return }
            discardClearedChunks()
        }
    }

    /// Restores what the last `clear()` removed, ahead of anything finalized since.
    public func undoClear() {
        guard canUndoClear else { return }
        let restored = clearedChunks
        let restoredNames = clearedSpeakerNames
        discardClearedChunks()
        store.restoreCleared(restored)
        store.restoreClearedSpeakerNames(restoredNames)

        let chunkCount = restored.count
        Task { @MainActor [weak self] in
            await self?.diagnostics.record(
                category: "state",
                name: "captions_clear_undone",
                fields: ["chunk_count": String(chunkCount)]
            )
        }
    }

    private func discardClearedChunks() {
        clearUndoExpiryTask?.cancel()
        clearUndoExpiryTask = nil
        clearedChunks = []
        clearedSpeakerNames = [:]
        setCanUndoClear(false)
    }

    private func setCanUndoClear(_ value: Bool) {
        if canUndoClear != value { canUndoClear = value }
    }

    public func dumpRouteInfoToConsole() {
        routeManager.dumpRouteInfoToConsole()
    }

    public func prepareMicrophoneControls() async {
        guard !store.isRunning else {
            microphoneCapabilities.refresh()
            return
        }

        do {
            try await routeManager.configureForInputSelection(configuration: microphoneConfiguration)
            try await restoreMicrophoneConfigurationForCurrentInput()
            microphoneConfigurationError = nil
        } catch {
            microphoneConfigurationError = error.localizedDescription
        }
        microphoneCapabilities.refresh()
    }

    public func releaseMicrophoneControls() {
        // A widget may dismiss the panel while its new session is still starting.
        guard canStartIfIdle else { return }
        routeManager.releaseAudioSession()
        microphoneCapabilities.refresh()
    }

    @discardableResult
    public func applyMicrophoneConfiguration(
        _ configuration: MicrophoneCaptureConfiguration
    ) async -> Bool {
        guard !isApplyingMicrophoneConfiguration else { return false }

        var resolvedConfiguration = configuration
        if resolvedConfiguration.inputPortID == nil {
            resolvedConfiguration.inputPortID = routeManager.currentRouteInputs.first?.id
        }

        let shouldRestart = store.isRunning
        let previousConfiguration = microphoneConfiguration
        isApplyingMicrophoneConfiguration = true
        microphoneConfigurationError = nil
        defer { isApplyingMicrophoneConfiguration = false }

        if shouldRestart {
            await stop()
        }

        do {
            try await routeManager.configureForInputSelection(configuration: resolvedConfiguration)
            microphoneConfiguration = resolvedConfiguration
            saveMicrophoneConfiguration(resolvedConfiguration)
            microphoneCapabilities.refresh()

            if shouldRestart {
                start(kind: selectedSourceKind, mode: requestedMode)
            }
            return true
        } catch {
            microphoneConfigurationError = error.localizedDescription
            try? await routeManager.configureForInputSelection(configuration: previousConfiguration)
            microphoneCapabilities.refresh()

            if shouldRestart {
                start(kind: selectedSourceKind, mode: requestedMode)
            }
            return false
        }
    }

    private func makeSource(
        kind: TranscriptionSourceKind,
        mode: TranscriptionMode
    ) throws -> TranscriptionSource {
        if let sourceFactory { return try sourceFactory(kind, mode) }
        switch kind {
        case .fake:
            return FakeTranscriptionSource()
        case .live:
            switch mode {
            case .appleSpeech:
                return LiveSpeechAnalyzerTranscriptionSource(
                    sensitivity: vadSensitivity,
                    inputDeviceID: routeManager.preferredInputDeviceID,
                    profanityFilterEnabled: profanityFilterEnabled
                )
            case .soniox:
                guard
                    let key = try credentialStore.credential(
                        for: .soniox
                    ), !key.isEmpty
                else {
                    throw TranscriptionSourceError.unavailable(
                        "Soniox API key not configured. Add it in Settings."
                    )
                }
                return SonioxTranscriptionSource(
                    apiKey: key,
                    diagnostics: diagnostics,
                    audioEncoding: sonioxAudioEncoding,
                    opusBitRate: sonioxOpusBitRate,
                    flacSampleRate: sonioxFLACSampleRate,
                    profanityFilterEnabled: profanityFilterEnabled
                )
            }
        }
    }

    private func restoreMicrophoneConfigurationForCurrentInput() async throws {
        #if os(iOS)
        let previousConfiguration = microphoneConfiguration
        adoptMicrophoneConfigurationForCurrentInput()
        guard microphoneConfiguration != previousConfiguration else { return }

        try await routeManager.configureForInputSelection(configuration: microphoneConfiguration)
        #endif
    }

    private func adoptMicrophoneConfigurationForCurrentInput() {
        #if os(iOS)
        routeManager.refresh()
        guard
            let inputPortID = routeManager.preferredInputID
                ?? routeManager.currentRouteInputs.first?.id
        else {
            return
        }

        microphoneConfiguration = Self.resolvedMicrophoneConfiguration(
            inputPortID: inputPortID,
            storedConfiguration: MicrophoneConfigurationStore.load(inputPortID: inputPortID)
        )
        #endif
    }

    static func resolvedMicrophoneConfiguration(
        inputPortID: String,
        storedConfiguration: MicrophoneCaptureConfiguration?
    ) -> MicrophoneCaptureConfiguration {
        guard let storedConfiguration,
            storedConfiguration.inputPortID == inputPortID
        else {
            return MicrophoneCaptureConfiguration(inputPortID: inputPortID)
        }
        return storedConfiguration
    }

    private func saveMicrophoneConfiguration(_ configuration: MicrophoneCaptureConfiguration) {
        #if os(iOS)
        guard let inputPortID = configuration.inputPortID else { return }
        MicrophoneConfigurationStore.save(configuration, inputPortID: inputPortID)
        #endif
    }

    private func handle(_ result: CaptionResult) {
        // The meter's colour follows results, not loudness (see `LevelMeterMeaning`).
        // Without session capture this is a no-op and the provider drives its own meter.
        if result.carriesTranscription {
            activeCapture?.noteProviderActivity()
        }
        captureStatusTracker.received(result, at: captureStatusClock())
        refreshCaptureStatus()

        switch result {
        case .volatile(let text):
            lastVolatileResult = text
            store.replaceVolatile(text)
        case .finalized(let text):
            store.appendFinalized(text)
            captionLog?.append(text)
        case .volatileSegments(let segments):
            lastVolatileResult = segments.map(\.text).joined(separator: "\n")
            store.replaceVolatile(segments)
        case .finalizedSegments(let segments):
            store.appendFinalized(segments)
            captionLog?.append(segments)
        case .failure, .connectionInterrupted, .connectionRestored, .speakerNumberingRestarted:
            handleProviderStatus(result)
        }
    }

    /// The results that carry no words: provider failure, connection state, and a new
    /// stream's speaker numbering.
    private func handleProviderStatus(_ result: CaptionResult) {
        switch result {
        case .volatile, .finalized, .volatileSegments, .finalizedSegments:
            return
        case .failure(let message):
            isReconnecting = false
            notice = SessionNotice(.error, message)
            phase = .failed
            scheduleFailureStop()
            // When this happens with the app in the background, `lastError` goes unread
            // and the session is gone. The notifier stays quiet in the foreground.
            Task { @MainActor [failureNotifier] in
                await failureNotifier.notifyCaptionsStopped(message: message)
            }
        case .connectionInterrupted(let message):
            isReconnecting = true
            notice = SessionNotice(.reconnecting, message)
            phase = .reconnecting
        case .speakerNumberingRestarted:
            store.beginSpeakerScope()
        case .connectionRestored:
            isReconnecting = false
            if notice?.source == .reconnecting { notice = nil }
            if let activeSource { phase = .running(sourceName: activeSource.name) }
        }
    }

    /// Both provider-owned and session-owned capture report through this boundary.
    /// Receiving even an unchanged, zero-level buffer proves capture is delivering audio;
    /// meter deduplication and display throttling must not hide that from the watchdog.
    func receiveAudioLevels(_ snapshot: AudioLevelSnapshot) {
        didReceiveAudioSinceStart = true
        if notice?.source == .silentCapture { notice = nil }
        captureStatusTracker.audioArrived(
            silent: CaptureStatusTracker.isEffectivelySilent(snapshot),
            at: captureStatusClock()
        )
        refreshCaptureStatus()
        publishAudioLevels(snapshot)
    }

    private func refreshCaptureStatus() {
        _ = captureStatusTracker.evaluate(at: captureStatusClock())
        publishCaptureStatus()
    }

    private func markCaptureStopped() {
        captureStatusTracker.stop(at: captureStatusClock())
        publishCaptureStatus()
    }

    private func syncCaptureConnectionState() {
        captureStatusTracker.setConnectionState(
            reconnecting: isReconnecting,
            interrupted: isInterrupted,
            at: captureStatusClock()
        )
        publishCaptureStatus()
    }

    /// Copies the tracker's status out, writing only on a change: every write to an
    /// `@Observable` property invalidates its readers, and this one is on the main screen.
    private func publishCaptureStatus() {
        let next = captureStatusTracker.status
        guard next != captureStatus else { return }
        let previous = captureStatus
        captureStatus = next
        let requestedMode = requestedMode.rawValue
        Task { @MainActor [diagnostics] in
            await diagnostics.record(
                category: "state",
                name: "capture_status_changed",
                fields: [
                    "from": previous.rawValue,
                    "to": next.rawValue,
                    "requested_mode": requestedMode,
                ]
            )
        }
    }

    /// Thresholds pass without an input event — no audio at all is exactly that case — so
    /// the status is re-evaluated about once a second while a session runs.
    private func startCaptureStatusTicker(generation: Int) {
        captureStatusTask?.cancel()
        captureStatusTask = Task { @MainActor [weak self, delay] in
            while !Task.isCancelled {
                do {
                    try await delay.sleep(.seconds(1))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, generation == transitionGeneration else {
                    return
                }
                refreshCaptureStatus()
            }
        }
    }

    /// Writes a level snapshot to `audioLevels`, thinning out pure level changes.
    ///
    /// Every write to an `@Observable` property invalidates the views that read it, and
    /// capture yields one snapshot per audio buffer. The meter is a first-class signal for
    /// a user who cannot hear the input, so anything that changes its *meaning* — speech
    /// detected or not, the VAD label, the observed buffer size — is published immediately.
    /// Only a snapshot that differs by level alone is rate-limited.
    private func publishAudioLevels(_ snapshot: AudioLevelSnapshot) {
        guard snapshot != audioLevels else { return }

        let now = ContinuousClock.now
        let isLevelOnlyChange =
            snapshot.speechDetected == audioLevels.speechDetected
            && snapshot.vadState == audioLevels.vadState
            && snapshot.observedCallbackFrameLength == audioLevels.observedCallbackFrameLength

        if isLevelOnlyChange,
            let lastLevelOnlyPublish,
            now - lastLevelOnlyPublish < Self.levelOnlyPublishInterval
        {
            return
        }

        audioLevels = snapshot
        lastLevelOnlyPublish = now
    }

    /// Capture can start cleanly and still deliver no audio at all, which otherwise shows
    /// up only as a level meter that never moves. Say so rather than looking hung.
    private func startSilentCaptureWatchdog(generation: Int) {
        silentCaptureTask?.cancel()
        silentCaptureTask = Task { @MainActor [weak self, delay] in
            try? await delay.sleep(.seconds(3))
            guard let self,
                !Task.isCancelled,
                generation == transitionGeneration,
                store.isRunning,
                !didReceiveAudioSinceStart
            else {
                return
            }

            let inputName = routeManager.currentInputName
            #if os(iOS)
            let warning =
                requestedVoiceProcessingEnabled
                ? """
                No audio is arriving from “\(inputName)”. Try turning off voice \
                processing in Settings, then Stop and Start.
                """
                : "No audio is arriving from “\(inputName)”."
            #else
            let warning = "No audio is arriving from “\(inputName)”."
            #endif
            notice = SessionNotice(.silentCapture, warning)
        }
    }

    /// Points the audio route at the selected input. Returns false when a newer transition
    /// superseded this one. Replay skips it: no microphone is involved.
    private func prepareLiveCaptureRoute(generation: Int) async throws -> Bool {
        adoptMicrophoneConfigurationForCurrentInput()
        try await routeManager.configureForCapture(
            configuration: microphoneConfiguration,
            voiceProcessingEnabled: requestedVoiceProcessingEnabled
        )
        guard generation == transitionGeneration, !Task.isCancelled else { return false }
        activeInputDeviceID = routeManager.preferredInputDeviceID
        routeManager.refresh()
        await recordCurrentAudioRoute(reason: "capture_start")
        return true
    }

    /// Starts an audio-consuming provider on a new `AudioCaptureSession`. The provider gets
    /// the frame stream before capture starts, so no audio is missed. Returns false when a
    /// newer transition superseded this one; the provider has been stopped in that case.
    private func startWithSessionCapture(
        source: any TranscriptionSource,
        mode: TranscriptionMode,
        generation: Int
    ) async throws -> Bool {
        guard let audioSource = source as? any SessionAudioTranscriptionSource else {
            throw TranscriptionSourceError.unavailable(
                "\(mode.providerName) can’t take audio from the app’s capture."
            )
        }
        let noiseReduction = await loadNoiseReduction()
        guard generation == transitionGeneration, !Task.isCancelled else {
            await audioSource.stop()
            return false
        }
        let capture =
            replayCapture(mode: mode, generation: generation)
            ?? captureFactory?(mode)
            ?? AudioCaptureSession(
                inputDeviceID: routeManager.preferredInputDeviceID,
                bufferFrameCount: audioBufferFrameCount,
                voiceProcessingEnabled: requestedVoiceProcessingEnabled,
                levelMeter: mode.levelMeter,
                diagnostics: diagnostics
            )
        activeCapture = capture
        captureLevelTask = Task {
            for await snapshot in capture.levelUpdates {
                guard !Task.isCancelled, generation == self.transitionGeneration else { return }
                self.receiveAudioLevels(snapshot)
            }
        }
        let recorder = await makeRecorderIfEnabled(mode: mode)
        let processing = AudioProcessingStage(
            voiceProcessingRequested: activeReplay?.voiceProcessingInAudio ?? requestedVoiceProcessingEnabled,
            inputKind: activeReplay?.inputKind ?? routeManager.currentRouteInputs.first?.kind ?? "unknown",
            source: activeReplay == nil ? "live" : "replay",
            tapsInput: recorder != nil,
            diagnostics: diagnostics,
            makeProcessors: {
                guard let noiseReduction, let processor = try? LocalVQEProcessor(model: noiseReduction) else {
                    return []
                }
                return [processor]
            }
        )
        if let replay = activeReplay {
            beginReplayRun(replay, mode: mode, processing: processing.profile)
        }
        processingTask = Task { await processing.run(input: capture.frames) }
        if let recorder, let tap = processing.inputTap {
            // Finishes on its own: capture stop ends the stage, which ends the tap.
            Task { [processing] in
                await recorder.run(frames: tap)
                let statistics = await processing.currentStatistics()
                await recorder.finish(framesLost: statistics.tapOverflowed + statistics.tapCopyFailures)
            }
            captionLog = RecordingCaptionLog(folder: recorder.folder, startedAt: .now)
            isRecording = true
            AudioRecordingStore.activeFolder = recorder.folder
        }
        try await audioSource.start(audioFrames: processing.frames)
        guard generation == transitionGeneration, !Task.isCancelled else {
            await audioSource.stop()
            return false
        }
        try await capture.start()
        activeVoiceProcessingEnabled = capture.activeVoiceProcessingEnabled
        try? await recorder?.captureStarted(
            voiceProcessingActive: capture.activeVoiceProcessingEnabled,
            microphone: recordingMicrophoneFields()
        )
        return true
    }

    /// The noise-reduction model this Start asked for, loaded off the main actor. A model
    /// that will not load is logged and the session runs without it, which
    /// `processing_started` then shows as bypass.
    private func loadNoiseReduction() async -> LocalVQEModel? {
        guard let configuration = LocalVQEConfiguration(settings.processing) else { return nil }
        do {
            return try await LocalVQEModel.shared(configuration)
        } catch {
            await diagnostics.record(
                category: "audio",
                name: "processing_stage_unavailable",
                fields: ["stage": configuration.stageID, "error": error.localizedDescription]
            )
            return nil
        }
    }

    /// Creates this session's recording folder when recording is on. A failure to create it
    /// is logged and captions run without a recording.
    private func makeRecorderIfEnabled(mode: TranscriptionMode) async -> AudioRecordingWriter? {
        guard settings.recording.enabled else { return nil }
        await AudioRecordingCleanup.run()
        let startedAt = Date.now
        let folder = AudioRecordingStore.directory.appending(
            path: AudioRecordingStore.folderName(startedAt: startedAt, provider: mode),
            directoryHint: .isDirectory
        )
        let info = Bundle.main.infoDictionary ?? [:]
        let metadata = AudioRecordingMetadata(
            startedAt: AudioRecordingMetadata.timestamp(startedAt),
            appVersion: info["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: info["CFBundleVersion"] as? String ?? "unknown",
            device: DiagnosticRecorder.deviceClass,
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            provider: mode.diagnosticProviderID,
            encoding: settings.recording.bitExact ? "float32" : "alac",
            voiceProcessingRequested: requestedVoiceProcessingEnabled,
            route: currentAudioRouteFields(reason: "recording_start"),
            microphone: recordingMicrophoneFields()
        )
        do {
            let recorder = try AudioRecordingWriter(
                folder: folder,
                bitExact: settings.recording.bitExact,
                metadata: metadata
            )
            await diagnostics.record(
                category: "audio",
                name: "recording_started",
                fields: ["encoding": metadata.encoding, "provider": metadata.provider]
            )
            return recorder
        } catch {
            await diagnostics.record(
                category: "error",
                name: "recording_failed",
                fields: ["message": error.localizedDescription]
            )
            return nil
        }
    }

    /// A capture that plays the active replay's recording instead of opening an input.
    private func replayCapture(mode: TranscriptionMode, generation: Int) -> AudioCaptureSession? {
        guard let replay = activeReplay else { return nil }
        let driver = RecordingReplayDriver(request: replay, pace: replayPace) { [weak self] in
            self?.replayFinished(generation: generation)
        }
        return AudioCaptureSession(
            driver: driver,
            levelReporter: mode.levelMeter.makeReporter(),
            diagnostics: diagnostics
        )
    }

    /// Creates this run's output folder and starts its caption log.
    private func beginReplayRun(_ replay: ReplayRequest, mode: TranscriptionMode, processing: AudioProcessingProfile) {
        let startedAt = Date.now
        let folder = replay.folder.appending(path: "replays", directoryHint: .isDirectory).appending(
            path: AudioRecordingStore.folderName(startedAt: startedAt, provider: mode),
            directoryHint: .isDirectory
        )
        let info = Bundle.main.infoDictionary ?? [:]
        let run = ReplayRunMetadata(
            recording: replay.name,
            startedAt: AudioRecordingMetadata.timestamp(startedAt),
            provider: mode.diagnosticProviderID,
            providerSettings: replayProviderSettings(mode: mode),
            processing: processing.diagnosticFields,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: info["CFBundleVersion"] as? String ?? "unknown",
            device: DiagnosticRecorder.deviceClass,
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString
        )
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ReplayRunMetadata.write(run, to: folder)
            replayRunFolder = folder
            replayRun = run
            captionLog = RecordingCaptionLog(folder: folder, startedAt: .now)
        } catch {
            Task { [diagnostics] in
                await diagnostics.record(
                    category: "error", name: "replay_output_failed", fields: ["message": error.localizedDescription])
            }
        }
    }

    /// The provider settings a replay ran with, so runs can be compared and reproduced.
    private func replayProviderSettings(mode: TranscriptionMode) -> [String: String] {
        switch mode {
        case .appleSpeech:
            return [
                "vad_sensitivity": settings.appleSpeech.vadSensitivity.rawValue,
                "profanity_filter": String(settings.captions.profanityFilterEnabled),
            ]
        case .soniox:
            return [
                "audio_encoding": settings.soniox.audioEncoding.rawValue,
                "opus_bit_rate": String(settings.soniox.opusBitRate.rawValue),
                "flac_sample_rate": String(settings.soniox.flacSampleRate.rawValue),
                "profanity_filter": String(settings.captions.profanityFilterEnabled),
            ]
        }
    }

    private func replayFinished(generation: Int) {
        guard generation == transitionGeneration, activeReplay != nil else { return }
        replayEndReason = "completed"
        Task { [weak self] in await self?.stop() }
    }

    /// Closes the run's output: final metadata, after the caption log took what was left.
    private func finishReplayRun() {
        if var run = replayRun, let folder = replayRunFolder {
            run.endedAt = AudioRecordingMetadata.timestamp(.now)
            run.endReason = replayEndReason ?? "stopped"
            try? ReplayRunMetadata.write(run, to: folder)
        }
        replayRun = nil
        replayRunFolder = nil
        replayEndReason = nil
        activeReplay = nil
        replayingRecordingName = nil
    }

    private func recordingMicrophoneFields() -> [String: String] {
        var fields = [
            "data_source": microphoneConfiguration.dataSourceID ?? "none",
            "polar_pattern": microphoneConfiguration.polarPatternID ?? "none",
            "orientation": String(describing: microphoneConfiguration.stereoOrientation),
        ]
        fields.merge(SystemMicrophoneMode.diagnosticFields) { _, new in new }
        return fields
    }

    private func scheduleFailureStop() {
        transitionGeneration += 1
        let generation = transitionGeneration
        transitionTask?.cancel()
        transitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if generation == transitionGeneration { transitionTask = nil }
            }
            await stopActive(cancelAudioRouteRecovery: true)
            guard generation == transitionGeneration, !Task.isCancelled else { return }
            phase = .failed
        }
    }

    /// Records the route as `routeManager` currently reports it. Callers refresh first when
    /// the manager may be stale; a route-change callback arrives already refreshed.
    private func recordCurrentAudioRoute(reason: String) async {
        await diagnostics.record(
            category: "audio_route",
            name: "capture_route",
            fields: currentAudioRouteFields(reason: reason)
        )
    }

    private func currentAudioRouteFields(reason: String) -> [String: String] {
        var fields = [
            "requested_input":
                DiagnosticRedaction.identifier(
                    microphoneConfiguration.inputPortID
                ),
            "preferred_input":
                DiagnosticRedaction.identifier(
                    routeManager.preferredInputID
                ),
            "active_input":
                DiagnosticRedaction.identifier(
                    routeManager.currentRouteInputs.first?.id
                ),
            "active_input_kind":
                routeManager.currentRouteInputs.first?.kind ?? "none",
            // Device identifiers are hashed, which makes a bundle unreadable on its own —
            // there is no way to tell the built-in mic from loopback from a USB interface.
            // The display names are the same strings already shown in the input picker.
            "active_input_name":
                routeManager.currentRouteInputs.first?.name ?? "none",
            "preferred_input_name":
                routeManager.availableInputs
                .first { $0.id == routeManager.preferredInputID }?
                .name ?? "none",
            "outputs": routeManager.currentRouteOutputs
                .map {
                    "\(DiagnosticRedaction.identifier($0.id)):\($0.kind)"
                }
                .joined(separator: ","),
            "reason": reason,
            "mismatch": String(
                microphoneConfiguration.inputPortID != nil
                    && microphoneConfiguration.inputPortID
                        != routeManager.currentRouteInputs.first?.id
            ),
        ]
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        fields["category"] = audioSession.category.rawValue
        fields["mode"] = audioSession.mode.rawValue
        fields["category_options"] =
            String(audioSession.categoryOptions.rawValue)
        fields["sample_rate"] = String(audioSession.sampleRate)
        fields["io_buffer_duration"] =
            String(audioSession.ioBufferDuration)
        #endif
        return fields
    }

    #if os(iOS)
    /// Responds to a phone call, Siri, an alarm, another app taking the microphone, or the
    /// media server restarting.
    ///
    /// Mirrors the macOS `handleAudioInputAvailabilityChange` below: the route manager
    /// reports, `AudioInterruptionPolicy` decides, and this executes. Nothing here inspects
    /// `AVAudioSession` — that is what keeps the decision testable.
    private func handleAudioInterruption(_ event: AudioInterruptionEvent) {
        switch event {
        case .began:
            // Latch it now. `store.isRunning` is still true at this instant; after the
            // teardown it isn't, and the resume decision would read the wrong answer.
            wasRunningBeforeInterruption = store.isRunning
            if store.isRunning {
                phase = .interrupted
                isInterrupted = true
            }

        case .mediaServicesReset:
            // A reset arrives on its own — there is no `.began` to pair with it. Reading
            // only the latched flag here would leave a media-server restart permanently
            // unrecovered, since the flag is still false. It can also land *during* an
            // existing interruption, so neither source of truth alone is enough.
            wasRunningBeforeInterruption = store.isRunning || wasRunningBeforeInterruption
            if wasRunningBeforeInterruption {
                isInterrupted = true
            }

        case .ended:
            break
        }

        let decision = AudioInterruptionPolicy.decision(
            for: event,
            wasRunning: wasRunningBeforeInterruption,
            attempt: interruptionAttempt
        )

        Task { @MainActor [weak self] in
            await self?.diagnostics.record(
                category: "audio_route",
                name: "audio_interruption",
                fields: [
                    "event": Self.diagnosticID(for: event),
                    "was_running": String(self?.wasRunningBeforeInterruption ?? false),
                    "attempt": String(self?.interruptionAttempt ?? 0),
                    "decision": Self.diagnosticID(for: decision),
                ]
            )
        }

        apply(decision)
    }

    private func apply(_ decision: AudioInterruptionPolicy.Decision) {
        switch decision {
        case .hold:
            return

        case .restart:
            scheduleInterruptionRecovery(after: nil)

        case .retry(let delay):
            scheduleInterruptionRecovery(after: delay)

        case .giveUp(let reason):
            interruptionRecoveryTask?.cancel()
            interruptionRecoveryTask = nil
            wasRunningBeforeInterruption = false
            interruptionAttempt = 0
            // Stop the status first, so clearing the interruption lands on Stopped rather
            // than briefly on whatever the dead capture last implied.
            markCaptureStopped()
            isInterrupted = false
            notice = SessionNotice(.interruption, reason.message)
            phase = .failed

            Task { @MainActor [weak self] in
                guard let self else { return }
                await stopActive(cancelAudioRouteRecovery: true)
                await diagnostics.record(
                    category: "error",
                    name: "audio_interruption_unrecoverable",
                    fields: ["reason": reason.diagnosticID]
                )
                // The whole point of the feature is that the user is in another app when
                // this happens, so `lastError` alone would go unread. Only give-up posts —
                // one banner per transient blip during a phone call would train them to be
                // swiped away unread, which is worse than sending none.
                await failureNotifier.notifyCaptionsStopped(message: reason.message)
            }
        }
    }

    private func scheduleInterruptionRecovery(after delay: Duration?) {
        interruptionRecoveryTask?.cancel()
        interruptionRecoveryTask = Task { @MainActor [weak self, scheduler = self.delay] in
            if let delay {
                try? await scheduler.sleep(delay)
            }
            guard let self, !Task.isCancelled else { return }

            interruptionAttempt += 1
            let succeeded = await restartAfterInterruption()
            guard !Task.isCancelled else { return }

            if succeeded {
                let recoveredOnAttempt = interruptionAttempt
                wasRunningBeforeInterruption = false
                interruptionAttempt = 0
                isInterrupted = false
                await diagnostics.record(
                    category: "state",
                    name: "audio_interruption_recovered",
                    fields: ["attempt": String(recoveredOnAttempt)]
                )
                return
            }

            // Reactivating commonly fails for a moment while the interrupting app finishes
            // letting go of the session, so a single attempt gives up far too early.
            apply(
                AudioInterruptionPolicy.decisionAfterFailedRestart(
                    attempt: interruptionAttempt
                )
            )
        }
    }

    /// Restarts through the same generation-guarded path a user-initiated Start uses, rather
    /// than a bespoke partial rebuild. That path is already correct about cancellation and
    /// re-entrancy, and that correctness was expensive to arrive at.
    private func restartAfterInterruption() async -> Bool {
        transitionGeneration += 1
        let generation = transitionGeneration
        transitionTask?.cancel()
        transitionTask = nil

        await performStart(
            sourceKind: selectedSourceKind,
            mode: requestedMode,
            generation: generation,
            preserveRunningState: true
        )

        return store.isRunning && activeMode != nil
    }

    private static func diagnosticID(for event: AudioInterruptionEvent) -> String {
        switch event {
        case .began:
            return "began"
        case .ended(let shouldResume):
            return shouldResume ? "ended_should_resume" : "ended_no_resume"
        case .mediaServicesReset:
            return "media_services_reset"
        }
    }

    private static func diagnosticID(
        for decision: AudioInterruptionPolicy.Decision
    ) -> String {
        switch decision {
        case .hold:
            return "hold"
        case .restart:
            return "restart"
        case .retry(let delay):
            return "retry_\(delay)"
        case .giveUp(let reason):
            return "give_up_\(reason.diagnosticID)"
        }
    }
    #endif

    #if os(macOS)
    private func handleAudioInputAvailabilityChange(_ change: AudioInputAvailabilityChange) {
        // A replay reads a file; the Mac's own inputs coming and going don't affect it.
        guard store.isRunning, selectedSourceKind == .live, activeReplay == nil else { return }

        audioRouteRecoveryTask?.cancel()
        audioRouteRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            switch change {
            case .selectedInputRemainsAvailable:
                // Any device-list change reaches this point, including the aggregate
                // device that voice processing creates while starting capture. Restarting
                // on those would recreate the aggregate and loop forever, so only restart
                // when the device we are actually capturing from changed identity — which
                // is what happens when an input is unplugged and reconnected.
                guard routeManager.preferredInputDeviceID != activeInputDeviceID else {
                    return
                }
                let sourceKind = selectedSourceKind
                await stopActive(cancelAudioRouteRecovery: false)
                guard !Task.isCancelled else { return }
                start(kind: sourceKind, mode: requestedMode)
            case .selectedInputUnavailable(let name):
                await stopActive(cancelAudioRouteRecovery: false)
                notice = SessionNotice(
                    .inputDisconnected,
                    "The selected audio input “\(name)” disconnected. Captions stopped."
                )
                phase = .inputDisconnected
            }
        }
    }
    #endif

}
