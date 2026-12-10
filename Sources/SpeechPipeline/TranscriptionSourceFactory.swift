import Foundation

/// Builds the provider a Start asked for, from that Start's settings. Holds only what
/// outlives a session (credentials and the diagnostics recorder), so the same factory
/// serves every Start and can be exercised without a `CaptionSession`.
@MainActor
struct TranscriptionSourceFactory {
    let credentialStore: any ProviderCredentialStore
    let diagnostics: DiagnosticRecorder

    /// `inputDeviceID` is the macOS input the on-device recognizer should name in its
    /// diagnostics; nil means the system default.
    func makeSource(
        kind: TranscriptionSourceKind,
        mode: TranscriptionMode,
        settings: SessionSettings,
        inputDeviceID: UInt32?
    ) throws -> any TranscriptionSource {
        switch kind {
        case .fake:
            return FakeTranscriptionSource()
        case .live:
            switch mode {
            case .appleSpeech:
                return LiveSpeechAnalyzerTranscriptionSource(
                    sensitivity: settings.appleSpeech.vadSensitivity,
                    inputDeviceID: inputDeviceID,
                    profanityFilterEnabled: settings.captions.profanityFilterEnabled
                )
            case .soniox:
                guard let key = try credentialStore.credential(for: .soniox), !key.isEmpty else {
                    throw TranscriptionSourceError.unavailable(
                        "Soniox API key not configured. Add it in Settings."
                    )
                }
                return SonioxTranscriptionSource(
                    apiKey: key,
                    diagnostics: diagnostics,
                    audioEncoding: settings.soniox.audioEncoding,
                    opusBitRate: settings.soniox.opusBitRate,
                    flacSampleRate: settings.soniox.flacSampleRate,
                    profanityFilterEnabled: settings.captions.profanityFilterEnabled
                )
            }
        }
    }
}

extension SessionSettings {
    /// The settings `mode` runs with, as flat fields, so replay runs can be compared and
    /// reproduced.
    func providerDiagnosticFields(for mode: TranscriptionMode) -> [String: String] {
        switch mode {
        case .appleSpeech:
            return [
                "vad_sensitivity": appleSpeech.vadSensitivity.rawValue,
                "profanity_filter": String(captions.profanityFilterEnabled),
            ]
        case .soniox:
            return [
                "audio_encoding": soniox.audioEncoding.rawValue,
                "opus_bit_rate": String(soniox.opusBitRate.rawValue),
                "flac_sample_rate": String(soniox.flacSampleRate.rawValue),
                "profanity_filter": String(captions.profanityFilterEnabled),
            ]
        }
    }
}
