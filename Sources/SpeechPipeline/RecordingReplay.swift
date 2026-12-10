import AVFAudio
import Foundation

/// A saved recording to play back through the live pipeline (plan 04D).
public struct ReplayRequest: Equatable, Sendable {
    public let folder: URL
    let metadata: AudioRecordingMetadata
    let segmentURLs: [URL]
    /// Set when a replay link started the run (`ReplayLaunchLink`).
    var requestID: String?

    public var name: String { folder.lastPathComponent }

    /// Reads `recording.json` and checks every audio segment is present.
    public init(folder: URL) throws {
        guard let metadata = AudioRecordingLibrary.readMetadata(in: folder) else {
            throw ReplayError.unreadableRecording(folder.lastPathComponent)
        }
        let urls = metadata.segments.map { folder.appending(path: $0.file) }
        guard !urls.isEmpty else { throw ReplayError.noAudio(folder.lastPathComponent) }
        for url in urls where !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            throw ReplayError.missingSegment(url.lastPathComponent)
        }
        self.folder = folder
        self.metadata = metadata
        segmentURLs = urls
    }

    /// The recorded input's type (`CarAudio`, `MicrophoneBuiltIn`, …), so processing can be
    /// chosen for the input the audio came from, not the Mac's.
    var inputKind: String { metadata.route["active_input_kind"] ?? "unknown" }

    /// Apple voice processing is already in the recorded audio when it was on.
    var voiceProcessingInAudio: Bool {
        metadata.voiceProcessingActive ?? metadata.voiceProcessingRequested
    }
}

public enum ReplayError: LocalizedError, Equatable {
    case unreadableRecording(String)
    case noAudio(String)
    case missingSegment(String)
    case unzipFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableRecording(let name): return "“\(name)” has no readable recording.json."
        case .noAudio(let name): return "“\(name)” has no audio."
        case .missingSegment(let file): return "The recording is missing \(file)."
        case .unzipFailed(let name): return "Couldn’t unzip “\(name)”."
        }
    }
}

/// Plays a recording into `AudioCaptureSession` as if it were a microphone, so levels,
/// telemetry, the processing stage, and the provider all run exactly as they do live.
///
/// Audio is read and delivered off the main actor in 16 ms chunks, paced to real time by
/// default (the providers stream, and Soniox expects real time). After the last segment it
/// sends a few seconds of silence so the provider can finalize what it heard, then calls
/// `onFinished` on the main actor.
@MainActor
final class RecordingReplayDriver: AudioCaptureDriving {
    enum Pace: Sendable {
        case realTime
        /// As fast as the reader can go. For tests.
        case unpaced
    }

    nonisolated static let chunkDuration = 0.016
    nonisolated static let defaultTrailingSilence = 4.0

    private let request: ReplayRequest
    private let pace: Pace
    private let trailingSilence: Double
    private let onFinished: @MainActor @Sendable () -> Void
    private var task: Task<Void, Never>?

