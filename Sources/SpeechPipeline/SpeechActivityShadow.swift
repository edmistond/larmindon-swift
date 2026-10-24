import AVFAudio
import Foundation

/// Phase 0 of `vad-gating-plan.md`: runs Apple's speech detector beside server captioning
/// and logs what a speech gate *would* have withheld, while every frame still goes to the
/// provider untouched.
///
/// It answers three questions in diagnostics (category `vad`):
/// - Does a detector-only `SpeechAnalyzer` work at all? `vad_detector_prepared`,
///   `vad_detector_failed`, the first `vad_result` events and the periodic `vad_window`.
/// - How late does it decide? The onset-lag histogram sizes the pre-roll a real gate needs.
/// - What would the gate have cut? Each provider word mostly inside a withheld stretch is a
///   clipped word (`vad_withheld_token`); `vad_shadow_summary` totals them per run.
///
/// No transcript text is logged, only timing.
final class SpeechActivityShadow: @unchecked Sendable {
    struct Configuration: Sendable {
        var sensitivity: VADSensitivity
        var onsetPadding: Duration = .milliseconds(300)
        var hangover: Duration = .milliseconds(1_000)
        /// How long to keep auditing after capture ends, while the provider finalizes its
        /// last words. Soniox's graceful shutdown allows 5 s.
        var tokenGracePeriod: Duration = .seconds(8)
        var windowInterval: Duration = .seconds(30)
        var rawResultLimit = 40
        var findingLimit = 60
        /// Frames waiting for the detector, mostly while it prepares. Positions are explicit,
        /// so overflow only leaves audio unjudged; about 10 s at the default buffer size.
        var detectorBacklog = 512
    }

