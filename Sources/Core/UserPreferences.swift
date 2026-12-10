import Foundation

// Provider, capture, recording, and caption preferences: each stored key and its default
// beside the type it configures. Appearance lives in ThemePreferences.swift.

public enum TranscriptionSourceKind: String, CaseIterable, Identifiable {
    case fake
    case live

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fake:
            return "Fake"
        case .live:
            return "Live"
        }
    }
}

/// What the level meter's colour shows.
public enum LevelMeterMeaning: Equatable, Sendable {
    /// Recognized speech in the last moment (Apple SpeechAnalyzer results).
    case speechActivity
    /// The provider returning words, an end-to-end health signal (Soniox).
    case providerActivity
}

/// Which speech recognizer captions come from; the top-bar switch picks one directly.
///
/// The raw values predate providers, from when the switch was on-device versus server.
/// UserDefaults and diagnostics store them, so they must never change. A new provider gets
/// a new case and answers each capability below for itself: code outside this enum should
/// ask a capability, never compare cases, so a new case cannot silently inherit another
/// provider's behavior.
public enum TranscriptionMode: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Apple SpeechAnalyzer, on the device. Owns its own audio capture.
    case appleSpeech = "onDevice"
    /// Soniox real-time recognition, in the cloud.
    case soniox = "server"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appleSpeech:
            return "On-device"
        case .soniox:
            return "Soniox"
        }
    }

    /// The name diagnostics record as `provider`.
    public var diagnosticProviderID: String {
        switch self {
        case .appleSpeech: return "apple"
        case .soniox: return "soniox"
        }
    }

    /// What the level meter's colour means while this provider runs. Its length is the
    /// input level either way.
    public var levelMeter: LevelMeterMeaning {
        switch self {
        case .appleSpeech: return .speechActivity
        case .soniox: return .providerActivity
        }
    }

    /// Takes its audio from the session's shared capture rather than opening the
    /// microphone itself.
    public var consumesSessionAudio: Bool {
        switch self {
        case .appleSpeech, .soniox: return true
        }
    }

    /// Sends results even while nobody is speaking, so a long gap in results means the
    /// recognizer has stalled rather than that the room is quiet. Soniox sends a transcript
    /// update about once a second regardless; SpeechAnalyzer reports only when it hears
    /// speech.
    public var reportsResultsDuringSilence: Bool {
        switch self {
        case .appleSpeech: return false
        case .soniox: return true
        }
    }

    /// The Keychain account holding this provider's API key, or nil if it needs none. The
    /// account names are stored identifiers: changing one strands a saved key.
    public var credentialAccount: String? {
        switch self {
        case .appleSpeech: return nil
        case .soniox: return "soniox"
        }
    }

    /// Needs an API key in the Keychain before it can start.
    public var requiresCredential: Bool { credentialAccount != nil }

    /// Who provides the recognition, for diagnostic displays.
    public var providerName: String {
        switch self {
        case .appleSpeech: return "Apple"
        case .soniox: return "Soniox"
        }
    }
}

public enum TranscriptionPreference {
    public static let modeStorageKey = "transcriptionMode"
    public static let defaultMode = TranscriptionMode.appleSpeech
}

public enum CaptionTextPreference {
    public static let fontSizeStorageKey = "captionFontSize"
    public static let fontSizeRange: ClosedRange<Double> = 20...72
    public static let defaultFontSize: Double = {
        #if os(macOS)
        return 30
        #else
        return 34
        #endif
    }()
}

/// Every provider: Apple's recognizer filters its own results, and Soniox's are filtered
/// by the app (`ProfanityFilter`, English only). The key predates Soniox support; keep it.
public enum ProfanityFilterPreference {
    public static let storageKey = "profanityFilterEnabled"
    public static let defaultValue = false
}

public enum VADSensitivity: String, CaseIterable, Identifiable, Sendable {
    case low
    case medium
    case high

    public static let storageKey = "vadSensitivity"
    public static let defaultValue = VADSensitivity.medium

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        }
    }
}

public enum AudioCaptureBufferFrames {
    public static let storageKey = "audioCaptureBufferFrameCount"
    public static let min = 160
    public static let max = 2048
    public static let step = 32
    public static let defaultValue = 768

    public static func clamped(_ value: Int) -> Int {
        Swift.min(max, Swift.max(min, value))
    }
}

/// Saving each session's captured audio for replay and comparison (plan 04D). Off by
/// default: a recording is other people's speech.
public enum AudioRecordingPreference {
    public static let enabledStorageKey = "recordRawAudio"
    public static let defaultEnabled = false
    /// 32-bit float instead of Apple Lossless: about twice the size, sample-for-sample exact.
    public static let bitExactStorageKey = "recordingBitExact"
    public static let defaultBitExact = false
}

/// How long an unlabeled recording is kept. A labeled recording is kept until deleted:
/// adding a label is how a recording is marked as worth keeping.
public enum RecordingRetention: Int, CaseIterable, Identifiable, Sendable {
    case threeDays = 3
    case sevenDays = 7
    case thirtyDays = 30

    public static let storageKey = "recordingRetentionDays"
    public static let defaultValue = RecordingRetention.threeDays

    public var id: Int { rawValue }
    public var days: Int { rawValue }
    public var title: String { "\(rawValue) days" }

