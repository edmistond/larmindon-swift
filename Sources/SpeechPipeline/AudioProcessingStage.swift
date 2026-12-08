import AVFAudio
import Foundation

/// One step of the app's own audio processing: a filter, gain control, a VAD labeler.
///
/// Owned by one `AudioProcessingStage` and called only from it, never from the real-time
/// audio callback or the main actor. A stage is built for each Start, so a processor's
/// state (filter memory, gain envelope) begins fresh with every session. A processor
/// must cope with the capture format changing between buffers.
protocol AudioFrameProcessor: AnyObject {
    /// Stable name for diagnostics, such as `high_pass`.
    var id: String { get }
    /// Returns the processed buffer, which may be `buffer` itself modified in place, or nil
    /// to discard it.
    func process(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer?
    /// Counters added to `processing_stopped`, keyed with the processor's id as prefix.
    var diagnosticFields: [String: String] { get }
}

extension AudioFrameProcessor {
    var diagnosticFields: [String: String] { [:] }
}

/// What processing a session runs, fixed at Start and recorded in diagnostics so any
/// comparison between sessions knows what each one heard.
struct AudioProcessingProfile: Equatable, Sendable {
    /// Processor ids in the order they run. Empty means bypass.
    let stageIDs: [String]
    /// Apple voice processing, which runs in the OS before capture. Whether it was
    /// actually applied is in `capture_started`. For a replay, whether it is in the audio.
    let voiceProcessingRequested: Bool
    /// The input type the audio came from (`CarAudio`, `MicrophoneBuiltIn`, …). Stage
    /// settings may one day be chosen by it (plan 04E); for a replay it is the recorded
    /// input, not the Mac's.
    var inputKind = "unknown"
    /// `live` or `replay`.
    var source = "live"

