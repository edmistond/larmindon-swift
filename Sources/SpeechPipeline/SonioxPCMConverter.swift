import AVFAudio
import Foundation

final class SonioxPCMConverter: @unchecked Sendable {
    private let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    /// Frames `encode` has returned since `startStream`, for `emittedDuration`.
    private var framesEmitted = 0

    /// 16 kHz is what raw PCM is configured as; encoders that resample through this may
    /// ask for another rate.
    init(sampleRate: Double = 16_000) {
        outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let output = convertToBuffer(buffer),
            let samples = output.int16ChannelData?[0]
        else {
            return nil
        }
        return Data(
            bytes: samples,
            count: Int(output.frameLength) * MemoryLayout<Int16>.size
        )
    }

    /// Resamples to 16-bit mono at the output rate without serializing, for encoders that
    /// consume PCM.
    func convertToBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }

        if inputFormat?.isEqual(buffer.format) != true {
            converter = AVAudioConverter(
                from: buffer.format,
                to: outputFormat
            )
            converter?.primeMethod = .none
            inputFormat = buffer.format
        }
        guard let converter else { return nil }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(
            max(1, ceil(Double(buffer.frameLength) * ratio) + 16)
        )
        guard
            let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: capacity
            )
        else {
            return nil
        }

        let inputProvider = AudioConverterInputProvider(
            buffer: buffer
        )
        var conversionError: NSError?
        let status = converter.convert(
            to: output,
            error: &conversionError
        ) { _, inputStatus in
            inputProvider.nextBuffer(inputStatus: inputStatus)
        }
        guard status != .error, output.frameLength > 0 else {
            return nil
        }
        return output
    }
}

extension SonioxPCMConverter: SonioxWireEncoder {
    var audioFormat: SonioxAudioFormat { .pcmS16LittleEndian }
    var encoding: SonioxAudioEncoding { .pcm }
    var diagnosticFields: [String: String] {
        [
            "audio_format": audioFormat.rawValue,
            "sample_rate": String(Int(outputFormat.sampleRate)),
            "channels": "1",
        ]
    }

    func startStream() -> Data {
        lock.lock()
        framesEmitted = 0
        lock.unlock()
        return Data()
    }

    func encode(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let data = convert(buffer) else { return nil }
        lock.lock()
        framesEmitted += data.count / MemoryLayout<Int16>.size
        lock.unlock()
        return data
    }

    /// The resampler releases output as input arrives (its filter delay of about 1 ms shifts
    /// the samples rather than withholding them), so this tracks what was fed.
    var emittedDuration: Duration {
        lock.lock()
        defer { lock.unlock() }
        return .seconds(Double(framesEmitted) / outputFormat.sampleRate)
    }
}