    /// The stored choice, or the default when it is missing or not one of the options.
    public static func load(from defaults: UserDefaults = .standard) -> RecordingRetention {
        (defaults.object(forKey: storageKey) as? Int).flatMap(RecordingRetention.init(rawValue:)) ?? defaultValue
    }
}

public enum VoiceProcessingPreference {
    public static let storageKey = "voiceProcessingEnabled"
    public static let defaultValue = true
}

/// The app's own noise reduction, run in the processing stage in front of every provider
/// (plan 04E). Independent of Apple voice processing, so it works with voice processing
/// off, which is what keeps microphone and polar-pattern selection available. Stored raw
/// values must never change.
public enum NoiseReductionMode: String, CaseIterable, Identifiable, Sendable {
    case off
    /// LocalVQE v1.3 (4.8M parameters): neural noise suppression and dereverberation.
    /// Resamples to 16 kHz mono.
    case localVQE = "localvqe"
    /// LocalVQE v1.2 (1.3M parameters): the same job at about a quarter of the CPU.
    case localVQESmall = "localvqe_small"

    public static let storageKey = "noiseReductionMode"
    public static let defaultValue = NoiseReductionMode.off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off:
            return "Off"
        case .localVQE:
            return "LocalVQE v1.3 (experimental)"
        case .localVQESmall:
            return "LocalVQE small, v1.2 (experimental)"
        }
    }
}

/// How much audio each LocalVQE model call takes. The audio out is identical either way;
/// a longer chunk makes fewer calls (less CPU) and adds up to its length in delay.
/// Stored raw values must never change.
public enum LocalVQEChunk: String, CaseIterable, Identifiable, Sendable {
    case ms16 = "16ms"
    case ms256 = "256ms"

    public static let storageKey = "localVQEChunk"
    public static let defaultValue = LocalVQEChunk.ms16

    public var id: String { rawValue }

    /// Audio samples per model call, at 16 kHz.
    public var samplesPerCall: Int {
        switch self {
        case .ms16:
            return 256
        case .ms256:
            return 4_096
        }
    }

    public var title: String {
        switch self {
        case .ms16:
            return "16 ms (lowest delay)"
        case .ms256:
            return "256 ms (less CPU)"
        }
    }
}

/// How audio is encoded on the wire to Soniox. Soniox bills by stream duration either way;
/// the difference is upload volume, which matters on cellular where the stream runs for a
/// whole drive. PCM stays the default: at 24 kbps Opus measurably hurt accuracy on atypical
/// (deaf-accented) speech in hardware testing, so `SonioxOpusBitRate` exists to find a rate
/// that doesn't.
public enum SonioxAudioEncoding: String, CaseIterable, Identifiable, Sendable {
    /// Raw 16 kHz 16-bit mono, about 32 KB/s.
    case pcm
    /// Opus in an Ogg stream at `SonioxOpusBitRate`, about 4–11 KB/s including page framing.
    case opus
    /// Lossless FLAC at `SonioxFLACSampleRate`: the same samples as PCM, in roughly 60% of
    /// the bytes for speech (measured 0.6 at both rates; noise compresses worse).
    case flac

    public static let storageKey = "sonioxAudioEncoding"
    public static let defaultValue = SonioxAudioEncoding.pcm

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pcm: return "Uncompressed (about 32 KB/s)"
        case .opus: return "Opus (compressed)"
        case .flac: return "FLAC (lossless, about 60% of uncompressed)"
        }
    }
}

/// Sample rate for FLAC upload. 16 kHz carries exactly what uncompressed PCM does, so it
/// isolates the effect of the smaller upload. 24 kHz keeps speech detail between 8 and 12
/// kHz that 16 kHz discards, still in fewer bytes than 16 kHz PCM, to test whether that
/// detail helps recognition. It adds nothing when the input itself runs at 16 kHz, such as
/// a Bluetooth headset microphone; `run_started` records the capture format to check.
public enum SonioxFLACSampleRate: Int, CaseIterable, Identifiable, Sendable {
    case hz16000 = 16_000
    case hz24000 = 24_000

    public static let storageKey = "sonioxFLACSampleRate"
    public static let defaultValue = SonioxFLACSampleRate.hz16000

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .hz16000: return "16 kHz (about 19 KB/s)"
        case .hz24000: return "24 kHz (about 28 KB/s)"
        }
    }
}

/// Target bitrate for Opus upload. Low rates lean on Opus's speech model, which smooths
/// over the consonant and voicing detail that distinguishes atypical speech; higher rates
/// keep more of it. Still a fraction of PCM's 256 kbps at every setting. Steps are taken
/// from the Apple encoder's `applicableEncodeBitRates`, which skips 48 and 64 kbps.
public enum SonioxOpusBitRate: Int, CaseIterable, Identifiable, Sendable {
    case kbps24 = 24_000
    case kbps32 = 32_000
    case kbps50 = 50_000
    case kbps80 = 80_000

    public static let storageKey = "sonioxOpusBitRate"
    public static let defaultValue = SonioxOpusBitRate.kbps32

    public var id: Int { rawValue }

    /// Approximate upload volume including the 28-byte Ogg page header per 20 ms packet.
    public var title: String {
        switch self {
        case .kbps24: return "24 kbps (about 4 KB/s)"
        case .kbps32: return "32 kbps (about 5 KB/s)"
        case .kbps50: return "50 kbps (about 8 KB/s)"
        case .kbps80: return "80 kbps (about 11 KB/s)"
        }
    }
}
