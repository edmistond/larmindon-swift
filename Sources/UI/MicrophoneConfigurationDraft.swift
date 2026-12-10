import Foundation

/// The Microphone panel's unapplied edits to position, pickup pattern, and stereo
/// orientation. Only a user edit marks it edited, which is what enables Apply and switches
/// the diagram from the active pattern to the chosen one. Only iOS shows these controls.
struct MicrophoneConfigurationDraft: Equatable {
    private(set) var configuration = MicrophoneCaptureConfiguration()
    private(set) var isEdited = false

    /// Choosing a position drops a pickup pattern that position does not offer.
    mutating func selectDataSource(_ id: String?, from dataSources: [MicrophoneDataSourceOption]) {
        configuration.dataSourceID = id
        let supportedIDs = Self.dataSource(id, in: dataSources)?.supportedPatterns.map(\.id) ?? []
        if !supportedIDs.contains(configuration.polarPatternID ?? "") {
            configuration.polarPatternID = nil
        }
        isEdited = true
    }

    mutating func selectPattern(_ id: String?) {
        configuration.polarPatternID = id
        isEdited = true
    }

    mutating func setStereoOrientation(_ orientation: MicrophoneStereoOrientation) {
        configuration.stereoOrientation = orientation
        isEdited = true
    }

    /// A different input was picked: start from a blank configuration for it. It counts as
    /// an edit so the panel offers to apply it.
    mutating func inputChanged(to inputPortID: String?) {
        configuration = MicrophoneCaptureConfiguration(inputPortID: inputPortID)
        isEdited = true
    }

    /// Discards edits and shows what the session is using, unless that belongs to another
    /// input than the current one, in which case a blank configuration for this input.
    mutating func reset(to saved: MicrophoneCaptureConfiguration, currentInputID: String?) {
        if saved.inputPortID == nil || saved.inputPortID == currentInputID {
            configuration = saved
        } else {
            configuration = MicrophoneCaptureConfiguration(inputPortID: currentInputID)
        }
        isEdited = false
    }

    func selectedDataSource(in dataSources: [MicrophoneDataSourceOption]) -> MicrophoneDataSourceOption? {
        Self.dataSource(configuration.dataSourceID, in: dataSources)
    }

    func selectedPattern(in dataSources: [MicrophoneDataSourceOption]) -> MicrophonePolarPatternOption? {
        selectedDataSource(in: dataSources)?.supportedPatterns.first { $0.id == configuration.polarPatternID }
    }

    private static func dataSource(
        _ id: String?,
        in dataSources: [MicrophoneDataSourceOption]
    ) -> MicrophoneDataSourceOption? {
        dataSources.first { $0.id == id }
    }
}
