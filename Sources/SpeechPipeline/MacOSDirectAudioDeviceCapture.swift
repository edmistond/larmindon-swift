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

final class MacOSDirectAudioDeviceCapture: @unchecked Sendable {
    private let deviceID: AudioDeviceID
    private let captureFormat: AVAudioFormat
    private let sink: AudioTapSink
    private let ioQueue = DispatchQueue(
        label: "com.davidedmiston.larmindon.core-audio-input",
        qos: .userInteractive
    )

    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    init(
        deviceID: AudioDeviceID,
        captureFormat: AVAudioFormat,
        sink: AudioTapSink
    ) throws {
        try Self.validateInputStreamFormats(deviceID: deviceID)
        self.deviceID = deviceID
        self.captureFormat = captureFormat
        self.sink = sink
    }

    deinit {
        stop()
    }

    static func captureFormat(deviceID: AudioDeviceID) throws -> AVAudioFormat {
        try validateInputStreamFormats(deviceID: deviceID)
        let sampleRate = try macOSInputDeviceNominalSampleRate(deviceID: deviceID)
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            )
        else {
            throw TranscriptionSourceError.unavailable(
                "Could not build direct Core Audio format for macOS audio device \(deviceID)"
            )
        }
        return format
    }

    func start() throws {
        guard ioProcID == nil else {
            return
        }

        var newProcID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(
            &newProcID,
            deviceID,
            ioQueue
        ) { [captureFormat, sink] _, inputData, _, _, _ in
            guard
                let buffer = Self.makeMonoBuffer(
                    from: inputData,
                    format: captureFormat
                )
            else {
                return
            }
            sink.handle(buffer: buffer)
        }

        guard createStatus == noErr, let newProcID else {
            throw TranscriptionSourceError.unavailable(
                "Could not create direct Core Audio capture for macOS audio device \(deviceID): \(createStatus)"
            )
        }
        ioProcID = newProcID

        let startStatus = AudioDeviceStart(deviceID, newProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, newProcID)
            ioProcID = nil
            throw TranscriptionSourceError.unavailable(
                "Could not start direct Core Audio capture for macOS audio device \(deviceID): \(startStatus)"
            )
        }
        isRunning = true
    }

    func stop() {
        guard let ioProcID else {
            return
        }
        if isRunning {
            AudioDeviceStop(deviceID, ioProcID)
            isRunning = false
        }
        AudioDeviceDestroyIOProcID(deviceID, ioProcID)
        self.ioProcID = nil
    }

    private static func validateInputStreamFormats(deviceID: AudioDeviceID) throws {
        let streamIDs = try inputStreamIDs(deviceID: deviceID)
        guard !streamIDs.isEmpty else {
            throw TranscriptionSourceError.unavailable(
                "The selected macOS audio device \(deviceID) has no input streams"
            )
        }

        for streamID in streamIDs {
            var format = AudioStreamBasicDescription()
            var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyVirtualFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectGetPropertyData(
                streamID,
                &address,
                0,
                nil,
                &dataSize,
                &format
            )
            guard status == noErr else {
                throw TranscriptionSourceError.unavailable(
                    "Could not read the Core Audio stream format for macOS audio device \(deviceID): \(status)"
                )
            }

            let requiredFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            guard format.mFormatID == kAudioFormatLinearPCM,
                format.mBitsPerChannel == 32,
                format.mFormatFlags & requiredFlags == requiredFlags
            else {
                throw TranscriptionSourceError.unavailable(
                    "Direct Core Audio capture requires 32-bit float PCM input for macOS audio device \(deviceID)"
                )
            }
        }
    }

    private static func inputStreamIDs(deviceID: AudioDeviceID) throws -> [AudioStreamID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            deviceID,
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            throw TranscriptionSourceError.unavailable(
                "Could not read input streams for macOS audio device \(deviceID): \(sizeStatus)"
            )
        }

        let streamCount = Int(dataSize) / MemoryLayout<AudioStreamID>.size
        guard streamCount > 0 else {
            return []
        }

        var streamIDs = [AudioStreamID](repeating: 0, count: streamCount)
        let dataStatus = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &streamIDs
        )
        guard dataStatus == noErr else {
            throw TranscriptionSourceError.unavailable(
                "Could not read input streams for macOS audio device \(deviceID): \(dataStatus)"
            )
        }
        return streamIDs
    }

    private static func makeMonoBuffer(
        from inputData: UnsafePointer<AudioBufferList>,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: inputData)
        )
        let sources = buffers.compactMap { buffer -> MacOSFloatInputStream? in
            guard let data = buffer.mData, buffer.mNumberChannels > 0 else {
                return nil
            }
            let channelCount = Int(buffer.mNumberChannels)
            let bytesPerFrame = MemoryLayout<Float>.size * channelCount
            let frameCount = Int(buffer.mDataByteSize) / bytesPerFrame
            guard frameCount > 0 else {
                return nil
            }
            return MacOSFloatInputStream(
                samples: data.assumingMemoryBound(to: Float.self),
                channelCount: channelCount,
                frameCount: frameCount
            )
        }
        guard let frameCount = sources.map(\.frameCount).min(),
            frameCount > 0,
            frameCount <= Int(UInt32.max),
            let outputBuffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            ),
            let output = outputBuffer.floatChannelData?[0]
        else {
            return nil
        }

        outputBuffer.frameLength = AVAudioFrameCount(frameCount)
        for frame in 0..<frameCount {
            var mixedSample = Float(0)
            for source in sources {
                var streamSample = Float(0)
                let frameOffset = frame * source.channelCount
                for channel in 0..<source.channelCount {
                    streamSample += source.samples[frameOffset + channel]
                }
                mixedSample += streamSample / Float(source.channelCount)
            }
            output[frame] = min(1, max(-1, mixedSample))
        }
        return outputBuffer
    }
}

