import AVFAudio
import Foundation
import XCTest
@testable import LarmindonKit

/// Network changes mid-session: bundle `larmindon-diagnostics-BBE900D2` showed every
/// transport loss (Wi-Fi → cellular while driving, a timeout in the background) ending the
/// whole session. In the foreground that meant pressing Start again; in the background it
/// stopped capture, iOS suspended the app, and captions were simply gone.
@MainActor
final class SonioxReconnectTests: XCTestCase {
    private let delay = ManualDelay()

    private func makeSource(
        transports: FakeWebSocketTransportSequence,
        path: FakeNetworkPath,
        diagnostics: DiagnosticRecorder = DiagnosticRecorder(capacity: 200),
        audioEncoding: SonioxAudioEncoding = .pcm
    ) -> SonioxTranscriptionSource {
        let source = SonioxTranscriptionSource(
            apiKey: "test-key",
            diagnostics: diagnostics,
            makeTransport: { _ in transports.next() },
            makePathObserver: { path },
            audioEncoding: audioEncoding
        )
        source.delay = delay.dependency
        return source
    }

    private func next(
        _ iterator: inout AsyncStream<CaptionResult>.Iterator,
        where predicate: (CaptionResult) -> Bool
    ) async -> CaptionResult? {
        while let result = await iterator.next(isolation: #isolation) {
            if predicate(result) { return result }
        }
        return nil
    }

    private static func isFinalized(_ result: CaptionResult) -> Bool {
        if case .finalizedSegments = result { return true }
        return false
    }

    private static func isVolatile(_ result: CaptionResult) -> Bool {
        if case .volatileSegments = result { return true }
        return false
    }

    private static func isInterrupted(_ result: CaptionResult) -> Bool {
        if case .connectionInterrupted = result { return true }
        return false
    }

    private static func isFailure(_ result: CaptionResult) -> Bool {
        if case .failure = result { return true }
        return false
    }

    private static func isNumberingRestartRestoredOrFailed(_ result: CaptionResult) -> Bool {
        result == .speakerNumberingRestarted || isRestoredOrFailed(result)
    }

    private static func isRestoredOrFailed(_ result: CaptionResult) -> Bool {
        switch result {
        case .connectionRestored, .failure: return true
        default: return false
        }
    }