    var diagnosticFields: [String: String] {
        [
            "stages": stageIDs.isEmpty ? "bypass" : stageIDs.joined(separator: ","),
            "voice_processing_requested": String(voiceProcessingRequested),
            "input_kind": inputKind,
            "source": source,
        ]
    }
}

/// Sits between `AudioCaptureSession` and the provider. Runs on its own actor, so
/// processing never lands on the audio callback or the main actor.
///
/// The handoff to the provider is bounded: when the provider falls behind, the oldest
/// frames are dropped and counted, as capture does. Lifecycle: the stage drains. When
/// capture stops, its frame stream ends; the stage finishes its own stream, which ends
/// the provider's loop, then records what it saw.
actor AudioProcessingStage {
    struct Statistics: Equatable, Sendable {
        var framesIn = 0
        var framesOut = 0
        /// Discarded by a processor.
        var discarded = 0
        /// Lost because the provider fell behind.
        var overflowed = 0
        var maxProcessing: Duration = .zero
        var totalProcessing: Duration = .zero
        /// Worst time from capture to this stage, which shows a backlog upstream.
        var maxInputAge: Duration = .zero
        /// Input frames the recorder lost because it fell behind.
        var tapOverflowed = 0
        /// Input frames the recorder lost because they could not be copied.
        var tapCopyFailures = 0
    }

    nonisolated let frames: AsyncStream<CapturedAudioFrame>
    nonisolated let profile: AudioProcessingProfile
    /// The unprocessed input, for the recorder (plan 04D). Nil unless asked for. Bounded
    /// separately and more generously than `frames`, because disk writes can stall; when
    /// it is full the oldest frames are dropped and counted, and the provider is unaffected.
    nonisolated let inputTap: AsyncStream<CapturedAudioFrame>?
    private let tapContinuation: AsyncStream<CapturedAudioFrame>.Continuation?
    private let continuation: AsyncStream<CapturedAudioFrame>.Continuation
    private let processors: [any AudioFrameProcessor]
    private let diagnostics: DiagnosticRecorder
    private var statistics = Statistics()

    init(
        voiceProcessingRequested: Bool,
        inputKind: String = "unknown",
        source: String = "live",
        bufferLimit: Int = 32,
        tapsInput: Bool = false,
        tapBufferLimit: Int = 256,
        diagnostics: DiagnosticRecorder = .shared,
        makeProcessors: @Sendable () -> [any AudioFrameProcessor] = { [] }
    ) {
        let processors = makeProcessors()
        self.processors = processors
        profile = AudioProcessingProfile(
            stageIDs: processors.map(\.id),
            voiceProcessingRequested: voiceProcessingRequested,
            inputKind: inputKind,
            source: source
        )
        self.diagnostics = diagnostics
        (frames, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(bufferLimit))
        if tapsInput {
            let (tap, tapContinuation) = AsyncStream.makeStream(
                of: CapturedAudioFrame.self,
                bufferingPolicy: .bufferingNewest(tapBufferLimit)
            )
            inputTap = tap
            self.tapContinuation = tapContinuation
        } else {
            inputTap = nil
            tapContinuation = nil
        }
    }

    /// Processes `input` until it ends, then finishes `frames`. Call once.
    func run(input: AsyncStream<CapturedAudioFrame>) async {
        await diagnostics.record(category: "audio", name: "processing_started", fields: profile.diagnosticFields)
        for await frame in input {
            process(frame)
        }
        continuation.finish()
        tapContinuation?.finish()
        await diagnostics.record(category: "audio", name: "processing_stopped", fields: diagnosticFields())
    }

    func currentStatistics() -> Statistics { statistics }

    private func process(_ frame: CapturedAudioFrame) {
        let started = ContinuousClock.now
        statistics.framesIn += 1
        statistics.maxInputAge = max(statistics.maxInputAge, started - frame.capturedAt)
        tap(frame)

        var buffer: AVAudioPCMBuffer? = frame.buffer
        for processor in processors {
            guard let current = buffer else { break }
            buffer = processor.process(current)
        }

        let elapsed = ContinuousClock.now - started
        statistics.maxProcessing = max(statistics.maxProcessing, elapsed)
        statistics.totalProcessing += elapsed

        guard let buffer else {
            statistics.discarded += 1
            return
        }
        statistics.framesOut += 1
        if case .dropped = continuation.yield(CapturedAudioFrame(buffer: buffer, capturedAt: frame.capturedAt)) {
            statistics.overflowed += 1
        }
    }

    /// Hands the unprocessed frame to the recorder. Processors may change a buffer in
    /// place, so the recorder gets its own copy unless nothing will touch the original.
    private func tap(_ frame: CapturedAudioFrame) {
        guard let tapContinuation else { return }
        var recorded = frame
        if !processors.isEmpty {
            guard let copy = frame.buffer.copyPCMBuffer() else {
                statistics.tapCopyFailures += 1
                return
            }
            recorded = CapturedAudioFrame(buffer: copy, capturedAt: frame.capturedAt)
        }
        if case .dropped = tapContinuation.yield(recorded) {
            statistics.tapOverflowed += 1
        }
    }

    private func diagnosticFields() -> [String: String] {
        var fields = profile.diagnosticFields
        fields["frames_in"] = String(statistics.framesIn)
        fields["frames_out"] = String(statistics.framesOut)
        fields["discarded"] = String(statistics.discarded)
        fields["overflowed"] = String(statistics.overflowed)
        fields["max_processing_us"] = String(Self.microseconds(statistics.maxProcessing))
        fields["mean_processing_us"] = String(
            statistics.framesIn == 0 ? 0 : Self.microseconds(statistics.totalProcessing) / statistics.framesIn
        )
        fields["max_input_age_ms"] = String(Self.microseconds(statistics.maxInputAge) / 1_000)
        for processor in processors {
            fields.merge(processor.diagnosticFields) { current, _ in current }
        }
        if tapContinuation != nil {
            fields["recording_overflowed"] = String(statistics.tapOverflowed)
            fields["recording_copy_failures"] = String(statistics.tapCopyFailures)
        }
        return fields
    }

    private static func microseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1_000_000 + Int(attoseconds / 1_000_000_000_000)
    }
}
