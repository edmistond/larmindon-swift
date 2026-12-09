import Foundation

public actor SonioxRealtimeClient {
    public static let endpoint = URL(
        string: "wss://stt-rt.soniox.com/transcribe-websocket"
    )!

    public enum State: String, Equatable, Sendable {
        case idle
        case connecting
        case streaming
        /// The connection dropped and the stream is waiting to be rejoined.
        case interrupted
        case finishing
        case finished
        case cancelled
        case failed
    }

    public private(set) var state: State = .idle

    private let configuration: SonioxRealtimeConfiguration
    private var transport: any WebSocketTransport
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Audio time sent, not bytes: for a compressed stream the two are unrelated, and the
    /// processing lag compares this against Soniox's own millisecond watermarks.
    private var sentAudioMicroseconds: Int64 = 0
    private var eventContinuation: AsyncThrowingStream<SonioxRealtimeEvent, any Error>.Continuation?
    private(set) var receiveTask: Task<Void, Never>?
    private var terminalError: SonioxRealtimeClientError?
    private var finishContinuation: CheckedContinuation<Void, any Error>?

    // MARK: Stream resume
    //
    // Soniox can rejoin a stream whose connection dropped, within one idle timeout. The
    // client must present the newest token and the last response it saw, then resend every
    // message the server says it never got. See https://docs.soniox.com/stt/rt/stream-reconnect.

    /// Bumped whenever the connection is replaced, so a retired socket's late error or
    /// response is recognizably stale.
    private var connectionGeneration = 0
    private var reconnectToken: String?
    public private(set) var reconnectURL: URL?
    /// The `seq` of the last transcription response handed to the event stream.
    private var lastSequence = 0
    private var outbound = SonioxOutboundLog()
    /// While resent messages are going out, new ones only join the log, so nothing jumps
    /// the queue.
    private var isReplaying = false
    private var nextPingID = 0
    /// Ping id → how many messages had been sent when it went out.
    private var pendingPings: [Int: Int] = [:]

    /// Whether a dropped connection could rejoin this stream.
    public var isResumable: Bool {
        configuration.reconnectEnabled && reconnectToken != nil && reconnectURL != nil
    }

    public init(
        configuration: SonioxRealtimeConfiguration,
        transport: any WebSocketTransport
    ) {
        self.configuration = configuration
        self.transport = transport

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    private var authorizationHeaders: [String: String] {
        ["Authorization": "Bearer \(configuration.apiKey)"]
    }

    public func start() async throws
        -> AsyncThrowingStream<SonioxRealtimeEvent, any Error>
    {
        guard state == .idle else {
            throw SonioxRealtimeClientError.invalidState(
                expected: State.idle.rawValue,
                actual: state.rawValue
            )
        }

        try configuration.validate()
        state = .connecting

        do {
            try await transport.connect(headers: authorizationHeaders)
            try requireConnecting()
            let configurationData = try encoder.encode(configuration)
            guard
                let configurationText = String(
                    data: configurationData,
                    encoding: .utf8
                )
            else {
                throw SonioxRealtimeClientError.invalidConfiguration(
                    "The configuration could not be encoded as UTF-8."
                )
            }
            try await transport.sendText(configurationText)
            try requireConnecting()
        } catch {
            if Task.isCancelled || state == .cancelled {
                await cancel()
                // A non-cooperative connect may have completed after cancellation.
                await transport.close(code: .normalClosure)
                throw SonioxRealtimeClientError.cancelled
            }
            let failure = mapError(error)
            await fail(with: failure)
            throw failure
        }

        let (stream, continuation) = AsyncThrowingStream<
            SonioxRealtimeEvent,
            any Error
        >.makeStream()
        eventContinuation = continuation
        state = .streaming

        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task {
                await self?.cancel()
            }
        }

        let generation = connectionGeneration
        let transport = transport
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(generation: generation, transport: transport)
        }
        return stream
    }

    private func requireConnecting() throws {
        try Task.checkCancellation()
        guard state == .connecting else { throw terminalError ?? .cancelled }
    }

    /// - Parameter audioDuration: how much audio `pcmData` carries. Needed for a compressed
    ///   stream (zero for container headers); raw PCM derives it from the byte count.
    ///
    /// While the connection is interrupted, audio is kept for replay and the call succeeds.
    public func sendAudio(_ pcmData: Data, audioDuration: Duration? = nil) async throws {
        guard state == .streaming || state == .interrupted else {
            throw SonioxRealtimeClientError.invalidState(
                expected: State.streaming.rawValue,
                actual: state.rawValue
            )
        }
        guard !pcmData.isEmpty else {
            throw SonioxRealtimeClientError.emptyAudioFrame
        }

        sentAudioMicroseconds +=
            audioDuration.map(\.wholeMicroseconds) ?? rawAudioMicroseconds(byteCount: pcmData.count)
        try await sendLogged(.binary(pcmData))
    }

    /// Sends a message the server counts, keeping it until a pong confirms delivery. A send
    /// that fails on a resumable stream is not an error: the message is already in the log.
    private func sendLogged(_ message: WebSocketMessage) async throws {
        if configuration.reconnectEnabled {
            outbound.append(message)
        }
        guard state != .interrupted, !isReplaying else { return }
        let generation = connectionGeneration
        do {
            try await send(message, on: transport)
        } catch {
            try await handleSendFailure(error, generation: generation)
        }
    }

    private func handleSendFailure(_ error: any Error, generation: Int) async throws {
        // A retired connection: the message is in the log and went out on its successor.
        guard generation == connectionGeneration else { return }
        let clientError = mapError(error)
        if await interruptIfResumable(clientError) { return }
        await fail(with: clientError)
        throw clientError
    }

    private func send(_ message: WebSocketMessage, on transport: any WebSocketTransport) async throws {
        switch message {
        case .text(let text): try await transport.sendText(text)
        case .binary(let data): try await transport.sendBinary(data)
        }
    }

    /// Sends Soniox's end-of-audio signal and waits for `finished`.
    ///
    /// The signal must be an empty *text* frame. Soniox's reference documents accept "binary
    /// or text", but the server treats a zero-length binary frame as an empty audio chunk
    /// and keeps waiting: bundle `larmindon-diagnostics-BBE900D2` shows 82 stops in a row
    /// hearing nothing back until the shutdown watchdog cancelled them. Soniox's own web SDK
    /// sends `""`.
    ///
    /// The event stream remains the only result channel, including any final tokens
    /// received while the server drains the remaining audio.
    public func finish() async throws {
        if state == .finished {
            return
        }
        guard state == .streaming else {
            throw SonioxRealtimeClientError.invalidState(
                expected: State.streaming.rawValue,
                actual: state.rawValue
            )
        }

        state = .finishing
        if configuration.reconnectEnabled {
            outbound.append(.text(""))
        }
        // Mid-replay, the signal waits its turn in the log behind the audio before it.
        if !isReplaying {
            do {
                try await transport.sendText("")
            } catch {
                let clientError = mapError(error)
                await fail(with: clientError)
                throw clientError
            }
        }

        if state == .finished {
            return
        }

        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard state == .finishing else { throw terminalError ?? .cancelled }
            try await withCheckedThrowingContinuation { continuation in
                finishContinuation = continuation
            }
        } onCancel: {
            Task {
                await self.cancel()
            }
        }
    }

    /// A protocol-level ping, plus, on a resumable stream, Soniox's own JSON ping: its pong
    /// is what confirms delivery, so the replay log can let go of what came before it.
    public func sendPing() async throws {
        guard state == .streaming || state == .finishing else {
            throw SonioxRealtimeClientError.invalidState(
                expected: "streaming or finishing",
                actual: state.rawValue
            )
        }
        let generation = connectionGeneration
        do {
            try await transport.sendPing()
            if configuration.reconnectEnabled, !isReplaying, generation == connectionGeneration {
                nextPingID += 1
                pendingPings[nextPingID] = outbound.sentCount
                try await transport.sendText(#"{"type":"ping","id":\#(nextPingID)}"#)
            }
        } catch {
            guard generation == connectionGeneration else { return }
            let clientError = mapError(error)
            if state == .streaming, await interruptIfResumable(clientError) { return }
            await fail(with: clientError)
            throw clientError
        }
    }

    /// Ends the stream. The close carries 1000, which tells Soniox the stream is over: any
    /// other code would leave it waiting, and billing, for a reconnect that never comes.
    public func cancel() async {
        guard state != .cancelled, state != .finished else { return }
        state = .cancelled
        terminalError = .cancelled
        isReplaying = false
        receiveTask?.cancel()
        receiveTask = nil
        eventContinuation?.finish(
            throwing: SonioxRealtimeClientError.cancelled
        )
        eventContinuation = nil
        finishContinuation?.resume(
            throwing: SonioxRealtimeClientError.cancelled
        )
        finishContinuation = nil
        await transport.close(code: .normalClosure)
    }

    // MARK: - Interruption and resume

    /// Treats the current connection as dropped, e.g. because it has gone silent. Returns
    /// false when the stream can't be rejoined, so the caller falls back to a new stream.
    public func interrupt(because reason: SonioxRealtimeClientError) async -> Bool {
        await interruptIfResumable(reason)
    }

    private func interruptIfResumable(_ error: SonioxRealtimeClientError) async -> Bool {
        guard state == .streaming, isResumable else { return false }
        if case .provider = error { return false }
        state = .interrupted
        isReplaying = false
        connectionGeneration += 1
        pendingPings.removeAll()
        receiveTask?.cancel()
        receiveTask = nil
        eventContinuation?.yield(.interrupted(error))
        // Anything but 1000, which would end the stream we mean to rejoin.
        await transport.close(code: .goingAway)
        return true
    }

    /// Rejoins the stream over `newTransport`, which must be connected to `reconnectURL`.
    /// Throws if this attempt fails; the stream stays interrupted, so the caller can try
    /// again with a fresh transport or give up with `cancel()`.
    ///
    /// - Returns: how many sent messages the server had missed and were sent again.
    @discardableResult
    public func resume(using newTransport: any WebSocketTransport) async throws -> Int {
        guard state == .interrupted, let token = reconnectToken else {
            throw SonioxRealtimeClientError.invalidState(
                expected: State.interrupted.rawValue,
                actual: state.rawValue
            )
        }
        let attemptGeneration = connectionGeneration
        func requireStillInterrupted() throws {
            guard state == .interrupted, attemptGeneration == connectionGeneration else {
                throw terminalError ?? SonioxRealtimeClientError.cancelled
            }
        }

        let reconnected: SonioxWireResponse
        do {
            try await newTransport.connect(headers: authorizationHeaders)
            try requireStillInterrupted()
            let request = SonioxReconnectRequest(reconnectToken: token, lastSequence: lastSequence)
            try await newTransport.sendText(String(decoding: try encoder.encode(request), as: UTF8.self))
            reconnected = try await awaitReconnected(on: newTransport, check: requireStillInterrupted)
        } catch {
            await newTransport.close(code: .goingAway)
            throw mapError(error)
        }

        if let newToken = reconnected.reconnectToken {
            reconnectToken = newToken
        }
        let lastRequest = reconnected.lastRequest ?? outbound.sentCount
        // The log let go of messages to stay bounded, and the server needs one of them.
        guard outbound.canReplay(after: lastRequest) else {
            await newTransport.close(code: .goingAway)
            throw SonioxRealtimeClientError.resumeUnavailable(
                "The audio the server missed is no longer kept."
            )
        }
        outbound.acknowledge(through: lastRequest)

        transport = newTransport
        connectionGeneration += 1
        let generation = connectionGeneration
        state = .streaming
        isReplaying = true
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(generation: generation, transport: newTransport)
        }

        // Re-read on every pass: audio keeps arriving during the replay and joins the log.
        var replayed = 0
        var next = lastRequest + 1
        while let message = outbound.message(number: next) {
            do {
                try await send(message, on: newTransport)
            } catch {
                isReplaying = false
                try await handleSendFailure(error, generation: generation)
                return replayed
            }
            guard generation == connectionGeneration, state == .streaming || state == .finishing else {
                return replayed
            }
            replayed += 1
            next += 1
        }
        isReplaying = false
        return replayed
    }

    private func awaitReconnected(
        on transport: any WebSocketTransport,
        check: () throws -> Void
    ) async throws -> SonioxWireResponse {
        while true {
            let message = try await transport.receive()
            try check()
            guard case .text(let text) = message else {
                throw SonioxRealtimeClientError.unexpectedBinaryMessage
            }
            let response = try decodeResponse(text)
            if let providerError = providerError(from: response) {
                throw SonioxRealtimeClientError.provider(providerError)
            }
            if response.type == "reconnected" {
                return response
            }
        }
    }

    // MARK: - Receiving

    private func receiveLoop(generation: Int, transport: any WebSocketTransport) async {
        do {
            while !Task.isCancelled {
                let message = try await transport.receive()
                guard !Task.isCancelled, generation == connectionGeneration,
                    state == .streaming || state == .finishing
                else { return }
                guard case .text(let text) = message else {
                    throw SonioxRealtimeClientError.unexpectedBinaryMessage
                }
                guard try handle(decodeResponse(text)) == .keepReceiving else {
                    if state == .finished {
                        await transport.close(code: .normalClosure)
                        receiveTask = nil
                    }
                    return
                }
            }
        } catch {
            await receiveFailed(error, generation: generation)
        }
    }

    private func receiveFailed(_ error: any Error, generation: Int) async {
        guard generation == connectionGeneration else { return }
        if error is CancellationError {
            if state != .cancelled {
                await fail(with: .cancelled)
            }
            return
        }
        let clientError = mapError(error)
        if await interruptIfResumable(clientError) { return }
        await fail(with: clientError)
    }

    private enum ReceiveOutcome { case keepReceiving, stop }

    private func handle(_ response: SonioxWireResponse) throws -> ReceiveOutcome {
        if let providerError = providerError(from: response) {
            // Sent to a connection a newer one has replaced; that one carries on.
            if providerError.type == "connection_replaced" { return .stop }
            throw SonioxRealtimeClientError.provider(providerError)
        }
        if let type = response.type {
            handleControl(type: type, response)
            return .keepReceiving
        }
        // Already delivered before the connection was replaced.
        if let sequence = response.sequence, sequence <= lastSequence { return .keepReceiving }

        let metrics = processingMetrics(for: response)
        if !response.tokens.isEmpty || !response.finished {
            eventContinuation?.yield(
                .transcript(
                    SonioxTranscriptUpdate(
                        newlyFinalizedTokens: response.tokens.filter(\.isFinal),
                        nonFinalTokens: response.tokens.filter { !$0.isFinal },
                        metrics: metrics
                    )
                )
            )
        }
        if let sequence = response.sequence {
            lastSequence = sequence
        }
        guard response.finished else { return .keepReceiving }

        eventContinuation?.yield(.finished(SonioxStreamCompletion(metrics: metrics)))
        eventContinuation?.finish()
        eventContinuation = nil
        state = .finished
        finishContinuation?.resume()
        finishContinuation = nil
        return .stop
    }

    private func handleControl(type: String, _ response: SonioxWireResponse) {
        switch type {
        case "reconnect":
            reconnectToken = response.reconnectToken
            reconnectURL = response.reconnectURL
        case "pong":
            if let id = response.pingID, let sentCount = pendingPings.removeValue(forKey: id) {
                outbound.acknowledge(through: sentCount)
            }
            eventContinuation?.yield(.heartbeat)
        default:
            break
        }
    }

    private func decodeResponse(_ text: String) throws -> SonioxWireResponse {
        guard let data = text.data(using: .utf8) else {
            throw SonioxRealtimeClientError.invalidResponse(
                "The response was not UTF-8 text."
            )
        }
        do {
            return try decoder.decode(SonioxWireResponse.self, from: data)
        } catch {
            throw SonioxRealtimeClientError.invalidResponse(
                error.localizedDescription
            )
        }
    }

    private func providerError(
        from response: SonioxWireResponse
    ) -> SonioxProviderError? {
        guard let type = response.errorType else { return nil }
        return SonioxProviderError(
            code: response.errorCode ?? 0,
            type: type,
            message: response.errorMessage ?? "Soniox reported an error.",
            moreInfo: response.moreInfo,
            requestID: response.requestID
        )
    }

    private func processingMetrics(
        for response: SonioxWireResponse
    ) -> SonioxProcessingMetrics {
        SonioxProcessingMetrics(
            sentAudioMilliseconds: Int(sentAudioMicroseconds / 1_000),
            finalizedAudioMilliseconds: response.finalAudioProcessedMilliseconds,
            totalProcessedAudioMilliseconds: response.totalAudioProcessedMilliseconds
        )
    }

    private func rawAudioMicroseconds(byteCount: Int) -> Int64 {
        let bytesPerSecond = 2 * configuration.channelCount * configuration.sampleRate
        guard bytesPerSecond > 0 else { return 0 }
        return Int64(byteCount) * 1_000_000 / Int64(bytesPerSecond)
    }

    private func fail(with error: SonioxRealtimeClientError) async {
        guard state != .failed, state != .finished, state != .cancelled else {
            return
        }
        state = .failed
        terminalError = error
        isReplaying = false
        eventContinuation?.finish(throwing: error)
        eventContinuation = nil
        finishContinuation?.resume(throwing: error)
        finishContinuation = nil
        receiveTask?.cancel()
        receiveTask = nil
        await transport.close(code: .normalClosure)
    }

    private func mapError(_ error: any Error) -> SonioxRealtimeClientError {
        if let clientError = error as? SonioxRealtimeClientError {
            return clientError
        }
        if error is CancellationError {
            return .cancelled
        }
        return .transport(error.localizedDescription)
    }
}

