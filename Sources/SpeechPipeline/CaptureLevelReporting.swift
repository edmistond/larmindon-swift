import Foundation

/// Turns capture levels and provider results into meter snapshots.
///
/// Capture measures the input level the same way for every provider. What the meter's
/// colour means is the provider's choice (`TranscriptionMode.levelMeter`): Apple
/// SpeechAnalyzer shows recent recognized speech, Soniox shows that the service is
/// returning words. `reportLevel` runs on the real-time audio thread and
/// `reportProviderActivity` on the main actor, so conformers lock their own state.
protocol CaptureLevelReporting: AnyObject, Sendable {
    /// Returns a snapshot to publish, or nil when this callback isn't worth a main-actor
    /// wakeup.
    func reportLevel(_ rawLevel: Double, observedCallbackFrameLength: Int) -> AudioLevelSnapshot?
    /// Called when the provider returns words. Returns a snapshot to publish now, if any.
    func reportProviderActivity() -> AudioLevelSnapshot?
}

extension LevelMeterMeaning {
    func makeReporter() -> any CaptureLevelReporting {
        switch self {
        case .speechActivity: return LiveAudioState()
        case .providerActivity: return ServerAudioLevelReporter()
        }
    }
}

extension ServerAudioLevelReporter: CaptureLevelReporting {
    func reportLevel(_ rawLevel: Double, observedCallbackFrameLength: Int) -> AudioLevelSnapshot? {
        update(rawLevel: rawLevel, observedCallbackFrameLength: observedCallbackFrameLength)
    }

    /// The hot state shows with the next throttled level update.
    func reportProviderActivity() -> AudioLevelSnapshot? {
        noteProviderActivity()
        return nil
    }
}

extension LiveAudioState: CaptureLevelReporting {
    func reportLevel(_ rawLevel: Double, observedCallbackFrameLength: Int) -> AudioLevelSnapshot? {
        updateRawLevel(rawLevel, observedCallbackFrameLength: observedCallbackFrameLength)
    }

    /// A recognized result is a speech-state change, so it publishes at once.
    func reportProviderActivity() -> AudioLevelSnapshot? {
        updateSpeechActivity()
    }
}
