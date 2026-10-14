import AVFAudio
import Foundation
import XCTest
@testable import LarmindonKit

final class SimulatedSpeechGateTests: XCTestCase {
    private func gate() -> SimulatedSpeechGate {
        SimulatedSpeechGate(onsetPadding: .milliseconds(300), hangover: .milliseconds(1_000))
    }

    private func interval(_ start: Int, _ end: Int) -> SimulatedSpeechGate.Interval {
        .init(start: .milliseconds(start), end: .milliseconds(end))
    }

    func testSpeechOpensPaddingEarlyAndClosesAfterHangover() {
        var gate = gate()
        XCTAssertEqual(gate.observe(start: .zero, end: .seconds(1), speechDetected: false), [])
        XCTAssertEqual(gate.settledThrough, .milliseconds(700))

        XCTAssertEqual(
            gate.observe(start: .seconds(1), end: .milliseconds(1_500), speechDetected: true),
            [.closed(interval(0, 700))]
        )
        XCTAssertTrue(gate.isOpen)
        // Inside the hangover: still open.
        XCTAssertEqual(gate.observe(start: .milliseconds(1_500), end: .seconds(2), speechDetected: false), [])
        XCTAssertTrue(gate.isOpen)

        XCTAssertEqual(
            gate.observe(start: .seconds(2), end: .seconds(3), speechDetected: false),
            [.opened(interval(700, 2_500))]
        )
        XCTAssertEqual(gate.closedStretchStart, .milliseconds(2_500))
        XCTAssertEqual(gate.settledThrough, .milliseconds(2_700))
    }

    func testSpeechAtStreamStartLeavesNothingWithheld() {
        var gate = gate()
        XCTAssertEqual(gate.observe(start: .milliseconds(100), end: .milliseconds(600), speechDetected: true), [])
        XCTAssertEqual(gate.finish(through: .milliseconds(800)), [.opened(interval(0, 800))])
    }

    func testSpeechWithinPaddingOfTheHangoverExtendsTheSameStretch() {
        var gate = gate()
        _ = gate.observe(start: .zero, end: .milliseconds(500), speechDetected: true)
        // Hangover runs to 1.5 s; speech at 1.7 s reaches back to 1.4 s, so no gap.
        XCTAssertEqual(gate.observe(start: .milliseconds(1_700), end: .seconds(2), speechDetected: true), [])
        XCTAssertEqual(
            gate.finish(through: .seconds(4)),
            [.opened(interval(0, 3_000)), .closed(interval(3_000, 4_000))]
        )
    }

    func testLaterSpeechFinishesTheOpenStretchAndWithholdsTheGap() {
        var gate = gate()
        _ = gate.observe(start: .zero, end: .milliseconds(500), speechDetected: true)
        XCTAssertEqual(
            gate.observe(start: .seconds(3), end: .milliseconds(3_200), speechDetected: true),
            [.opened(interval(0, 1_500)), .closed(interval(1_500, 2_700))]
        )
    }

    func testFinishOnlyJudgesWhatTheDetectorCovered() {
        var gate = gate()
        _ = gate.observe(start: .zero, end: .seconds(1), speechDetected: false)
        XCTAssertEqual(gate.finish(through: gate.coveredThrough), [.closed(interval(0, 1_000))])
        XCTAssertEqual(gate.settledThrough, .seconds(1))
    }
}

final class ShadowTokenAuditTests: XCTestCase {
    private let base = ContinuousClock.now

    private func span(_ start: Int, _ end: Int) -> CapturedTimeSpan {
        CapturedTimeSpan(start: base + .milliseconds(start), end: base + .milliseconds(end))
    }

    func testClassifiesWordsAgainstWithheldStretches() {
        var audit = ShadowTokenAudit()
        audit.add([span(200, 400), span(1_100, 1_300), span(2_350, 2_550)])
        let findings = audit.evaluate(
            settledThrough: base + .seconds(3),
            closed: [
                .init(span: span(0, 700), reopened: true),
                .init(span: span(2_500, 3_000), reopened: false),
            ]
        )

        XCTAssertEqual(audit.evaluated, 3)
        XCTAssertEqual(audit.clipped, 1)
        XCTAssertEqual(audit.partial, 1)
        XCTAssertEqual(findings.count, 2)
        XCTAssertEqual(findings[0].token, span(200, 400))
        XCTAssertTrue(findings[0].isClipped)
        XCTAssertEqual(findings[0].sinceClose, .milliseconds(200))
        XCTAssertEqual(findings[0].untilOpen, .milliseconds(300))
        XCTAssertFalse(findings[1].isClipped)
        XCTAssertEqual(findings[1].withheld, .milliseconds(50))
        XCTAssertNil(findings[1].untilOpen)
        XCTAssertEqual(audit.withheldAudio, .milliseconds(250))
    }

