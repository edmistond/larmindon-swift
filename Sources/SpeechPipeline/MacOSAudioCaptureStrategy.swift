import AVFAudio
import Foundation

#if os(macOS)
import AudioToolbox

enum MacOSAudioCaptureStrategy: Equatable {
    case audioEngine
    case coreAudioDevice

    static func forTransportType(_ transportType: UInt32) -> Self {
        switch transportType {
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual:
            .coreAudioDevice
        default:
            .audioEngine
        }
    }

    static func forDevice(_ deviceID: AudioDeviceID) -> Self {
        // AVAudioEngine only captures reliably from the system default input on macOS.
        // Setting kAudioOutputUnitProperty_CurrentDevice returns noErr but leaves the
        // input node on the previous device's format, so the tap installs at the wrong
        // rate and engine start fails with kAudioUnitErr_FormatNotSupported. Read any
        // other device directly instead.
        if let defaultInputDeviceID = macOSDefaultInputDeviceID(),
            deviceID != defaultInputDeviceID
        {
            return .coreAudioDevice
        }

        var transportType = UInt32(0)
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &transportType
        )
        guard status == noErr else {
            return .audioEngine
        }
        return forTransportType(transportType)
    }
}

#endif
