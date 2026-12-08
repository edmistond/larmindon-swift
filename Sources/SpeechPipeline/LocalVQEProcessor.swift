import AVFAudio
@preconcurrency import CoreML
import Foundation

/// LocalVQE (github.com/localai-org/LocalVQE, Apache-2.0): a small neural model for noise
/// suppression and dereverberation, and for echo cancellation when given what the device
/// played. Run here with a silent reference, since the app plays nothing while captioning,
/// so it only suppresses noise and reverb (plan 04E).
///
/// The bundled exports are FluidAudio's Core ML conversions (v1.3 with 4.8M parameters,
/// v1.2 with 1.3M; 16 ms or 256 ms per call), fetched by `scripts/fetch-localvqe-model.sh`.
/// Both chunk sizes produce the same audio; the longer one makes 16 times fewer calls. Every recurrent
/// state is an explicit `in_*` input with a matching `out_*` output; each call's outputs
/// become the next call's inputs. Mirrors FluidAudio's `LocalVqeStream`, synchronously,
/// because the processing stage already runs off the audio callback and the main actor.
///
/// Output is 16 kHz mono float, whatever the capture format: every provider accepts it,
/// and the converter in front handles format changes mid-session.
final class LocalVQEProcessor: AudioFrameProcessor {
    static let stageID = "localvqe"
    static let sampleRate = 16_000.0
    /// The model's step: 16 ms at 16 kHz. A call takes one or more.
    static let hopSize = 256

    /// Names the checkpoint and chunk, such as `localvqe-v1.3-16ms`, so a run's profile
    /// says which was used.
    let id: String
    let samplesPerCall: Int

    private let model: MLModel
    private let converter: DynamicAudioBufferConverter
    private let outputFormat: AVAudioFormat
    private let micInput: MLMultiArray
    private let referenceInput: MLMultiArray
    private let stateNames: [String]
    private let stateShapes: [String: [NSNumber]]
    private var states: [String: MLMultiArray]
    private let predictionOptions = MLPredictionOptions()

    private var pending: [Float] = []
    /// The first hop out covers time before the first input and is dropped, so output
    /// sample `i` lines up with input sample `i`, 16 ms later.
    private var leadingSamplesToDrop = LocalVQEProcessor.hopSize
    private var calls = 0
    private var failedCalls = 0
    private var lastFailure: String?

    init(model: LocalVQEModel) throws {
        self.model = model.model
        id = model.configuration.stageID
        samplesPerCall = model.configuration.chunk.samplesPerCall
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Self.sampleRate,
                channels: 1,
                interleaved: false
            )
        else {
            throw LocalVQEModelError.invalidModel("cannot make a 16 kHz mono format")
        }
        outputFormat = format
        converter = DynamicAudioBufferConverter(outputFormat: format)

        let description = model.model.modelDescription
        guard
            let micShape = description.inputDescriptionsByName["mic"]?.multiArrayConstraint?.shape,
            let referenceShape = description.inputDescriptionsByName["ref"]?.multiArrayConstraint?.shape,
            description.outputDescriptionsByName["enhanced"] != nil
        else {
            throw LocalVQEModelError.invalidModel("missing mic, ref, or enhanced")
        }
        guard micShape.map(\.intValue).reduce(1, *) == samplesPerCall, referenceShape == micShape else {
            throw LocalVQEModelError.invalidModel("expected \(samplesPerCall) samples per call")
        }
        micInput = try MLMultiArray(shape: micShape, dataType: .float32)
        referenceInput = try MLMultiArray(shape: referenceShape, dataType: .float32)
        Self.zero(referenceInput)

