import Foundation

/// Where a captioning session is in its lifecycle, as the Microphone panel's Speech row and
/// the status label read it. `title` keeps the exact wording the old string state used.
public enum SessionPhase: Equatable, Sendable {
    case idle
    case starting(sourceName: String)
    case running(sourceName: String)
    /// A cloud provider lost its connection and is reconnecting on its own.
    case reconnecting
    /// iOS audio interruption, such as a phone call.
    case interrupted
    case stopped
    /// Start failed, or the provider or capture failed. A notice says why.
    case failed
    /// macOS: the selected input was unplugged and captions stopped.
    case inputDisconnected

    public var title: String {
        switch self {
        case .idle: return "Idle"
        case .starting(let sourceName): return "Starting \(sourceName)"
        case .running(let sourceName): return "Running \(sourceName)"
        case .reconnecting: return "Reconnecting"
        case .interrupted: return "Interrupted"
        case .stopped: return "Stopped"
        case .failed: return "Error"
        case .inputDisconnected: return "Input disconnected"
        }
    }

    public var isFailed: Bool { self == .failed }
}

/// The message shown in the banner above the captions, and what raised it.
///
/// Each notice is cleared by the event that answers it: a restored connection clears only
/// a reconnecting notice, and arriving audio clears only a silent-capture notice. Neither
/// can clear an unrelated error, whatever its text.
public struct SessionNotice: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// Start, provider, or capture failure. Cleared only by the next Start.
        case error
        /// No audio arrived after Start. Cleared when audio arrives.
        case silentCapture
        /// A cloud provider is reconnecting. Cleared when the connection is restored.
        case reconnecting
        /// iOS interruption recovery gave up.
        case interruption
        /// macOS: the selected input disappeared.
        case inputDisconnected
    }

    public let source: Source
    public let message: String

    public init(_ source: Source, _ message: String) {
        self.source = source
        self.message = message
    }
}