    init(
        request: ReplayRequest,
        pace: Pace = .realTime,
        trailingSilence: Double = defaultTrailingSilence,
        onFinished: @escaping @MainActor @Sendable () -> Void
    ) {
        self.request = request
        self.pace = pace
        self.trailingSilence = trailingSilence
        self.onFinished = onFinished
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AudioCaptureStartInfo {
        let first = try AVAudioFile(forReading: request.segmentURLs[0])
        let format = first.processingFormat
        let urls = request.segmentURLs
        let pace = pace
        let trailingSilence = trailingSilence
        let onFinished = onFinished
        task = Task.detached(priority: .userInitiated) {
            let completed = await Self.play(urls, pace: pace, trailingSilence: trailingSilence, onBuffer: onBuffer)
            if completed { await onFinished() }
        }
        return AudioCaptureStartInfo(
            voiceProcessingEnabled: request.voiceProcessingInAudio,
            fields: [
                "strategy": "replay",
                "recording": request.name,
                "sample_rate": String(format.sampleRate),
                "channels": String(format.channelCount),
                "segments": String(urls.count),
                "input_kind": request.inputKind,
                "voice_processing_in_audio": String(request.voiceProcessingInAudio),
            ]
        )
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Returns false when cancelled before the end.
    private nonisolated static func play(
        _ urls: [URL],
        pace: Pace,
        trailingSilence: Double,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async -> Bool {
        var pacer = Pacer(pace: pace, onBuffer: onBuffer)
        var lastFormat: AVAudioFormat?
        for url in urls {
            guard let file = try? AVAudioFile(forReading: url) else { continue }
            lastFormat = file.processingFormat
            guard await playFile(file, pacer: &pacer) else { return false }
        }
        guard let format = lastFormat, trailingSilence > 0 else { return true }
        return await playSilence(seconds: trailingSilence, format: format, pacer: &pacer)
    }

    private nonisolated static func chunkFrames(_ format: AVAudioFormat) -> AVAudioFrameCount {
        AVAudioFrameCount(max(1, (format.sampleRate * chunkDuration).rounded()))
    }

    private nonisolated static func playFile(_ file: AVAudioFile, pacer: inout Pacer) async -> Bool {
        let format = file.processingFormat
        let chunk = chunkFrames(format)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
                (try? file.read(into: buffer, frameCount: chunk)) != nil,
                buffer.frameLength > 0
            else { return true }
            guard await pacer.deliver(buffer) else { return false }
        }
        return true
    }

    /// Lets the provider finalize what it heard, as a pause in speech would.
    private nonisolated static func playSilence(
        seconds: Double, format: AVAudioFormat, pacer: inout Pacer
    ) async -> Bool {
        let chunk = chunkFrames(format)
        var remaining = Int((format.sampleRate * seconds).rounded())
        while remaining > 0 {
            // New buffers are zero-filled.
            guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return false }
            silence.frameLength = AVAudioFrameCount(min(Int(chunk), remaining))
            remaining -= Int(silence.frameLength)
            guard await pacer.deliver(silence) else { return false }
        }
        return true
    }

    /// Hands buffers on, sleeping so delivery keeps to the audio's own clock.
    private struct Pacer {
        let pace: Pace
        let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
        let clock = ContinuousClock()
        let started = ContinuousClock.now
        var elapsed = 0.0

        mutating func deliver(_ buffer: AVAudioPCMBuffer) async -> Bool {
            guard !Task.isCancelled else { return false }
            onBuffer(buffer)
            elapsed += Double(buffer.frameLength) / buffer.format.sampleRate
            if pace == .realTime {
                try? await clock.sleep(until: started + .seconds(elapsed))
            }
            return !Task.isCancelled
        }
    }
}

/// `replay.json` for one replay run, beside that run's `captions.jsonl` in
/// `<recording>/replays/<start> <provider>/`. Enough to reproduce and score the run (04F).
struct ReplayRunMetadata: Codable, Equatable, Sendable {
    var formatVersion = 1
    var recording: String
    /// The caller's ID from a replay link; absent for runs started from the menu.
    var requestID: String?
    var startedAt: String
    var endedAt: String?
    /// `completed` when the whole recording played, `stopped` when stopped early.
    var endReason: String?
    var provider: String
    var providerSettings: [String: String]
    var processing: [String: String]
    var appVersion: String
    var appBuild: String
    var device: String
    var operatingSystem: String

    static func write(_ metadata: ReplayRunMetadata, to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata).write(to: folder.appending(path: "replay.json"), options: .atomic)
    }
}

/// Unzips an AirDropped recording next to the zip, as Finder would, and returns the folder.
/// An already-unzipped folder of the same name is reused.
public enum ReplayArchive {
    public static func recordingFolder(for url: URL) throws -> URL {
        guard url.pathExtension.lowercased() == "zip" else { return url }
        let parent = url.deletingLastPathComponent()
        let folder = parent.appending(path: url.deletingPathExtension().lastPathComponent, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) { return folder }
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", url.path(percentEncoded: false), parent.path(percentEncoded: false)]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
            FileManager.default.fileExists(atPath: folder.path(percentEncoded: false))
        else { throw ReplayError.unzipFailed(url.lastPathComponent) }
        return folder
        #else
        throw ReplayError.unzipFailed(url.lastPathComponent)
        #endif
    }
}