        var names: [String] = []
        var shapes: [String: [NSNumber]] = [:]
        for (inputName, input) in description.inputDescriptionsByName where inputName.hasPrefix("in_") {
            guard let shape = input.multiArrayConstraint?.shape else { continue }
            let name = String(inputName.dropFirst("in_".count))
            guard description.outputDescriptionsByName["out_" + name] != nil else {
                throw LocalVQEModelError.invalidModel("state \(name) has no output")
            }
            names.append(name)
            shapes[name] = shape
        }
        guard !names.isEmpty else {
            throw LocalVQEModelError.invalidModel("no recurrent state tensors")
        }
        stateNames = names.sorted()
        stateShapes = shapes
        states = try Self.zeroStates(names: stateNames, shapes: shapes)
    }

    var diagnosticFields: [String: String] {
        var fields = [
            "localvqe_calls": String(calls),
            "localvqe_failed_calls": String(failedCalls),
            "localvqe_samples_per_call": String(samplesPerCall),
        ]
        if let lastFailure {
            fields["localvqe_last_failure"] = lastFailure
        }
        return fields
    }

    /// Returns every enhanced sample completed by this buffer, or nil while a call's worth
    /// of audio is still filling.
    func process(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converted = converter.convert(buffer), let channel = converted.floatChannelData?[0] else {
            return nil
        }
        pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))

        var output: [Float] = []
        var offset = 0
        while pending.count - offset >= samplesPerCall {
            output.append(contentsOf: enhance(pending[offset..<offset + samplesPerCall]))
            offset += samplesPerCall
        }
        if offset > 0 {
            pending.removeFirst(offset)
        }
        if leadingSamplesToDrop > 0 {
            let dropped = min(leadingSamplesToDrop, output.count)
            output.removeFirst(dropped)
            leadingSamplesToDrop -= dropped
        }
        return makeBuffer(output)
    }

    /// One model call. On failure the chunk passes through unprocessed and the recurrent
    /// state restarts, so captions continue and the failure is counted, not fatal.
    private func enhance(_ chunk: ArraySlice<Float>) -> [Float] {
        calls += 1
        micInput.withUnsafeMutableBufferPointer(ofType: Float.self) { pointer, _ in
            _ = pointer.initialize(from: chunk)
        }
        var features: [String: Any] = ["mic": micInput, "ref": referenceInput]
        for name in stateNames {
            features["in_" + name] = states[name]
        }
        do {
            let output = try model.prediction(
                from: MLDictionaryFeatureProvider(dictionary: features),
                options: predictionOptions
            )
            for name in stateNames {
                guard let next = output.featureValue(for: "out_" + name)?.multiArrayValue else {
                    throw LocalVQEModelError.invalidModel("missing out_\(name)")
                }
                states[name] = next
            }
            guard let enhanced = output.featureValue(for: "enhanced")?.multiArrayValue else {
                throw LocalVQEModelError.invalidModel("missing enhanced")
            }
            return Self.floats(enhanced, count: samplesPerCall)
        } catch {
            failedCalls += 1
            lastFailure = error.localizedDescription
            if let fresh = try? Self.zeroStates(names: stateNames, shapes: stateShapes) {
                states = fresh
            }
            return Array(chunk)
        }
    }

    private func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else {
            return nil
        }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: samples.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    private static func floats(_ array: MLMultiArray, count: Int) -> [Float] {
        var result = [Float](repeating: 0, count: count)
        if array.dataType == .float32 {
            array.withUnsafeBufferPointer(ofType: Float.self) { source in
                for index in 0..<min(count, source.count) { result[index] = source[index] }
            }
        } else {
            for index in 0..<min(count, array.count) { result[index] = array[index].floatValue }
        }
        return result
    }

    private static func zeroStates(names: [String], shapes: [String: [NSNumber]]) throws -> [String: MLMultiArray] {
        var fresh: [String: MLMultiArray] = [:]
        for name in names {
            guard let shape = shapes[name] else { continue }
            let array = try MLMultiArray(shape: shape, dataType: .float32)
            zero(array)
            fresh[name] = array
        }
        return fresh
    }

    private static func zero(_ array: MLMultiArray) {
        _ = array.withUnsafeMutableBytes { pointer, _ in
            pointer.initializeMemory(as: UInt8.self, repeating: 0)
        }
    }
}

enum LocalVQEModelError: LocalizedError {
    case missingResource
    case invalidModel(String)

    var errorDescription: String? {
        switch self {
        case .missingResource:
            return "The LocalVQE model is not in the app bundle."
        case .invalidModel(let detail):
            return "The LocalVQE model is not the expected export: \(detail)."
        }
    }
}

/// Which LocalVQE export to run: checkpoint and chunk size.
struct LocalVQEConfiguration: Hashable, Sendable {
    enum Checkpoint: String, Sendable {
        case v13 = "v1.3"
        case v12 = "v1.2"

        var fileStem: String {
            switch self {
            case .v13:
                return "localvqe-v1.3-4.8M"
            case .v12:
                return "localvqe-v1.2-1.3M"
            }
        }
    }

    var checkpoint: Checkpoint
    var chunk: LocalVQEChunk

    /// The configuration a session's settings ask for, or nil when noise reduction is off.
    init?(_ settings: ProcessingSettings) {
        switch settings.noiseReduction {
        case .off:
            return nil
        case .localVQE:
            checkpoint = .v13
        case .localVQESmall:
            checkpoint = .v12
        }
        chunk = settings.localVQEChunk
    }

    init(checkpoint: Checkpoint, chunk: LocalVQEChunk) {
        self.checkpoint = checkpoint
        self.chunk = chunk
    }

    var resourceName: String { "\(checkpoint.fileStem)-\(chunk.rawValue)" }
    var stageID: String { "\(LocalVQEProcessor.stageID)-\(checkpoint.rawValue)-\(chunk.rawValue)" }
}

/// A loaded LocalVQE model, shared by every session in the process that asks for the same
/// export. Predictions run from one processing stage at a time.
final class LocalVQEModel: @unchecked Sendable {
    let model: MLModel
    let configuration: LocalVQEConfiguration

    private init(model: MLModel, configuration: LocalVQEConfiguration) {
        self.model = model
        self.configuration = configuration
    }

    /// Loads each export once per process, off the main actor. Fp32 weights on the CPU:
    /// the graph is too small for the Neural Engine to pay off (FluidAudio's measurements).
    static func shared(_ configuration: LocalVQEConfiguration) async throws -> LocalVQEModel {
        try await Loader.shared.model(configuration)
    }

    static func bundledURL(_ configuration: LocalVQEConfiguration) -> URL? {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: LocalVQEModel.self)
        #endif
        return bundle.url(
            forResource: configuration.resourceName,
            withExtension: "mlmodelc",
            subdirectory: "Models/LocalVQE"
        )
    }

    private actor Loader {
        static let shared = Loader()
        private var loaded: [LocalVQEConfiguration: LocalVQEModel] = [:]

        func model(_ configuration: LocalVQEConfiguration) throws -> LocalVQEModel {
            if let model = loaded[configuration] { return model }
            guard let url = LocalVQEModel.bundledURL(configuration) else {
                throw LocalVQEModelError.missingResource
            }
            let modelConfiguration = MLModelConfiguration()
            modelConfiguration.computeUnits = .cpuOnly
            let model = LocalVQEModel(
                model: try MLModel(contentsOf: url, configuration: modelConfiguration),
                configuration: configuration
            )
            // Checks the export's inputs and outputs once, so a session never starts with a
            // model its processor would reject.
            _ = try LocalVQEProcessor(model: model)
            loaded[configuration] = model
            return model
        }
    }
}
