import XCTest

@testable import LarmindonKit

@MainActor
final class TranscriptionSourceFactoryTests: XCTestCase {
    private struct StubCredentials: ProviderCredentialStore {
        var key: String?
        func hasCredential(for provider: TranscriptionMode) -> Bool { key != nil }
        func credential(for provider: TranscriptionMode) throws -> String? { key }
        func saveCredential(_ credential: String, for provider: TranscriptionMode) throws {}
        func removeCredential(for provider: TranscriptionMode) throws {}
    }

    private func factory(key: String?) -> TranscriptionSourceFactory {
        TranscriptionSourceFactory(
            credentialStore: StubCredentials(key: key),
            diagnostics: DiagnosticRecorder(capacity: 10)
        )
    }

    func testFakeKindIgnoresProviderAndCredentials() throws {
        let source = try factory(key: nil).makeSource(
            kind: .fake,
            mode: .soniox,
            settings: SessionSettings(provider: .soniox),
            inputDeviceID: nil
        )
        XCTAssertTrue(source is FakeTranscriptionSource)
    }

    func testSonioxWithoutAKeyIsUnavailable() {
        for key in [nil, ""] as [String?] {
            XCTAssertThrowsError(
                try factory(key: key).makeSource(
                    kind: .live,
                    mode: .soniox,
                    settings: SessionSettings(provider: .soniox),
                    inputDeviceID: nil
                )
            ) { error in
                guard case TranscriptionSourceError.unavailable = error else {
                    return XCTFail("Expected unavailable, got \(error)")
                }
            }
        }
    }

    func testSonioxWithAKeyBuildsTheSonioxSource() throws {
        let source = try factory(key: "test-key").makeSource(
            kind: .live,
            mode: .soniox,
            settings: SessionSettings(provider: .soniox),
            inputDeviceID: nil
        )
        XCTAssertTrue(source is SonioxTranscriptionSource)
    }

    func testProviderDiagnosticFieldsDescribeOnlyThatProvidersSettings() {
        var settings = SessionSettings()
        settings.appleSpeech.vadSensitivity = .high
        settings.captions.profanityFilterEnabled = true

        let apple = settings.providerDiagnosticFields(for: .appleSpeech)
        XCTAssertEqual(apple["vad_sensitivity"], VADSensitivity.high.rawValue)
        XCTAssertEqual(apple["profanity_filter"], "true")
        XCTAssertNil(apple["audio_encoding"])

        let soniox = settings.providerDiagnosticFields(for: .soniox)
        XCTAssertEqual(soniox["audio_encoding"], settings.soniox.audioEncoding.rawValue)
        XCTAssertNil(soniox["vad_sensitivity"])
    }
}
