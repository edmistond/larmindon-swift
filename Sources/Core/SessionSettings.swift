import Foundation

/// Everything a captioning session needs from preferences, resolved once per Start.
///
/// Capture settings take effect at Start, not live: Settings writes UserDefaults, and the
/// next Start reads one `SessionSettings` snapshot from there. Grouped so it is clear what
/// each setting belongs to: capture applies to whichever provider runs; the provider
/// groups apply only to their own provider. A new setting goes in one of these groups
/// with its key and default beside its type in `UserPreferences.swift`, and Settings reads
/// the same key and default.
public struct SessionSettings: Equatable, Sendable {
    public var provider: TranscriptionMode
    public var capture: CaptureSettings
    public var appleSpeech: AppleSpeechSettings
    public var soniox: SonioxSettings
    public var recording: RecordingSettings
    public var processing: ProcessingSettings
    public var captions: CaptionSettings

    public init(
        provider: TranscriptionMode = TranscriptionPreference.defaultMode,
        capture: CaptureSettings = CaptureSettings(),
        appleSpeech: AppleSpeechSettings = AppleSpeechSettings(),
        soniox: SonioxSettings = SonioxSettings(),
        recording: RecordingSettings = RecordingSettings(),
        processing: ProcessingSettings = ProcessingSettings(),
        captions: CaptionSettings = CaptionSettings()
    ) {
        self.provider = provider
        self.capture = capture
        self.appleSpeech = appleSpeech
        self.soniox = soniox
        self.recording = recording
        self.processing = processing
        self.captions = captions
    }

    /// Reads the stored preferences. A missing or unreadable value resolves to the same
    /// default Settings shows for it, so what Settings displays is what Start uses.
    public static func load(from defaults: UserDefaults = .standard) -> SessionSettings {
        let stored = StoredValues(defaults: defaults)
        return SessionSettings(
            provider: stored.enumValue(TranscriptionMode.self, TranscriptionPreference.modeStorageKey)
                ?? TranscriptionPreference.defaultMode,
            capture: CaptureSettings(
                bufferFrameCount: stored.int(AudioCaptureBufferFrames.storageKey)
                    ?? AudioCaptureBufferFrames.defaultValue,
                voiceProcessingEnabled: stored.bool(VoiceProcessingPreference.storageKey)
                    ?? VoiceProcessingPreference.defaultValue
            ),
            appleSpeech: AppleSpeechSettings(
                vadSensitivity: stored.enumValue(VADSensitivity.self, VADSensitivity.storageKey)
                    ?? VADSensitivity.defaultValue
            ),
            soniox: SonioxSettings(
                audioEncoding: stored.enumValue(SonioxAudioEncoding.self, SonioxAudioEncoding.storageKey)
                    ?? SonioxAudioEncoding.defaultValue,
                opusBitRate: stored.int(SonioxOpusBitRate.storageKey).flatMap(SonioxOpusBitRate.init(rawValue:))
                    ?? SonioxOpusBitRate.defaultValue,
                flacSampleRate: stored.int(SonioxFLACSampleRate.storageKey)
                    .flatMap(SonioxFLACSampleRate.init(rawValue:))
                    ?? SonioxFLACSampleRate.defaultValue
            ),
            recording: RecordingSettings(
                enabled: stored.bool(AudioRecordingPreference.enabledStorageKey)
                    ?? AudioRecordingPreference.defaultEnabled,
                bitExact: stored.bool(AudioRecordingPreference.bitExactStorageKey)
                    ?? AudioRecordingPreference.defaultBitExact
            ),
            processing: ProcessingSettings(
                noiseReduction: stored.enumValue(NoiseReductionMode.self, NoiseReductionMode.storageKey)
                    ?? NoiseReductionMode.defaultValue,
                localVQEChunk: stored.enumValue(LocalVQEChunk.self, LocalVQEChunk.storageKey)
                    ?? LocalVQEChunk.defaultValue
            ),
            captions: CaptionSettings(
                profanityFilterEnabled: stored.bool(ProfanityFilterPreference.storageKey)
                    ?? ProfanityFilterPreference.defaultValue
            )
        )
    }
}

