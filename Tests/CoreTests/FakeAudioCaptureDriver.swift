import AVFAudio
@testable import LarmindonKit

/// Stands in for the microphone in session tests. A real `AudioCaptureSession` asks for
/// microphone permission, and the iOS test host has no usage description, so reaching it
/// crashes the host. Delivers one short silent buffer on start.
@MainActor
final class FakeAudioCaptureDriver: AudioCaptureDriving {
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AudioCaptureStartInfo {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        onBuffer(buffer)
        return AudioCaptureStartInfo(voiceProcessingEnabled: false, fields: [:])
    }

    func stop() {}
}

extension CaptionSession {
    /// Routes shared capture to `FakeAudioCaptureDriver`.
    func useFakeCapture() {
        captureFactory = { _ in AudioCaptureSession(driver: FakeAudioCaptureDriver()) }
    }
}
