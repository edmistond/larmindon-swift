import Foundation
import Security

public protocol ProviderCredentialStore: Sendable {
    func hasCredential(for provider: TranscriptionMode) -> Bool
    func credential(for provider: TranscriptionMode) throws -> String?
    func saveCredential(_ credential: String, for provider: TranscriptionMode) throws
    func removeCredential(for provider: TranscriptionMode) throws
}

/// Whether a provider's credential lets it start, keeping a Keychain failure distinct from
/// a key that was never saved: the first needs a different fix than the second.
public enum CredentialReadiness: Equatable, Sendable {
    /// The provider needs no credential.
    case notRequired
    case stored
    case missing
    /// The Keychain refused the read. Carries its message.
    case unreadable(String)

    public var canStart: Bool {
        switch self {
        case .notRequired, .stored: return true
        case .missing, .unreadable: return false
        }
    }
}

extension ProviderCredentialStore {
    public func readiness(for provider: TranscriptionMode) -> CredentialReadiness {
        guard provider.requiresCredential else { return .notRequired }
        do {
            guard let credential = try credential(for: provider), !credential.isEmpty else {
                return .missing
            }
            return .stored
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}

extension Notification.Name {
    /// Posted after a provider credential is saved or removed, so views that cache whether
    /// one exists can refresh instead of querying the Keychain on every redraw.
    public static let providerCredentialsDidChange = Notification.Name(
        "LarmindonProviderCredentialsDidChange"
    )
}

public struct KeychainProviderCredentialStore: ProviderCredentialStore {
    private let service = "com.davidedmiston.larmindon.provider-credentials"

    public init() {}

    public func hasCredential(for provider: TranscriptionMode) -> Bool {
        (try? credential(for: provider))?.isEmpty == false
    }

    public func credential(for provider: TranscriptionMode) throws -> String? {
        guard var query = baseQuery(for: provider) else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess,
            let data = result as? Data,
            let credential = String(data: data, encoding: .utf8)
        else {
            throw ProviderCredentialError.keychain(status)
        }
        return credential
    }

    public func saveCredential(
        _ credential: String,
        for provider: TranscriptionMode
    ) throws {
        let cleaned = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            throw ProviderCredentialError.emptyCredential
        }
        let data = Data(cleaned.utf8)
        guard let query = baseQuery(for: provider) else {
            throw ProviderCredentialError.notRequired
        }
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            postChange(for: provider)
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw ProviderCredentialError.keychain(updateStatus)
        }

        var insertion = query
        insertion[kSecValueData as String] = data
        insertion[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(insertion as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw ProviderCredentialError.keychain(addStatus)
        }
        postChange(for: provider)
    }

    public func removeCredential(for provider: TranscriptionMode) throws {
        guard let query = baseQuery(for: provider) else { return }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProviderCredentialError.keychain(status)
        }
        postChange(for: provider)
    }

    private func postChange(for provider: TranscriptionMode) {
        NotificationCenter.default.post(
            name: .providerCredentialsDidChange,
            object: nil,
            userInfo: ["provider": provider.rawValue]
        )
    }

    /// Nil for a provider that needs no credential.
    private func baseQuery(for provider: TranscriptionMode) -> [String: Any]? {
        guard let account = provider.credentialAccount else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

public enum ProviderCredentialError: LocalizedError, Equatable {
    case emptyCredential
    case notRequired
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .emptyCredential:
            return "Enter an API key before saving."
        case .notRequired:
            return "This provider does not use an API key."
        case .keychain(let status):
            let message = SecCopyErrorMessageString(status, nil) as String?
            return message ?? "Keychain operation failed with status \(status)."
        }
    }
}