/// The app's own processing stage, in front of whichever provider runs (plan 04E). One
/// setting for every provider and input until replay scores justify per-provider or
/// per-input rules.
public struct ProcessingSettings: Equatable, Sendable {
    public var noiseReduction: NoiseReductionMode
    public var localVQEChunk: LocalVQEChunk

    public init(
        noiseReduction: NoiseReductionMode = NoiseReductionMode.defaultValue,
        localVQEChunk: LocalVQEChunk = LocalVQEChunk.defaultValue
    ) {
        self.noiseReduction = noiseReduction
        self.localVQEChunk = localVQEChunk
    }
}

/// Whether each session's captured audio is saved for replay (plan 04D).
public struct RecordingSettings: Equatable, Sendable {
    public var enabled: Bool
    public var bitExact: Bool

    public init(
        enabled: Bool = AudioRecordingPreference.defaultEnabled,
        bitExact: Bool = AudioRecordingPreference.defaultBitExact
    ) {
        self.enabled = enabled
        self.bitExact = bitExact
    }
}

/// How audio is captured, whichever provider consumes it.
public struct CaptureSettings: Equatable, Sendable {
    /// Requested frames per capture callback, always within `AudioCaptureBufferFrames`.
    public var bufferFrameCount: Int {
        didSet { bufferFrameCount = AudioCaptureBufferFrames.clamped(bufferFrameCount) }
    }
    /// Requested only: macOS never enables it, and iOS may not grant it.
    public var voiceProcessingEnabled: Bool

    public init(
        bufferFrameCount: Int = AudioCaptureBufferFrames.defaultValue,
        voiceProcessingEnabled: Bool = VoiceProcessingPreference.defaultValue
    ) {
        self.bufferFrameCount = AudioCaptureBufferFrames.clamped(bufferFrameCount)
        self.voiceProcessingEnabled = voiceProcessingEnabled
    }
}

/// What captions may show, whichever provider produced them.
public struct CaptionSettings: Equatable, Sendable {
    /// Apple filters its own results; Soniox's are filtered by `ProfanityFilter`.
    public var profanityFilterEnabled: Bool

    public init(profanityFilterEnabled: Bool = ProfanityFilterPreference.defaultValue) {
        self.profanityFilterEnabled = profanityFilterEnabled
    }
}

/// Apple SpeechAnalyzer recognition.
public struct AppleSpeechSettings: Equatable, Sendable {
    public var vadSensitivity: VADSensitivity

    public init(vadSensitivity: VADSensitivity = VADSensitivity.defaultValue) {
        self.vadSensitivity = vadSensitivity
    }
}

/// Soniox upload format.
public struct SonioxSettings: Equatable, Sendable {
    public var audioEncoding: SonioxAudioEncoding
    public var opusBitRate: SonioxOpusBitRate
    public var flacSampleRate: SonioxFLACSampleRate

    public init(
        audioEncoding: SonioxAudioEncoding = SonioxAudioEncoding.defaultValue,
        opusBitRate: SonioxOpusBitRate = SonioxOpusBitRate.defaultValue,
        flacSampleRate: SonioxFLACSampleRate = SonioxFLACSampleRate.defaultValue
    ) {
        self.audioEncoding = audioEncoding
        self.opusBitRate = opusBitRate
        self.flacSampleRate = flacSampleRate
    }
}

/// Typed reads that return nil for a missing value or one of the wrong type, so the caller
/// chooses the fallback explicitly. `UserDefaults.integer(forKey:)` and `bool(forKey:)`
/// would instead turn both into 0 or false.
private struct StoredValues {
    let defaults: UserDefaults

    func bool(_ key: String) -> Bool? {
        defaults.object(forKey: key) as? Bool
    }

    func int(_ key: String) -> Int? {
        defaults.object(forKey: key) as? Int
    }

    func enumValue<Value: RawRepresentable>(_ type: Value.Type, _ key: String) -> Value?
    where Value.RawValue == String {
        defaults.string(forKey: key).flatMap(Value.init(rawValue:))
    }
}
