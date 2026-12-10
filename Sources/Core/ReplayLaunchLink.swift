import Foundation

/// `larmindon://replay?source=<path>&…`: starts a replay of a saved recording from outside
/// the app, so a script can run a matrix of settings one replay at a time (macOS only).
///
/// Every parameter but `source` is optional and overrides that one stored setting for this
/// run only; nothing is written back to preferences. Values are the stored raw values
/// (`localvqe_small`, `256ms`, `opus`, `80000`), except `provider`, which takes the name
/// recordings and replay folders use (`apple`, `soniox`). Unknown parameters and values
/// are refused, so a typo can't quietly run a different configuration than asked.
public struct ReplayLaunchLink: Equatable, Sendable {
    public static let scheme = "larmindon"
    public static let host = "replay"

    /// The recording folder, or the .zip an iPhone shares. Always an absolute path.
    public let source: URL
    /// Chosen by the caller and echoed into the run's `replay.json`, so a script can tell
    /// its run apart from any other.
    public let requestID: String?
    public var provider: TranscriptionMode?
    public var noiseReduction: NoiseReductionMode?
    public var localVQEChunk: LocalVQEChunk?
    public var sonioxAudioEncoding: SonioxAudioEncoding?
    public var sonioxOpusBitRate: SonioxOpusBitRate?
    public var sonioxFLACSampleRate: SonioxFLACSampleRate?

    /// Why a link was refused, with whatever could be read before the problem, so the
    /// refusal can still be reported beside the recording.
    public struct Failure: Error, Equatable, Sendable {
        public let reason: String
        public let source: URL?
        public let requestID: String?
    }

    public enum Parameter: String, CaseIterable, Sendable {
        case source
        case request
        case provider
        case noise
        case chunk
        case encoding
        case opusBitRate = "opus_bit_rate"
        case flacSampleRate = "flac_sample_rate"
    }

    /// Whether `url` is a replay link at all, before any of its parameters are checked.
    public static func matches(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host()?.lowercased() == host
    }

    public init(
        source: URL,
        requestID: String? = nil,
        provider: TranscriptionMode? = nil,
        noiseReduction: NoiseReductionMode? = nil,
        localVQEChunk: LocalVQEChunk? = nil,
        sonioxAudioEncoding: SonioxAudioEncoding? = nil,
        sonioxOpusBitRate: SonioxOpusBitRate? = nil,
        sonioxFLACSampleRate: SonioxFLACSampleRate? = nil
    ) {
        self.source = source
        self.requestID = requestID
        self.provider = provider
        self.noiseReduction = noiseReduction
        self.localVQEChunk = localVQEChunk
        self.sonioxAudioEncoding = sonioxAudioEncoding
        self.sonioxOpusBitRate = sonioxOpusBitRate
        self.sonioxFLACSampleRate = sonioxFLACSampleRate
    }

    public init(url: URL) throws(Failure) {
        guard Self.matches(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Failure(reason: "not a \(Self.scheme)://\(Self.host) link", source: nil, requestID: nil)
        }
        var values: [Parameter: String] = [:]
        var problems: [String] = []
        for item in components.queryItems ?? [] {
            guard let parameter = Parameter(rawValue: item.name) else {
                problems.append("unknown parameter “\(item.name)”")
                continue
            }
            guard values[parameter] == nil else {
                problems.append("“\(item.name)” given more than once")
                continue
            }
            values[parameter] = item.value ?? ""
        }

        let requestID = values[.request].flatMap { $0.isEmpty ? nil : $0 }
        let path = values[.source] ?? ""
        let source = path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil
        if path.isEmpty {
            problems.append("“source” is required")
        } else if source == nil {
            problems.append("“source” must be an absolute path")
        }
        if let requestID, !Self.isSafeRequestID(requestID) {
            problems.append("“request” may only use letters, digits, “-” and “_”")
        }

        func value<T>(_ parameter: Parameter, _ make: (String) -> T?) -> T? {
            guard let raw = values[parameter] else { return nil }
            if let parsed = make(raw) { return parsed }
            problems.append("“\(raw)” is not a valid \(parameter.rawValue)")
            return nil
        }
        let provider = value(.provider) { raw in
            TranscriptionMode.allCases.first { $0.diagnosticProviderID == raw }
        }
        let noise = value(.noise, NoiseReductionMode.init(rawValue:))
        let chunk = value(.chunk, LocalVQEChunk.init(rawValue:))
        let encoding = value(.encoding, SonioxAudioEncoding.init(rawValue:))
        let opus = value(.opusBitRate) { Int($0).flatMap(SonioxOpusBitRate.init(rawValue:)) }
        let flac = value(.flacSampleRate) { Int($0).flatMap(SonioxFLACSampleRate.init(rawValue:)) }

        guard problems.isEmpty, let source else {
            throw Failure(reason: problems.joined(separator: "; "), source: source, requestID: requestID)
        }
        self.init(
            source: source,
            requestID: requestID,
            provider: provider,
            noiseReduction: noise,
            localVQEChunk: chunk,
            sonioxAudioEncoding: encoding,
            sonioxOpusBitRate: opus,
            sonioxFLACSampleRate: flac
        )
    }

    /// `settings` with this link's overrides applied; everything not given is unchanged.
    public func applied(to settings: SessionSettings) -> SessionSettings {
        var settings = settings
        if let provider { settings.provider = provider }
        if let noiseReduction { settings.processing.noiseReduction = noiseReduction }
        if let localVQEChunk { settings.processing.localVQEChunk = localVQEChunk }
        if let sonioxAudioEncoding { settings.soniox.audioEncoding = sonioxAudioEncoding }
        if let sonioxOpusBitRate { settings.soniox.opusBitRate = sonioxOpusBitRate }
        if let sonioxFLACSampleRate { settings.soniox.flacSampleRate = sonioxFLACSampleRate }
        return settings
    }

    /// Request IDs become part of a file name, so nothing that could leave the folder.
    static func isSafeRequestID(_ id: String) -> Bool {
        id.count <= 64
            && id.unicodeScalars.allSatisfy { scalar in
                (scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)) || scalar == "-" || scalar == "_"
            }
    }
}