struct SonioxReconnectRequest: Encodable {
    let type = "reconnect"
    let reconnectToken: String
    let lastSequence: Int

    private enum CodingKeys: String, CodingKey {
        case type
        case reconnectToken = "reconnect_token"
        case lastSequence = "last_seq"
    }
}

/// Every message a resumable stream has sent since its start request, numbered from 1 the
/// way Soniox counts them, kept until a pong confirms the server has it.
///
/// Bounded in case pongs stop coming: past `byteLimit` the oldest messages go, and a resume
/// that needs one of them is refused, falling back to a new stream. A minute of 16 kHz PCM
/// is about 2 MB, so the limit is far beyond what one resume window holds.
struct SonioxOutboundLog {
    static let defaultByteLimit = 8 * 1_024 * 1_024

    private(set) var sentCount = 0
    private var unacknowledged: [WebSocketMessage] = []
    /// The number of `unacknowledged.first`.
    private var firstNumber = 1
    private var bytes = 0
    private let byteLimit: Int
    /// Messages after this one are all still here.
    private var discardedThrough = 0

    init(byteLimit: Int = Self.defaultByteLimit) {
        self.byteLimit = byteLimit
    }

    var unacknowledgedCount: Int { unacknowledged.count }

    mutating func append(_ message: WebSocketMessage) {
        sentCount += 1
        unacknowledged.append(message)
        bytes += Self.size(of: message)
        var overflow = 0
        while bytes > byteLimit, overflow < unacknowledged.count - 1 {
            bytes -= Self.size(of: unacknowledged[overflow])
            overflow += 1
        }
        if overflow > 0 {
            unacknowledged.removeFirst(overflow)
            firstNumber += overflow
            discardedThrough = firstNumber - 1
        }
    }

    mutating func acknowledge(through number: Int) {
        let drop = min(max(0, number - firstNumber + 1), unacknowledged.count)
        guard drop > 0 else { return }
        for message in unacknowledged.prefix(drop) { bytes -= Self.size(of: message) }
        unacknowledged.removeFirst(drop)
        firstNumber += drop
    }

    /// Whether everything after `number` can still be sent again.
    func canReplay(after number: Int) -> Bool {
        number >= discardedThrough
    }

    private static func size(of message: WebSocketMessage) -> Int {
        switch message {
        case .text(let text): text.utf8.count
        case .binary(let data): data.count
        }
    }

    func message(number: Int) -> WebSocketMessage? {
        let index = number - firstNumber
        guard index >= 0, index < unacknowledged.count else { return nil }
        return unacknowledged[index]
    }
}