    func testWordsPastTheSettledPointWaitThenCountAsUndeterminedIfAbandoned() {
        var audit = ShadowTokenAudit()
        audit.add([span(900, 1_100)])
        XCTAssertEqual(audit.evaluate(settledThrough: base + .seconds(1), closed: []), [])
        XCTAssertEqual(audit.pending.count, 1)
        audit.abandonPending()
        XCTAssertEqual(audit.undetermined, 1)
        XCTAssertEqual(audit.evaluated, 0)
    }
}

final class SpeechActivityShadowTests: XCTestCase {
    private static let frameMilliseconds = 100

    func testPassesEveryFrameThroughAndReportsClippedWords() async throws {
        let detector = FakeSpeechActivityDetector()
        let diagnostics = DiagnosticRecorder(capacity: 500)
        let shadow = makeShadow(detector: detector, diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        let output = shadow.tee(frames)
        let base = ContinuousClock.now

        for index in 0..<30 {
            frameContinuation.yield(
                CapturedAudioFrame(
                    buffer: try makeBuffer(),
                    capturedAt: base + .milliseconds((index + 1) * Self.frameMilliseconds)
                )
            )
        }
        try await detector.waitForFeeds(30)
        XCTAssertEqual(detector.fedPositions.last, .milliseconds(2_900))

        detector.emit(start: 0, end: 1_000, speech: false)
        detector.emit(start: 1_000, end: 1_500, speech: true)
        detector.emit(start: 1_500, end: 3_000, speech: false)
        shadow.auditFinalizedWords([
            CapturedTimeSpan(start: base + .milliseconds(200), end: base + .milliseconds(400)),
            CapturedTimeSpan(start: base + .milliseconds(1_100), end: base + .milliseconds(1_300)),
            CapturedTimeSpan(start: base + .milliseconds(2_350), end: base + .milliseconds(2_550)),
        ])
        frameContinuation.finish()

        var passedThrough = 0
        for await _ in output { passedThrough += 1 }
        XCTAssertEqual(passedThrough, 30)

        let summary = try await waitForEvent(named: "vad_shadow_summary", in: diagnostics)
        XCTAssertEqual(summary.fields["results"], "3")
        XCTAssertEqual(summary.fields["speech_results"], "1")
        XCTAssertEqual(summary.fields["segments"], "1")
        // Withheld: 0–0.7 s before the onset padding, 2.5–3.0 s after the hangover.
        XCTAssertEqual(summary.fields["withheld_ms"], "1200")
        XCTAssertEqual(summary.fields["withheld_fraction"], "0.400")
        XCTAssertEqual(summary.fields["tokens_evaluated"], "3")
        XCTAssertEqual(summary.fields["tokens_clipped"], "1")
        XCTAssertEqual(summary.fields["tokens_partial"], "1")
        XCTAssertEqual(summary.fields["tokens_undetermined"], "0")
        XCTAssertEqual(summary.fields["error"], "")

        let events = await diagnostics.snapshot()
        let withheld = events.filter { $0.name == "vad_withheld_token" }
        XCTAssertEqual(withheld.count, 2)
        let clipped = try XCTUnwrap(withheld.first { $0.fields["clipped"] == "true" })
        XCTAssertEqual(clipped.fields["since_close_ms"], "200")
        XCTAssertEqual(clipped.fields["until_open_ms"], "300")
        XCTAssertEqual(events.filter { $0.name == "vad_result" }.count, 3)
        XCTAssertEqual(events.first { $0.name == "vad_detector_prepared" }?.fields["asset_status"], "installed")
    }

    func testDetectorFailureStillPassesAudioAndIsReported() async throws {
        let detector = FakeSpeechActivityDetector()
        detector.prepareError = TranscriptionSourceError.unavailable("no detector")
        let diagnostics = DiagnosticRecorder(capacity: 500)
        let shadow = makeShadow(detector: detector, diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        let output = shadow.tee(frames)
        shadow.auditFinalizedWords([
            CapturedTimeSpan(start: .now, end: .now + .milliseconds(100))
        ])

        for _ in 0..<5 {
            frameContinuation.yield(CapturedAudioFrame(buffer: try makeBuffer()))
        }
        frameContinuation.finish()
        var passedThrough = 0
        for await _ in output { passedThrough += 1 }
        XCTAssertEqual(passedThrough, 5)

        let summary = try await waitForEvent(named: "vad_shadow_summary", in: diagnostics)
        XCTAssertEqual(summary.fields["error"], "prepare: no detector")
        XCTAssertEqual(summary.fields["results"], "0")
        XCTAssertEqual(summary.fields["tokens_undetermined"], "1")
        XCTAssertEqual(detector.fedPositions, [])
        let failure = try await waitForEvent(named: "vad_detector_failed", in: diagnostics)
        XCTAssertEqual(failure.fields["stage"], "prepare")
    }

    @MainActor
    func testSonioxReportsFinalizedWordsInCaptureTime() async throws {
        let transport = FakeWebSocketTransport()
        let source = SonioxTranscriptionSource(
            apiKey: "test-key",
            diagnostics: DiagnosticRecorder(capacity: 100),
            transport: transport
        )
        let reported = LockedSpans()
        source.onFinalizedWords = { reported.append($0) }
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        let capturedAt = ContinuousClock.now
        frameContinuation.yield(CapturedAudioFrame(buffer: try makeBuffer(), capturedAt: capturedAt))
        await transport.waitForBinaryMessageCount(1)
        await transport.enqueue(
            .text(
                """
                {"tokens":[{"text":"Hi","start_ms":20,"end_ms":60,"is_final":true},{"text":" ","start_ms":60,"end_ms":60,"is_final":true},{"text":"<fin>","is_final":true}],"final_audio_proc_ms":60,"total_audio_proc_ms":60}
                """
            )
        )
        _ = await results.next()

        // The 100 ms frame ends at `capturedAt`, so stream position p is capturedAt − (100 − p).
        XCTAssertEqual(
            reported.spans,
            [CapturedTimeSpan(start: capturedAt - .milliseconds(80), end: capturedAt - .milliseconds(40))]
        )

        frameContinuation.finish()
        let stopTask = Task { await source.stop() }
        await transport.waitForTextMessageCount(2)
        await transport.enqueue(
            .text(#"{"tokens":[],"final_audio_proc_ms":100,"total_audio_proc_ms":100,"finished":true}"#)
        )
        await stopTask.value
    }

    // MARK: - Helpers

    private func makeShadow(
        detector: FakeSpeechActivityDetector,
        diagnostics: DiagnosticRecorder
    ) -> SpeechActivityShadow {
        var configuration = SpeechActivityShadow.Configuration(sensitivity: .medium)
        configuration.tokenGracePeriod = .zero
        return SpeechActivityShadow(
            configuration: configuration,
            diagnostics: diagnostics,
            detector: detector,
            delay: AsyncDelay { _ in }
        )
    }

    private func makeBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let frameCount = AVAudioFrameCount(48 * Self.frameMilliseconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        return buffer
    }

    private func waitForEvent(
        named name: String,
        in diagnostics: DiagnosticRecorder
    ) async throws -> DiagnosticEvent {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let event = await diagnostics.snapshot().first(where: { $0.name == name }) {
                return event
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("no \(name) event within 2 s")
        throw CancellationError()
    }
}

private final class FakeSpeechActivityDetector: SpeechActivityDetecting, @unchecked Sendable {
    let results: AsyncThrowingStream<SpeechActivityResult, any Error>
    private let continuation: AsyncThrowingStream<SpeechActivityResult, any Error>.Continuation
    private let lock = NSLock()
    private var positions: [Duration] = []
    var prepareError: (any Error)?

    init() {
        (results, continuation) = AsyncThrowingStream.makeStream()
    }

    var fedPositions: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return positions
    }

    func prepare(naturalFormat: AVAudioFormat) async throws -> SpeechActivityPreparation {
        if let prepareError { throw prepareError }
        return SpeechActivityPreparation(
            assetStatus: "installed",
            installedAssets: false,
            analysisFormat: naturalFormat
        )
    }

    func feed(_ buffer: AVAudioPCMBuffer, at streamPosition: Duration) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        positions.append(streamPosition)
        return true
    }

    func finish() async {
        continuation.finish()
    }

    func emit(start: Int, end: Int, speech: Bool) {
        continuation.yield(
            SpeechActivityResult(
                start: .milliseconds(start),
                end: .milliseconds(end),
                speechDetected: speech,
                finalizedThrough: .milliseconds(end)
            )
        )
    }

    func waitForFeeds(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while fedPositions.count < count {
            guard ContinuousClock.now < deadline else {
                XCTFail("detector fed \(fedPositions.count) of \(count) frames")
                return
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class LockedSpans: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CapturedTimeSpan] = []

    var spans: [CapturedTimeSpan] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func append(_ spans: [CapturedTimeSpan]) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(contentsOf: spans)
    }
}