struct MacOSFloatInputStream {
    let samples: UnsafePointer<Float>
    let channelCount: Int
    let frameCount: Int
}

func macOSInputDeviceCaptureFormat(deviceID: AudioDeviceID) throws -> AVAudioFormat {
    let sampleRate = try macOSInputDeviceNominalSampleRate(deviceID: deviceID)
    let channelCount = try macOSInputDeviceInputChannelCount(deviceID: deviceID)

    guard
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        )
    else {
        throw TranscriptionSourceError.unavailable(
            "Could not build input format for macOS audio device \(deviceID): \(channelCount) ch at \(sampleRate) Hz"
        )
    }

    return format
}

func macOSInputDeviceNominalSampleRate(deviceID: AudioDeviceID) throws -> Double {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var sampleRate = Float64(0)
    var dataSize = UInt32(MemoryLayout<Float64>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &sampleRate)

    guard status == noErr, sampleRate > 0 else {
        throw TranscriptionSourceError.unavailable(
            "Could not read nominal sample rate for macOS audio device \(deviceID): \(status)"
        )
    }

    return Double(sampleRate)
}

func macOSInputDeviceInputChannelCount(deviceID: AudioDeviceID) throws -> AVAudioChannelCount {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)

    guard sizeStatus == noErr, dataSize > 0 else {
        throw TranscriptionSourceError.unavailable(
            "Could not read input channel layout for macOS audio device \(deviceID): \(sizeStatus)"
        )
    }

    guard let rawBufferList = malloc(Int(dataSize)) else {
        throw TranscriptionSourceError.unavailable(
            "Could not allocate input channel layout buffer for macOS audio device \(deviceID)"
        )
    }
    defer {
        free(rawBufferList)
    }

    let audioBufferList = rawBufferList.bindMemory(to: AudioBufferList.self, capacity: 1)
    let dataStatus = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, audioBufferList)
    guard dataStatus == noErr else {
        throw TranscriptionSourceError.unavailable(
            "Could not read input channel layout for macOS audio device \(deviceID): \(dataStatus)"
        )
    }

    let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
    let channelCount = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }

    guard channelCount > 0, channelCount <= Int(UInt32.max) else {
        throw TranscriptionSourceError.unavailable(
            "Invalid input channel count for macOS audio device \(deviceID): \(channelCount)"
        )
    }

    return AVAudioChannelCount(channelCount)
}
#endif
