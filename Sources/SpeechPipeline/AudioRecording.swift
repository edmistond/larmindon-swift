import AVFAudio
import Foundation

#if os(iOS)
import AVFoundation
#endif

/// Where recordings are kept. On iOS it is inside Documents, which the Files app and
/// Finder show (`UIFileSharingEnabled`); on macOS it is under Application Support.
public enum AudioRecordingStore {
    public static var directory: URL {
        #if os(iOS)
        URL.documentsDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
        #else
        URL.applicationSupportDirectory
            .appending(path: "Larmindon/Recordings", directoryHint: .isDirectory)
        #endif
    }

    /// The folder the running session is writing, so the Recordings list doesn't offer to
    /// delete or share it mid-write.
    @MainActor public internal(set) static var activeFolder: URL?

    /// A new, unique folder name: the start time to the millisecond, then the provider.
    static func folderName(startedAt: Date, provider: TranscriptionMode) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS"
        return "\(formatter.string(from: startedAt)) \(provider.diagnosticProviderID)"
    }
}

/// `recording.json`: everything needed to know what a recording heard, written when the
/// recording starts and rewritten when it ends.
struct AudioRecordingMetadata: Codable, Equatable, Sendable {
    struct Segment: Codable, Equatable, Sendable {
        var file: String
        var sampleRate: Double
        var channels: Int
        var frames: Int
    }

    var formatVersion = 1
    /// ISO 8601 with milliseconds, so recordings from two devices can be lined up.
    var startedAt: String
    var endedAt: String?
    /// Optional, for telling paired or alternating recordings apart.
    var label: String?
    var appVersion: String
    var appBuild: String
    var device: String
    var operatingSystem: String
    var provider: String
    /// `alac` or `float32`.
    var encoding: String
    var voiceProcessingRequested: Bool
    /// Whether capture actually applied it. Nil until capture has started.
    var voiceProcessingActive: Bool?
    /// The route as diagnostics record it at capture start (`capture_route`), including
    /// the iOS session mode.
    var route: [String: String]
    /// Data source, polar pattern, orientation, and the system mic mode.
    var microphone: [String: String]
    var segments: [Segment] = []
    var framesWritten = 0
    /// Captured but never written: the recorder fell behind, or a copy failed.
    var framesLost = 0
    var writeFailures = 0
    var durationSeconds = 0.0

    static func write(_ metadata: AudioRecordingMetadata, to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: folder.appending(path: "recording.json"), options: .atomic)
    }

    private static let timestampStyle = Date.ISO8601FormatStyle.iso8601
        .year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)

    static func timestamp(_ date: Date) -> String {
        date.formatted(timestampStyle)
    }

    static func date(fromTimestamp timestamp: String) -> Date? {
        try? timestampStyle.parse(timestamp)
    }
}

