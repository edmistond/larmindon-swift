import XCTest
@testable import LarmindonKit

final class CredentialReadinessTests: XCTestCase {
    private struct Store: ProviderCredentialStore {
        enum Behavior { case value(String?), failure(OSStatus) }
        let behavior: Behavior

        func hasCredential(for provider: TranscriptionMode) -> Bool { false }
        func credential(for provider: TranscriptionMode) throws -> String? {
            switch behavior {
            case .value(let value): return value
            case .failure(let status): throw ProviderCredentialError.keychain(status)
            }
        }
        func saveCredential(_ credential: String, for provider: TranscriptionMode) throws {}
        func removeCredential(for provider: TranscriptionMode) throws {}
    }

    func testProviderWithoutCredentialIsAlwaysReady() {
        let store = Store(behavior: .failure(errSecInteractionNotAllowed))
        XCTAssertEqual(store.readiness(for: .appleSpeech), .notRequired)
        XCTAssertTrue(store.readiness(for: .appleSpeech).canStart)
    }

    func testStoredMissingAndEmptyKeys() {
        XCTAssertEqual(Store(behavior: .value("key")).readiness(for: .soniox), .stored)
        XCTAssertEqual(Store(behavior: .value(nil)).readiness(for: .soniox), .missing)
        XCTAssertEqual(Store(behavior: .value("")).readiness(for: .soniox), .missing)
        XCTAssertFalse(CredentialReadiness.missing.canStart)
    }

    /// A locked or failing Keychain must not look like a key that was never saved.
    func testKeychainFailureIsDistinctFromMissing() {
        let readiness = Store(behavior: .failure(errSecInteractionNotAllowed)).readiness(for: .soniox)
        guard case .unreadable(let message) = readiness else {
            return XCTFail("expected unreadable, got \(readiness)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(readiness.canStart)
    }

    @MainActor
    func testSessionAnswersFromItsInjectedStore() {
        let session = CaptionSession(
            selectedSourceKind: .fake,
            diagnostics: DiagnosticRecorder(capacity: 10),
            credentialStore: Store(behavior: .value("key"))
        )
        XCTAssertEqual(session.credentialReadiness(for: .soniox), .stored)
        XCTAssertEqual(session.credentialReadiness(for: .appleSpeech), .notRequired)
    }
}
