import XCTest
@testable import LarmindonKit

/// 03B: any provider that consumes session audio gets the capture frame stream through
/// `SessionAudioTranscriptionSource`, without `CaptionSession` naming a concrete type.
@MainActor
final class SessionAudioSourceTests: XCTestCase {
    private struct StubCredentials: ProviderCredentialStore {
        func hasCredential(for provider: TranscriptionMode) -> Bool { true }
        func credential(for provider: TranscriptionMode) throws -> String? { "test-key" }
        func saveCredential(_ credential: String, for provider: TranscriptionMode) throws {}
        func removeCredential(for provider: TranscriptionMode) throws {}
    }

    /// Not Soniox: proves the session asks for the capability, not the type.
    private final class FramesSource: SessionAudioTranscriptionSource {
        let name = "Frames"
        let results: AsyncStream<CaptionResult>
        let levelUpdates: AsyncStream<AudioLevelSnapshot>
        private(set) var receivedFrames = false
        private(set) var plainStartCalled = false

        init() {
            results = AsyncStream { _ in }
            levelUpdates = AsyncStream { _ in }
        }

        func start() async throws { plainStartCalled = true }
        private(set) var firstFrameArrived = false
        func start(audioFrames: AsyncStream<CapturedAudioFrame>) async throws {
            receivedFrames = true
            Task { @MainActor [weak self] in
                for await _ in audioFrames {
                    self?.firstFrameArrived = true
                    return
                }
            }
        }
        func stop() async {}
    }

    private final class PlainSource: TranscriptionSource {
        let name = "Plain"
        let results = AsyncStream<CaptionResult> { _ in }
        let levelUpdates = AsyncStream<AudioLevelSnapshot> { _ in }
        func start() async throws {}
        func stop() async {}
    }

    private func liveSession(source: any TranscriptionSource) -> CaptionSession {
        let session = CaptionSession(
            selectedSourceKind: .live,
            requestedMode: .soniox,
            diagnostics: DiagnosticRecorder(capacity: 100),
            credentialStore: StubCredentials()
        )
        session.sourceFactory = { _, _ in source }
        session.useFakeCapture()
        return session
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAnySessionAudioProviderReceivesTheCaptureFrames() async {
        let source = FramesSource()
        let session = liveSession(source: source)
        XCTAssertTrue(session.startIfIdle(mode: .soniox))
        await waitUntil { source.receivedFrames || session.lastError != nil }
        XCTAssertTrue(source.receivedFrames)
        XCTAssertFalse(source.plainStartCalled)
        // The fake driver's buffer travels capture → processing stage → provider.
        await waitUntil { source.firstFrameArrived }
        XCTAssertTrue(source.firstFrameArrived)
        await session.stop()
    }

    func testAudioConsumingModeWithoutTheCapabilityFailsWithAClearError() async {
        let session = liveSession(source: PlainSource())
        XCTAssertTrue(session.startIfIdle(mode: .soniox))
        // Start failure passes through Stopped while it tears down; wait for it to settle.
        await waitUntil { session.canStartIfIdle && session.phase.isFailed }
        XCTAssertEqual(session.lastError, "Soniox can’t take audio from the app’s capture.")
        XCTAssertTrue(session.phase.isFailed)
        await session.stop()
    }
}
