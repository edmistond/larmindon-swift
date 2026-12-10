import Foundation

/// Per-input microphone settings (data source, polar pattern, orientation), saved so each
/// input comes back the way the user last left it. Only iOS offers these controls, so only
/// iOS reads or writes them; the type itself is portable so it can be tested anywhere.
struct MicrophoneConfigurationStore {
    private static let storageKey = "microphoneCaptureConfigurations"

    var defaults: UserDefaults = .standard

    /// What to capture with on `inputPortID`: the saved configuration when there is one for
    /// that input, otherwise a fresh one. A saved entry naming a different input never
    /// leaks onto this one.
    func configuration(forInput inputPortID: String) -> MicrophoneCaptureConfiguration {
        Self.resolved(inputPortID: inputPortID, stored: storedConfigurations()[inputPortID])
    }

    /// Saves `configuration` under its own input. One without an input is not saved.
    func save(_ configuration: MicrophoneCaptureConfiguration) {
        guard let inputPortID = configuration.inputPortID else { return }
        var configurations = storedConfigurations()
        configurations[inputPortID] = configuration
        if let data = try? JSONEncoder().encode(configurations) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    static func resolved(
        inputPortID: String,
        stored: MicrophoneCaptureConfiguration?
    ) -> MicrophoneCaptureConfiguration {
        guard let stored, stored.inputPortID == inputPortID else {
            return MicrophoneCaptureConfiguration(inputPortID: inputPortID)
        }
        return stored
    }

    private func storedConfigurations() -> [String: MicrophoneCaptureConfiguration] {
        guard let data = defaults.data(forKey: Self.storageKey),
            let configurations = try? JSONDecoder().decode(
                [String: MicrophoneCaptureConfiguration].self,
                from: data
            )
        else {
            return [:]
        }
        return configurations
    }
}