    func testDroppedConnectionReconnectsAndKeepsStreaming() async throws {
        let transports = FakeWebSocketTransportSequence(count: 2)
        let diagnostics = DiagnosticRecorder(capacity: 200)
        let source = makeSource(transports: transports, path: FakeNetworkPath(), diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        // Words already final but not yet a sentence are still in the preview when the
        // network drops. A new stream won't know about them.
        await transports[0].enqueue(.text(#"{"tokens":[{"text":"Great","is_final":true,"speaker":"1"}]}"#))
        let preview = await next(&results, where: Self.isVolatile)
        XCTAssertEqual(preview, .volatileSegments([CaptionSegment(text: "Great", speakerID: "1")]))

        await transports[0].dropConnection()

        let flushed = await next(&results, where: Self.isFinalized)
        XCTAssertEqual(flushed, .finalizedSegments([CaptionSegment(text: "Great", speakerID: "1")]))
        let interrupted = await next(&results, where: Self.isInterrupted)
        XCTAssertEqual(interrupted, .connectionInterrupted(SonioxTranscriptionSource.connectionLostMessage))
        // A new stream numbers its speakers from scratch, and says so before restoring.
        let renumbered = await next(&results, where: Self.isNumberingRestartRestoredOrFailed)
        XCTAssertEqual(renumbered, .speakerNumberingRestarted)
        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        XCTAssertEqual(transports.connectionsRequested, 2)
        for index in 0..<2 {
            let headers = await transports[index].connectionHeaders
            XCTAssertEqual(headers, ["Authorization": "Bearer test-key"])
        }
        let replacementConfiguration = await transports[1].sentTextMessages
        XCTAssertEqual(replacementConfiguration.count, 1, "the new stream must be configured")
        let configurationData = try XCTUnwrap(replacementConfiguration.first?.data(using: .utf8))
        let configurationJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: configurationData) as? [String: Any])
        XCTAssertNil(configurationJSON["api_key"])

        // Capture was never interrupted; its frames now go to the new connection.
        frameContinuation.yield(CapturedAudioFrame(buffer: try makeTenMillisecondBuffer()))
        await transports[1].waitForBinaryMessageCount(1)

        await transports[1].enqueue(.text(#"{"tokens":[{"text":"Back.","is_final":true}]}"#))
        let resumed = await next(&results, where: Self.isFinalized)
        XCTAssertEqual(resumed, .finalizedSegments([CaptionSegment(text: "Back.")]))

        // Stop still finishes the (new) stream gracefully.
        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[1].waitForTextMessageCount(2)
        await transports[1].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value
        let closeCodes = await transports[1].closeCodes
        XCTAssertEqual(closeCodes.last, .normalClosure)

        let names = await diagnostics.snapshot().map(\.name)
        XCTAssertTrue(names.contains("soniox_connection_lost"))
        XCTAssertTrue(names.contains("soniox_reconnected"))
        XCTAssertFalse(names.contains("soniox_error"))
    }

    /// A container stream can't be joined midway: each Soniox connection needs its own Ogg
    /// headers first, and its pages numbered from the start.
    func testOpusReconnectStartsTheNewStreamWithFreshOggHeaders() async throws {
        let transports = FakeWebSocketTransportSequence(count: 2)
        let source = makeSource(transports: transports, path: FakeNetworkPath(), audioEncoding: .opus)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)
        for _ in 0..<4 {
            frameContinuation.yield(CapturedAudioFrame(buffer: try makeTenMillisecondBuffer()))
        }
        await transports[0].waitForBinaryMessageCount(2)

        await transports[0].dropConnection()
        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)

        let replacementText = await transports[1].sentTextMessages
        let configurationText = try XCTUnwrap(replacementText.first)
        XCTAssertTrue(configurationText.contains(#""audio_format":"auto""#))
        await transports[1].waitForBinaryMessageCount(1)
        let replacementBinary = await transports[1].sentBinaryMessages
        let header = try XCTUnwrap(replacementBinary.first)
        XCTAssertEqual(header.prefix(4), Data("OggS".utf8))
        XCTAssertNotNil(header.range(of: Data("OpusHead".utf8)))

        // Two 10 ms buffers make one 20 ms Opus packet.
        for _ in 0..<2 {
            frameContinuation.yield(CapturedAudioFrame(buffer: try makeTenMillisecondBuffer()))
        }
        await transports[1].waitForBinaryMessageCount(2)
        let firstAudioPage = await transports[1].sentBinaryMessages[1]
        XCTAssertEqual(firstAudioPage.prefix(4), Data("OggS".utf8))
        let pageSequence = firstAudioPage[18..<22].enumerated().reduce(UInt32(0)) {
            $0 | UInt32($1.element) << (8 * UInt32($1.offset))
        }
        XCTAssertEqual(pageSequence, 2, "the new stream's audio follows its own two header pages")

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[1].waitForTextMessageCount(2)
        await transports[1].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value
    }

    func testReconnectWaitsForUsableNetworkPath() async throws {
        let transports = FakeWebSocketTransportSequence(count: 2)
        let path = FakeNetworkPath(isSatisfied: false)
        let source = makeSource(transports: transports, path: path)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].dropConnection()
        _ = await next(&results, where: Self.isInterrupted)
        await path.waitUntilSomeoneIsWaiting()
        XCTAssertEqual(transports.connectionsRequested, 1, "no attempt while the path is down")

        path.setSatisfied(true)
        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        XCTAssertEqual(transports.connectionsRequested, 2)

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[1].waitForTextMessageCount(2)
        await transports[1].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value
    }

    func testFailedAttemptsBackOffAndANetworkChangeCutsTheWaitShort() async throws {
        let transports = FakeWebSocketTransportSequence(count: 4)
        await transports[1].failConnect(with: .connectionFailed("The Internet connection appears to be offline."))
        await transports[2].failConnect(with: .connectionFailed("The Internet connection appears to be offline."))
        let path = FakeNetworkPath()
        let diagnostics = DiagnosticRecorder(capacity: 200)
        let source = makeSource(transports: transports, path: path, diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].dropConnection()

        // Attempt 1 is immediate and fails; attempt 2 waits out a 1 s backoff.
        await delay.waitUntilScheduled(.seconds(1))
        XCTAssertEqual(transports.connectionsRequested, 2)
        await delay.advance(by: .seconds(1))

        // Attempt 2 fails too. Attempt 3's 2 s backoff is cut short by Wi-Fi joining.
        await delay.waitUntilScheduled(.seconds(2))
        XCTAssertEqual(transports.connectionsRequested, 3)
        await path.waitUntilSomeoneIsWaiting()
        path.setSatisfied(true)

        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        XCTAssertEqual(transports.connectionsRequested, 4)
        let failures = await diagnostics.snapshot().filter { $0.name == "soniox_reconnect_failed" }
        XCTAssertEqual(failures.count, 2)

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[3].waitForTextMessageCount(2)
        await transports[3].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value
    }

    func testRejectedCredentialsFailWithoutReconnecting() async throws {
        let transports = FakeWebSocketTransportSequence(count: 1)
        let source = makeSource(transports: transports, path: FakeNetworkPath())
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].enqueue(
            .text(#"{"tokens":[],"error_code":401,"error_type":"unauthenticated","error_message":"Invalid API key."}"#)
        )
        let failure = await next(&results) {
            if case .failure = $0 { return true }
            return Self.isInterrupted($0)
        }
        XCTAssertEqual(failure, .failure("Invalid API key."))
        XCTAssertEqual(transports.connectionsRequested, 1)

        frameContinuation.finish()
        await source.stop()
    }

    func testRecoverableErrorsAreTransportLossAndProviderRetryableErrors() {
        XCTAssertTrue(SonioxTranscriptionSource.isRecoverable(SonioxRealtimeClientError.transport("lost")))
        XCTAssertTrue(
            SonioxTranscriptionSource.isRecoverable(
                SonioxRealtimeClientError.provider(
                    SonioxProviderError(
                        code: 413, type: "max_duration_reached", message: "", moreInfo: nil, requestID: nil)
                )
            )
        )
        XCTAssertFalse(
            SonioxTranscriptionSource.isRecoverable(
                SonioxRealtimeClientError.provider(
                    SonioxProviderError(
                        code: 401, type: "unauthenticated", message: "", moreInfo: nil, requestID: nil)
                )
            )
        )
        XCTAssertFalse(SonioxTranscriptionSource.isRecoverable(SonioxRealtimeClientError.invalidResponse("junk")))
        XCTAssertFalse(SonioxTranscriptionSource.isRecoverable(SonioxRealtimeClientError.cancelled))
    }

    func testSilentSocketIsTreatedAsLostAndReplaced() async throws {
        let transports = FakeWebSocketTransportSequence(count: 2)
        let source = makeSource(transports: transports, path: FakeNetworkPath())
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        // Nothing from the server, and nothing from URLSession either.
        await delay.waitUntilScheduled(.seconds(20))
        await delay.advance(by: .seconds(20))

        let interrupted = await next(&results, where: Self.isInterrupted)
        XCTAssertNotNil(interrupted)
        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        XCTAssertEqual(transports.connectionsRequested, 2)
        let staleCloses = await transports[0].closeCodes
        XCTAssertFalse(staleCloses.isEmpty, "the stalled socket must be closed")

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[1].waitForTextMessageCount(2)
        await transports[1].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value
    }

    func testGivesUpAfterMaximumOutage() async throws {
        let transports = FakeWebSocketTransportSequence(count: 1)
        let path = FakeNetworkPath(isSatisfied: false)
        let diagnostics = DiagnosticRecorder(capacity: 200)
        let source = makeSource(transports: transports, path: path, diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].dropConnection()
        _ = await next(&results, where: Self.isInterrupted)
        await delay.waitUntilScheduled(.seconds(600))
        await delay.advance(by: .seconds(600))

        let failure = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(failure, .failure(SonioxTranscriptionSource.reconnectGaveUpMessage))
        XCTAssertEqual(transports.connectionsRequested, 1)
        let names = await diagnostics.snapshot().map(\.name)
        XCTAssertTrue(names.contains("soniox_reconnect_gave_up"))

        frameContinuation.finish()
        await source.stop()
    }

    func testStopWhileReconnectingEndsCleanly() async throws {
        let transports = FakeWebSocketTransportSequence(count: 1)
        let path = FakeNetworkPath(isSatisfied: false)
        let source = makeSource(transports: transports, path: path)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].dropConnection()
        _ = await next(&results, where: Self.isInterrupted)
        await path.waitUntilSomeoneIsWaiting()

        frameContinuation.finish()
        await source.stop()

        var remaining: [CaptionResult] = []
        while let result = await results.next(isolation: #isolation) { remaining.append(result) }
        XCTAssertFalse(remaining.contains(where: Self.isFailure))
        XCTAssertEqual(transports.connectionsRequested, 1)
    }

    // MARK: - Stream resume (#12)

    private static func isRestored(_ result: CaptionResult) -> Bool {
        result == .connectionRestored
    }

    func testDropRejoinsTheSameStreamAndKeepsItsContext() async throws {
        let transports = FakeWebSocketTransportSequence(count: 2)
        let diagnostics = DiagnosticRecorder(capacity: 200)
        let source = makeSource(transports: transports, path: FakeNetworkPath(), diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].enqueue(.text(SonioxStreamResumeTests.reconnectMessage))
        await transports[0].enqueue(.text(#"{"seq":1,"tokens":[{"text":"Great","is_final":true,"speaker":"1"}]}"#))
        _ = await next(&results, where: Self.isVolatile)
        frameContinuation.yield(CapturedAudioFrame(buffer: try makeTenMillisecondBuffer()))
        await transports[0].waitForBinaryMessageCount(1)

        await transports[0].dropConnection()
        // Unlike a new stream, nothing is flushed: the sentence carries on.
        let interrupted = await next(&results) { Self.isInterrupted($0) || Self.isFinalized($0) }
        XCTAssertEqual(interrupted, .connectionInterrupted(SonioxTranscriptionSource.connectionLostMessage))

        await transports[1].enqueue(.text(#"{"type":"reconnected","reconnect_token":"token-2","last_request":0}"#))
        // The same stream keeps its speaker numbers.
        let restored = await next(&results, where: Self.isNumberingRestartRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        let requestMessages = await transports[1].sentTextMessages
        let request = try XCTUnwrap(requestMessages.first)
        XCTAssertTrue(request.contains(#""type":"reconnect""#), "a resume sends no new configuration")
        XCTAssertTrue(request.contains(#""last_seq":1"#))
        // The frame the server never acknowledged goes out again.
        await transports[1].waitForBinaryMessageCount(1)

        await transports[1].enqueue(.text(#"{"seq":2,"tokens":[{"text":" job.","is_final":true,"speaker":"1"}]}"#))
        let sentence = await next(&results, where: Self.isFinalized)
        XCTAssertEqual(sentence, .finalizedSegments([CaptionSegment(text: "Great job.", speakerID: "1")]))

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[1].waitForTextMessageCount(2)
        await transports[1].enqueue(.text(#"{"seq":3,"tokens":[],"finished":true}"#))
        await stop.value
        XCTAssertEqual(transports.connectionsRequested, 2)

        let events = await diagnostics.snapshot()
        let names = events.map(\.name)
        XCTAssertTrue(names.contains("soniox_connection_interrupted"))
        XCTAssertTrue(names.contains("soniox_resumed"))
        XCTAssertFalse(names.contains("soniox_connection_lost"))
        let completed = try XCTUnwrap(events.last { $0.name == "run_completed" })
        XCTAssertEqual(completed.fields["resumes"], "1")
        XCTAssertEqual(completed.fields["reconnects"], "0", "a resume is not counted as a new stream")
    }

    func testRefusedResumeFallsBackToANewStream() async throws {
        let transports = FakeWebSocketTransportSequence(count: 3)
        let diagnostics = DiagnosticRecorder(capacity: 200)
        let source = makeSource(transports: transports, path: FakeNetworkPath(), diagnostics: diagnostics)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].enqueue(.text(SonioxStreamResumeTests.reconnectMessage))
        await transports[0].enqueue(.text(#"{"seq":1,"tokens":[{"text":"Great","is_final":true,"speaker":"1"}]}"#))
        _ = await next(&results, where: Self.isVolatile)
        await transports[0].dropConnection()
        _ = await next(&results, where: Self.isInterrupted)

        await transports[1].enqueue(
            .text(
                #"{"tokens":[],"error_code":400,"error_type":"reconnect_failed","error_message":"The reconnect token is invalid or expired. Start a new stream."}"#
            )
        )
        // The new stream knows nothing of the old one, so what was final is flushed.
        let flushed = await next(&results, where: Self.isFinalized)
        XCTAssertEqual(flushed, .finalizedSegments([CaptionSegment(text: "Great", speakerID: "1")]))
        let renumbered = await next(&results, where: Self.isNumberingRestartRestoredOrFailed)
        XCTAssertEqual(renumbered, .speakerNumberingRestarted)
        let restored = await next(&results, where: Self.isRestoredOrFailed)
        XCTAssertEqual(restored, .connectionRestored)
        XCTAssertEqual(transports.connectionsRequested, 3)
        let configurationMessages = await transports[2].sentTextMessages
        let configuration = try XCTUnwrap(configurationMessages.first)
        XCTAssertTrue(configuration.contains(#""enable_reconnect":true"#))

        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transports[2].waitForTextMessageCount(2)
        await transports[2].enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value

        let names = await diagnostics.snapshot().map(\.name)
        XCTAssertTrue(names.contains("soniox_resume_failed"))
        XCTAssertTrue(names.contains("soniox_resume_abandoned"))
        XCTAssertTrue(names.contains("soniox_reconnected"))
    }

    /// Stop never rejoins a dropped stream: it ends it, and the next Start is a new one.
    func testStopWhileInterruptedEndsTheStreamWithoutResuming() async throws {
        let transports = FakeWebSocketTransportSequence(count: 1)
        let path = FakeNetworkPath(isSatisfied: false)
        let source = makeSource(transports: transports, path: path)
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        var results = source.results.makeAsyncIterator()
        try await source.start(audioFrames: frames)

        await transports[0].enqueue(.text(SonioxStreamResumeTests.reconnectMessage))
        await transports[0].enqueue(.text(#"{"seq":1,"tokens":[]}"#))
        _ = await next(&results, where: Self.isVolatile)
        await transports[0].dropConnection()
        _ = await next(&results, where: Self.isInterrupted)
        await path.waitUntilSomeoneIsWaiting()

        frameContinuation.finish()
        await source.stop()

        var remaining: [CaptionResult] = []
        while let result = await results.next(isolation: #isolation) { remaining.append(result) }
        XCTAssertFalse(remaining.contains(where: Self.isFailure))
        XCTAssertEqual(transports.connectionsRequested, 1)
        let closes = await transports[0].closeCodes
        XCTAssertEqual(closes.last, .normalClosure)
    }

    private func makeTenMillisecondBuffer() throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<480 { samples[index] = sin(Float(index) * 0.1) * 0.2 }
        }
        return buffer
    }
}

@MainActor
final class CaptionSessionReconnectTests: XCTestCase {
    private final class ScriptedSource: TranscriptionSource {
        let name = "Scripted"
        let results: AsyncStream<CaptionResult>
        let continuation: AsyncStream<CaptionResult>.Continuation
        let levelUpdates = AsyncStream<AudioLevelSnapshot> { $0.finish() }

        init() { (results, continuation) = AsyncStream.makeStream() }
        func start() async throws {}
        func stop() async {}
    }

    private final class SpyNotifier: CaptionFailureNotifying {
        private(set) var messages: [String] = []
        func prepare() async {}
        func notifyCaptionsStopped(message: String) async { messages.append(message) }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Transition did not complete")
    }

    private func runningSession(notifier: SpyNotifier = SpyNotifier()) async -> (CaptionSession, ScriptedSource) {
        let source = ScriptedSource()
        let session = CaptionSession(selectedSourceKind: .fake, failureNotifier: notifier)
        session.sourceFactory = { _, _ in source }
        session.delay = ManualDelay().dependency
        session.start()
        await waitUntil { session.activeMode != nil }
        return (session, source)
    }

    func testReconnectKeepsTheSessionRunningAndSaysSo() async {
        let (session, source) = await runningSession()

        source.continuation.yield(.connectionInterrupted("Lost the connection."))
        await waitUntil { session.isReconnecting }
        XCTAssertTrue(session.store.isRunning, "a reconnect must not stop captions")
        XCTAssertEqual(session.lastError, "Lost the connection.")
        XCTAssertEqual(session.speechAnalyzerState, "Reconnecting")

        source.continuation.yield(.connectionRestored)
        await waitUntil { !session.isReconnecting }
        XCTAssertTrue(session.store.isRunning)
        XCTAssertNil(session.lastError)
        XCTAssertEqual(session.speechAnalyzerState, "Running Scripted")

        await session.stop()
    }

    func testNumberingRestartStartsANewSetOfSpeakers() async {
        let (session, source) = await runningSession()
        source.continuation.yield(.finalizedSegments([CaptionSegment(text: "Before.", speakerID: "1")]))
        await waitUntil { session.store.finalizedChunks.count == 1 }

        source.continuation.yield(.speakerNumberingRestarted)
        source.continuation.yield(.finalizedSegments([CaptionSegment(text: "After.", speakerID: "1")]))
        await waitUntil { session.store.finalizedChunks.count == 2 }

        let speakers = session.store.finalizedChunks.compactMap(\.speaker)
        XCTAssertEqual(speakers.map(\.id), ["1", "1"])
        XCTAssertNotEqual(speakers[0], speakers[1])

        await session.stop()
    }

    func testProviderFailureStopsAndNotifies() async {
        let notifier = SpyNotifier()
        let (session, source) = await runningSession(notifier: notifier)

        source.continuation.yield(.connectionInterrupted("Lost the connection."))
        source.continuation.yield(.failure("Couldn’t reconnect."))
        await waitUntil { !session.store.isRunning && !notifier.messages.isEmpty }
        XCTAssertFalse(session.isReconnecting)
        XCTAssertEqual(session.lastError, "Couldn’t reconnect.")
        XCTAssertEqual(notifier.messages, ["Couldn’t reconnect."])
    }
}