/// Writes one session's captured audio to disk, off the main actor.
///
/// Audio goes to `audio.caf`, in Apple Lossless or, when bit-exact, 32-bit float. If the
/// capture format changes mid-session, the current file is closed and the rest goes to
/// `audio-2.caf` and so on, each listed in the metadata.
actor AudioRecordingWriter {
    nonisolated let folder: URL
    private let bitExact: Bool
    private var metadata: AudioRecordingMetadata
    private var file: AVAudioFile?
    private var fileFormat: AVAudioFormat?
    private var writtenSeconds = 0.0

    init(folder: URL, bitExact: Bool, metadata: AudioRecordingMetadata) throws {
        self.folder = folder
        self.bitExact = bitExact
        var metadata = metadata
        metadata.encoding = bitExact ? "float32" : "alac"
        self.metadata = metadata
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.write(metadata, to: folder)
    }

    /// What capture actually applied, known only once it is running. iOS reports the
    /// Control Center mic mode in effect only after capture starts, too.
    func captureStarted(voiceProcessingActive: Bool?, microphone: [String: String]) throws {
        metadata.voiceProcessingActive = voiceProcessingActive
        metadata.microphone = microphone
        try Self.write(metadata, to: folder)
    }

    /// Writes `frames` until the stream ends.
    func run(frames: AsyncStream<CapturedAudioFrame>) async {
        for await frame in frames {
            write(frame.buffer)
        }
        closeSegment()
    }

    /// Final metadata. A recording that never received audio is removed.
    func finish(framesLost: Int, endedAt: Date = .now) {
        closeSegment()
        guard metadata.framesWritten > 0 else {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        metadata.framesLost = framesLost
        metadata.endedAt = AudioRecordingMetadata.timestamp(endedAt)
        metadata.durationSeconds = writtenSeconds
        try? Self.write(metadata, to: folder)
    }

    func currentMetadata() -> AudioRecordingMetadata { metadata }

    private func write(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        if let fileFormat, Self.sameShape(fileFormat, buffer.format) {
            // Current segment continues.
        } else {
            closeSegment()
            guard openSegment(for: buffer.format) else {
                metadata.writeFailures += 1
                return
            }
        }
        do {
            try file?.write(from: buffer)
            let frames = Int(buffer.frameLength)
            metadata.framesWritten += frames
            metadata.segments[metadata.segments.count - 1].frames += frames
            writtenSeconds += Double(frames) / buffer.format.sampleRate
        } catch {
            metadata.writeFailures += 1
        }
    }

    private func openSegment(for format: AVAudioFormat) -> Bool {
        let index = metadata.segments.count + 1
        let name = index == 1 ? "audio.caf" : "audio-\(index).caf"
        do {
            file = try AVAudioFile(
                forWriting: folder.appending(path: name),
                settings: Self.fileSettings(for: format, bitExact: bitExact),
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        } catch {
            file = nil
            fileFormat = nil
            return false
        }
        fileFormat = format
        metadata.segments.append(
            .init(file: name, sampleRate: format.sampleRate, channels: Int(format.channelCount), frames: 0)
        )
        try? Self.write(metadata, to: folder)
        return true
    }

    private func closeSegment() {
        file?.close()
        file = nil
        fileFormat = nil
    }

    static func fileSettings(for format: AVAudioFormat, bitExact: Bool) -> [String: Any] {
        if bitExact {
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatAppleLossless,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitDepthHintKey: 24,
        ]
    }

    private static func sameShape(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    private static func write(_ metadata: AudioRecordingMetadata, to folder: URL) throws {
        try AudioRecordingMetadata.write(metadata, to: folder)
    }
}

/// `captions.jsonl`: one line per finalized caption, timed from the recording's start.
/// Written on the main actor; captions arrive a few times a minute.
@MainActor
final class RecordingCaptionLog {
    private struct Line: Encodable {
        let tMs: Int
        let text: String
        let speaker: String?
        /// Present, and false, only for text still unfinalized when captions stopped.
        let final: Bool?
    }

    private let handle: FileHandle?
    private let startedAt: ContinuousClock.Instant
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    init(folder: URL, startedAt: ContinuousClock.Instant) {
        let url = folder.appending(path: "captions.jsonl")
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        self.startedAt = startedAt
    }

    isolated deinit {
        try? handle?.close()
    }

    func append(_ segments: [CaptionSegment], at now: ContinuousClock.Instant = .now) {
        for segment in segments {
            append(segment.text, speaker: segment.speakerID, at: now)
        }
    }

    /// Text still on screen but not yet finalized when captions stop. Soniox finalizes a
    /// few seconds behind speech, so without this a short session logs nothing.
    func appendUnfinalized(_ captions: [VolatileCaption], at now: ContinuousClock.Instant = .now) {
        for caption in captions where !caption.text.isEmpty {
            append(caption.text, speaker: caption.speakerID, final: false, at: now)
        }
    }

    func append(
        _ text: String,
        speaker: String? = nil,
        final: Bool? = nil,
        at now: ContinuousClock.Instant = .now
    ) {
        guard let handle else { return }
        let elapsed = startedAt.duration(to: now)
        let line = Line(
            tMs: Int(elapsed.components.seconds) * 1_000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000),
            text: text,
            speaker: speaker,
            final: final
        )
        guard var data = try? encoder.encode(line) else { return }
        data.append(0x0A)
        try? handle.write(contentsOf: data)
    }
}

/// The microphone mode the user picked in Control Center (Voice Isolation, Wide Spectrum),
/// which iOS applies on top of whatever the app asks for.
enum SystemMicrophoneMode {
    static var diagnosticFields: [String: String] {
        #if os(iOS)
        [
            "system_mic_mode_active": name(AVCaptureDevice.activeMicrophoneMode),
            "system_mic_mode_preferred": name(AVCaptureDevice.preferredMicrophoneMode),
        ]
        #else
        ["system_mic_mode_active": "unavailable"]
        #endif
    }

    #if os(iOS)
    private static func name(_ mode: AVCaptureDevice.MicrophoneMode) -> String {
        switch mode {
        case .standard: return "standard"
        case .wideSpectrum: return "wide_spectrum"
        case .voiceIsolation: return "voice_isolation"
        @unknown default: return "unknown"
        }
    }
    #endif
}