    private struct PositionedFrame: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let position: Duration
    }

    private let configuration: Configuration
    private let diagnostics: DiagnosticRecorder
    private let detector: any SpeechActivityDetecting
    private let delay: AsyncDelay
    private let clock = ContinuousClock()

    private let lock = NSLock()
    private var runStartedAt: ContinuousClock.Instant?
    private var timeline = SonioxStreamTimeline()
    private var fed: Duration = .zero
    private var frames = 0
    private var feedFailures = 0
    private var nextWindowAt: Duration
    private var gate: SimulatedSpeechGate
    private var closedStretches: [ShadowTokenAudit.ClosedStretch] = []
    private var closedTotal: Duration = .zero
    private var segments = 0
    private var audit = ShadowTokenAudit()
    private var results = 0
    private var speechResults = 0
    private var previousResultWasSpeech = false
    private var onsetLag = LatencyHistogram()
    private var resultLag = LatencyHistogram()
    private var resultLength = LatencyHistogram()
    private var rawResultsLogged = 0
    private var findingsLogged = 0
    private var preparation: SpeechActivityPreparation?
    private var prepareDuration: Duration?
    private var failure: String?

    init(
        configuration: Configuration,
        diagnostics: DiagnosticRecorder = .shared,
        detector: any SpeechActivityDetecting,
        delay: AsyncDelay = .continuous
    ) {
        self.configuration = configuration
        self.diagnostics = diagnostics
        self.detector = detector
        self.delay = delay
        nextWindowAt = configuration.windowInterval
        gate = SimulatedSpeechGate(
            onsetPadding: configuration.onsetPadding,
            hangover: configuration.hangover
        )
    }

    @available(iOS 26.0, macOS 26.0, *)
    convenience init(sensitivity: VADSensitivity, diagnostics: DiagnosticRecorder = .shared) {
        self.init(
            configuration: Configuration(sensitivity: sensitivity),
            diagnostics: diagnostics,
            detector: SpeechActivityDetector(sensitivity: sensitivity)
        )
    }

    /// Passes every frame through unchanged, feeding the detector on the side. The returned
    /// stream ends when `frames` does, and the run's summary is logged after the grace
    /// period. Call once.
    func tee(_ frames: AsyncStream<CapturedAudioFrame>) -> AsyncStream<CapturedAudioFrame> {
        let (output, outputContinuation) = AsyncStream.makeStream(
            of: CapturedAudioFrame.self,
            bufferingPolicy: .bufferingNewest(32)
        )
        let (detectorFrames, detectorContinuation) = AsyncStream.makeStream(
            of: PositionedFrame.self,
            bufferingPolicy: .bufferingNewest(configuration.detectorBacklog)
        )
        withLock { runStartedAt = clock.now }
        Task.detached { [self] in
            for await frame in frames {
                // First, so the detector never delays the provider.
                outputContinuation.yield(frame)
                let (position, window) = noteFed(frame)
                detectorContinuation.yield(PositionedFrame(buffer: frame.buffer, position: position))
                if let window {
                    await diagnostics.record(category: "vad", name: "vad_window", fields: window)
                }
            }
            outputContinuation.finish()
            detectorContinuation.finish()
        }
        Task.detached { [self] in
            await runDetector(detectorFrames)
        }
        return output
    }

    /// The provider's newly finalized words, in capture time.
    func auditFinalizedWords(_ words: [CapturedTimeSpan]) {
        guard !words.isEmpty else { return }
        let findings = withLock {
            audit.add(words)
            return evaluateAuditLocked()
        }
        guard !findings.isEmpty else { return }
        Task { await record(findings) }
    }

    // MARK: - Detector

    private func runDetector(_ detectorFrames: AsyncStream<PositionedFrame>) async {
        var isPrepared = false
        var hasFailed = false
        var resultsTask: Task<Void, Never>?
        for await frame in detectorFrames {
            guard !hasFailed else { continue }
            if !isPrepared {
                isPrepared = true
                let started = clock.now
                do {
                    let preparation = try await detector.prepare(naturalFormat: frame.buffer.format)
                    let elapsed = started.duration(to: clock.now)
                    withLock {
                        self.preparation = preparation
                        prepareDuration = elapsed
                    }
                    var fields: [String: String] = [
                        "asset_status": preparation.assetStatus,
                        "installed_assets": String(preparation.installedAssets),
                        "analysis_rate": String(Int(preparation.analysisFormat.sampleRate)),
                        "analysis_channels": String(preparation.analysisFormat.channelCount),
                        "input_rate": String(Int(frame.buffer.format.sampleRate)),
                        "prepare_ms": String(elapsed.wholeMilliseconds),
                        "first_position_ms": String(frame.position.wholeMilliseconds),
                    ]
                    fields.merge(preparation.details) { current, _ in current }
                    await diagnostics.record(category: "vad", name: "vad_detector_prepared", fields: fields)
                    resultsTask = Task { await consumeResults() }
                } catch {
                    hasFailed = true
                    await noteFailure(error, stage: "prepare")
                    continue
                }
            }
            if !detector.feed(frame.buffer, at: frame.position) {
                withLock { feedFailures += 1 }
            }
        }
        if isPrepared, !hasFailed {
            await detector.finish()
        }
        await resultsTask?.value
        try? await delay.sleep(configuration.tokenGracePeriod)
        await finishRun()
    }

    private func consumeResults() async {
        do {
            for try await result in detector.results {
                let (rawFields, segmentFields, findings) = withLock { observeLocked(result) }
                if let rawFields {
                    await diagnostics.record(category: "vad", name: "vad_result", fields: rawFields)
                }
                for fields in segmentFields {
                    await diagnostics.record(category: "vad", name: "vad_segment", fields: fields)
                }
                await record(findings)
            }
        } catch {
            await noteFailure(error, stage: "results")
        }
    }

    private func noteFailure(_ error: any Error, stage: String) async {
        let message = "\(stage): \(error.localizedDescription)"
        withLock { failure = failure ?? message }
        await diagnostics.record(
            category: "vad",
            name: "vad_detector_failed",
            fields: ["stage": stage, "message": error.localizedDescription]
        )
    }

    // MARK: - State (call with `lock` held)

    private func noteFed(_ frame: CapturedAudioFrame) -> (Duration, [String: String]?) {
        withLock {
            let position = fed
            let length = frame.duration
            timeline.append(duration: length, capturedAt: frame.capturedAt)
            fed += length
            frames += 1
            guard fed >= nextWindowAt else { return (position, nil) }
            nextWindowAt = fed + configuration.windowInterval
            return (
                position,
                [
                    "fed_ms": String(fed.wholeMilliseconds),
                    "frames": String(frames),
                    "results": String(results),
                    "speech_results": String(speechResults),
                    "covered_ms": String(gate.coveredThrough.wholeMilliseconds),
                    "coverage_lag_ms": String((fed - gate.coveredThrough).wholeMilliseconds),
                    "withheld_ms": String(closedTotal.wholeMilliseconds),
                    "feed_failures": String(feedFailures),
                ]
            )
        }
    }

    private func observeLocked(
        _ result: SpeechActivityResult
    ) -> ([String: String]?, [[String: String]], [ShadowTokenAudit.Finding]) {
        let now = clock.now
        results += 1
        resultLength.record(result.end - result.start)
        let lag = capturedAt(result.end).map { $0.duration(to: now) }
        if let lag { resultLag.record(lag) }
        if result.speechDetected {
            speechResults += 1
            if !previousResultWasSpeech, let onset = capturedAt(result.start) {
                onsetLag.record(onset.duration(to: now))
            }
        }
        previousResultWasSpeech = result.speechDetected

        var rawFields: [String: String]?
        if rawResultsLogged < configuration.rawResultLimit {
            rawResultsLogged += 1
            rawFields = [
                "index": String(results),
                "start_ms": String(result.start.wholeMilliseconds),
                "end_ms": String(result.end.wholeMilliseconds),
                "speech": String(result.speechDetected),
                "finalized_ms": String(result.finalizedThrough.wholeMilliseconds),
                "lag_ms": lag.map { String($0.wholeMilliseconds) } ?? "unavailable",
            ]
        }
        let segmentFields = applyLocked(
            gate.observe(start: result.start, end: result.end, speechDetected: result.speechDetected)
        )
        return (rawFields, segmentFields, evaluateAuditLocked())
    }

    /// Folds settled gate stretches into the totals and the audit's closed list, returning
    /// `vad_segment` fields for each finished open stretch.
    private func applyLocked(_ events: [SimulatedSpeechGate.Event]) -> [[String: String]] {
        var segmentFields: [[String: String]] = []
        for event in events {
            switch event {
            case .opened(let interval):
                segments += 1
                segmentFields.append([
                    "start_ms": String(interval.start.wholeMilliseconds),
                    "end_ms": String(interval.end.wholeMilliseconds),
                    "duration_ms": String(interval.duration.wholeMilliseconds),
                ])
            case .closed(let interval):
                closedTotal += interval.duration
                if let start = capturedAt(interval.start), let end = capturedAt(interval.end) {
                    // Only the stretch `finish` closes at the end of the run never reopens.
                    closedStretches.append(
                        .init(span: CapturedTimeSpan(start: start, end: end), reopened: gate.isOpen)
                    )
                    if closedStretches.count > 512 {
                        closedStretches.removeFirst(closedStretches.count - 512)
                    }
                }
            }
        }
        return segmentFields
    }

    /// Words wait while their audio sits in a closed stretch that hasn't ended: whether the
    /// gate reopens, and how soon, is part of what each finding reports.
    private func evaluateAuditLocked() -> [ShadowTokenAudit.Finding] {
        guard !audit.pending.isEmpty,
            let evaluable = capturedAt(gate.closedStretchStart ?? gate.settledThrough)
        else { return [] }
        return audit.evaluate(settledThrough: evaluable, closed: closedStretches)
    }

    /// Stream position to capture time, clamped to the audio actually fed: the analysis
    /// format's rounding can put a result's end a sample past it.
    private func capturedAt(_ position: Duration) -> ContinuousClock.Instant? {
        let clamped = min(max(.zero, position), fed)
        return timeline.capturedAt(streamMilliseconds: Int(clamped.wholeMilliseconds))
    }

    // MARK: - Reporting

    private func record(_ findings: [ShadowTokenAudit.Finding]) async {
        let fields: [[String: String]] = withLock {
            findings.compactMap { finding in
                guard findingsLogged < configuration.findingLimit else { return nil }
                findingsLogged += 1
                let offset = runStartedAt.map { $0.duration(to: finding.token.start) } ?? .zero
                return [
                    "run_offset_ms": String(offset.wholeMilliseconds),
                    "duration_ms": String(finding.token.duration.wholeMilliseconds),
                    "withheld_ms": String(finding.withheld.wholeMilliseconds),
                    "clipped": String(finding.isClipped),
                    "since_close_ms": String(finding.sinceClose.wholeMilliseconds),
                    "until_open_ms": finding.untilOpen.map { String($0.wholeMilliseconds) } ?? "none",
                ]
            }
        }
        for entry in fields {
            await diagnostics.record(category: "vad", name: "vad_withheld_token", fields: entry)
        }
    }

    private func finishRun() async {
        let (segmentFields, findings, summary) = withLock {
            let segmentFields = applyLocked(gate.finish(through: gate.coveredThrough))
            let findings = evaluateAuditLocked()
            audit.abandonPending()
            return (segmentFields, findings, summaryFieldsLocked())
        }
        for fields in segmentFields {
            await diagnostics.record(category: "vad", name: "vad_segment", fields: fields)
        }
        await record(findings)
        await diagnostics.record(category: "vad", name: "vad_shadow_summary", fields: summary)
    }

    private func summaryFieldsLocked() -> [String: String] {
        let covered = gate.coveredThrough
        var fields: [String: String] = [
            "sensitivity": configuration.sensitivity.rawValue,
            "onset_padding_ms": String(configuration.onsetPadding.wholeMilliseconds),
            "hangover_ms": String(configuration.hangover.wholeMilliseconds),
            "asset_status": preparation?.assetStatus ?? "unprepared",
            "prepare_ms": prepareDuration.map { String($0.wholeMilliseconds) } ?? "",
            "error": failure ?? "",
            "fed_ms": String(fed.wholeMilliseconds),
            "frames": String(frames),
            "feed_failures": String(feedFailures),
            "covered_ms": String(covered.wholeMilliseconds),
            "results": String(results),
            "speech_results": String(speechResults),
            "segments": String(segments),
            "withheld_ms": String(closedTotal.wholeMilliseconds),
            "withheld_fraction":
                covered > .zero ? String(format: "%.3f", closedTotal / covered) : "",
            "tokens_evaluated": String(audit.evaluated),
            "tokens_clipped": String(audit.clipped),
            "tokens_partial": String(audit.partial),
            "tokens_undetermined": String(audit.undetermined),
            "withheld_token_ms": String(audit.withheldAudio.wholeMilliseconds),
        ]
        fields.merge(onsetLag.fields(prefix: "onset_lag")) { _, new in new }
        fields.merge(resultLag.fields(prefix: "result_lag")) { _, new in new }
        fields.merge(resultLength.fields(prefix: "result_length")) { _, new in new }
        return fields
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

extension Duration {
    var wholeMilliseconds: Int64 { wholeMicroseconds / 1_000 }
}
