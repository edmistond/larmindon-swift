import AVFAudio
import Foundation

/// How hard a live session tries to get back to Soniox after the connection drops.
///
/// First it tries to rejoin the same stream (Soniox's stream reconnect), which keeps the
/// transcript's context, speaker labels and the audio captured meanwhile. Soniox holds a
/// dropped stream for one idle timeout, so after `resumeWindow` recovery means a new
/// stream: what was still volatile, and the audio during the outage, are lost. This is
/// only for a dropped connection. Stop ends the stream, and Start always opens a new one.
///
/// Capture keeps running
/// throughout: on iOS a backgrounded app can't start recording again, and it is suspended
/// as soon as it stops, so tearing capture down to "restart" would end captions for good
/// the moment the phone left Wi-Fi in a pocket.
struct SonioxReconnectPolicy: Sendable {
    /// Continuous outage after which captions stop and the user is told. A drive through a
    /// dead zone is usually shorter; beyond this the mic is burning battery for nothing.
    var maxOutage: Duration = .seconds(600)
    /// URLSession's default of 60 seconds is far too long for a connect that's hanging
    /// on a network with bars but no data.
    var connectTimeout: Duration = .seconds(10)
    /// Soniox answers roughly once a second while it receives audio, speech or not. A
    /// socket that has gone this long without a message is dead even if it hasn't said so,
    /// which is what an interface change can leave behind.
    var stallTimeout: Duration = .seconds(20)

    /// Soniox's default idle timeout, which we don't override: how long a dropped stream
    /// waits to be rejoined.
    var resumeWindow: Duration = .seconds(20)
    /// Soniox's guidance: give each attempt about a quarter of the idle timeout.
    var resumeAttemptTimeout: Duration = .seconds(5)
    var pingInterval: Duration = .seconds(15)
    /// Each pong lets the replay log drop what it confirms. Soniox suggests a quarter of the
    /// idle timeout; a little under that keeps a missed pong inside the window.
    var resumablePingInterval: Duration = .seconds(4)
    /// With pings this frequent, a socket silent for two of them is dead, and noticing early
    /// leaves time in the resume window. A false alarm costs little: the stream is rejoined
    /// with nothing lost.
    var resumableStallTimeout: Duration = .seconds(8)

    /// The first attempt happens as soon as the path is usable. After that, exponential
    /// backoff capped at 30 s — well under Soniox's 100-requests-per-minute limit.
    func backoff(beforeAttempt attempt: Int) -> Duration {
        guard attempt > 1 else { return .zero }
        return .seconds(min(30, 1 << min(attempt - 2, 5)))
    }
}

@MainActor
public final class SonioxTranscriptionSource: BackgroundFinishingTranscriptionSource, SessionAudioTranscriptionSource {
    public let name = "Soniox"
    public let results: AsyncStream<CaptionResult>
    public let levelUpdates: AsyncStream<AudioLevelSnapshot>

    static let connectionLostMessage =
        "Lost the connection to Soniox. Reconnecting when the network is available…"
    static let reconnectGaveUpMessage =
        "Couldn’t reconnect to Soniox after 10 minutes. Captions stopped."

    private let delivery = BoundedCaptionResults()
    private var didEndDelivery = false
    private let diagnostics: DiagnosticRecorder
    private let configuration: SonioxRealtimeConfiguration
    /// Given the URL to connect to: the endpoint for a new stream, Soniox's reconnect URL
    /// to rejoin one.
    private let makeTransport: @Sendable (URL) -> any WebSocketTransport
    private let makePathObserver: @MainActor () -> any NetworkPathObserving
    /// The client for the current connection. Nil while reconnecting: audio arriving then
    /// is dropped, since Soniox requires near-real-time cadence and a replayed backlog
    /// would be a burst it may disconnect for.
    private var client: SonioxRealtimeClient?
    /// Identifies the current connection, so failures reported late by a connection that
    /// has already been replaced are ignored.
    private var connectionID = 0
    private var messagesOnConnection = 0
    /// Shared across connections, but restarted for each one: see `openStream(on:)`.
    private let encoder: any SonioxWireEncoder
    private let requestedEncoding: SonioxAudioEncoding
    private var audioTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var stallTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// Rejoining the current stream after a drop. Audio keeps going to the client, which
    /// holds it for replay.
    private var resumeTask: Task<Void, Never>?
    private var bytesSent = 0
    /// Measured from the captured frames rather than the bytes they encode to, so it stays
    /// true for any wire encoding.
    private var audioDroppedWhileDisconnected: Duration = .zero

    /// One per caption session, across reconnects. Every event this source records carries
    /// it as `run_id`, so one session's evidence can be pulled out of a week of diagnostics.
    public let runID = UUID()
    /// Connections opened so far; the current one's number rides on each event as
    /// `connection`.
    private var connectionsOpened = 0
    private var runStartedAt: ContinuousClock.Instant?
    /// The current connection's audio, for turning Soniox's stream positions into ages.
    private var timeline = SonioxStreamTimeline()
    /// The encoder's emitted audio already reported to the client on this connection.
    private var emittedAudioSent: Duration = .zero
    private var sendWindow = SonioxSendWindow()
    private var sendWindowStartedAt = ContinuousClock.now
    private var runSendTotals = SonioxSendWindow()
    private var freshness = SonioxFreshness()
    private var sourceFormat: String?
    private var disconnectedSince: ContinuousClock.Instant?
    private var disconnectedTotal: Duration = .zero
    private var reconnects = 0
    private var resumes = 0
    private var didReceiveFinished = false
    /// Often enough to see a cellular uplink degrade within a session, rarely enough that a
    /// three-hour meeting is about a thousand events.
    static let sendWindowInterval: Duration = .seconds(10)
    private var sentenceAccumulator = SonioxSentenceAccumulator()
    /// Soniox has no filter of its own, so captions are masked here when Settings asks.
    private let profanityFilter: ProfanityFilter?
    /// Set while tearing down, so the cancellation we asked for is not reported as a
    /// provider failure. A cancellation arriving outside a stop is a real fault.
    private var isStopping = false
    private var stopTask: Task<Void, Never>?
    /// Set when the shutdown watchdog gave up on the graceful path, so the cancellation it
    /// causes is not reported to the user as a provider failure.
    private var didForceShutdown = false
    /// When the stop began, so `soniox_finished` can report how long the server took to
    /// flush. That is the evidence for whether `gracefulShutdownTimeout` has headroom.
    private var stopStartedAt: ContinuousClock.Instant?
    var delay = AsyncDelay.continuous
    var reconnectPolicy = SonioxReconnectPolicy()
    private let gracefulShutdownTimeout: Duration

    /// Each connection gets a fresh transport from `makeTransport`. Reusing one across
    /// connections would let a retired client's late `close()` shut down its successor.
    ///
    /// `@inline(never)` works around an optimizer miscompile. Inlined into
    /// `CaptionSession.makeSource` in Release builds, this initializer returned an object that
    /// crashed on its first retain (`swift_unknownObjectRetain` → `objc_msgSend` on a null
    /// class), so every Soniox start died instantly on device. Debug builds and Address
    /// Sanitizer builds were unaffected, the code involved has no unsafe operations, and
    /// passing the default closure explicitly didn't help; keeping the call out of line did.
    /// `SonioxLaunchTests` reproduces it under `-configuration Release`.
    @inline(never)
    init(
        apiKey: String,
        diagnostics: DiagnosticRecorder = .shared,
        makeTransport: @escaping @Sendable (URL) -> any WebSocketTransport,
        makePathObserver: @escaping @MainActor () -> any NetworkPathObserving = { NetworkPathMonitor() },
        gracefulShutdownTimeout: Duration = .seconds(5),
        audioEncoding: SonioxAudioEncoding = SonioxAudioEncoding.defaultValue,
        opusBitRate: SonioxOpusBitRate = SonioxOpusBitRate.defaultValue,
        flacSampleRate: SonioxFLACSampleRate = SonioxFLACSampleRate.defaultValue,
        profanityFilterEnabled: Bool = false
    ) {
        self.diagnostics = diagnostics
        self.profanityFilter = profanityFilterEnabled ? ProfanityFilter() : nil
        self.gracefulShutdownTimeout = gracefulShutdownTimeout
        self.requestedEncoding = audioEncoding
        let encoder = SonioxWireEncoders.make(
            for: audioEncoding,
            opusBitRate: opusBitRate,
            flacSampleRate: flacSampleRate
        )
        self.encoder = encoder
        // Every replacement connection reuses this, so it carries the encoder's format.
        self.configuration = SonioxRealtimeConfiguration(
            apiKey: apiKey,
            audioFormat: encoder.audioFormat,
            languageHints: ["en"],
            speakerDiarizationEnabled: true,
            // Off on purpose: Soniox documents that endpoint detection lowers recognition and
            // diarization accuracy. The cost is final tokens landing 5–6 s behind speech;
            // unfinalized text is on screen in about 1 s, which is what the reader follows (#25).
            endpointDetectionEnabled: false,
            reconnectEnabled: true
        )
        self.makeTransport = makeTransport
        self.makePathObserver = makePathObserver

        results = delivery.stream
        levelUpdates = AsyncStream { $0.finish() }
    }

    /// A single injected transport serves only the first connection; tests that exercise
    /// reconnection use the transport-factory initializer.
    public convenience init(
        apiKey: String,
        diagnostics: DiagnosticRecorder = .shared,
        transport: (any WebSocketTransport)? = nil,
        gracefulShutdownTimeout: Duration = .seconds(5),
        audioEncoding: SonioxAudioEncoding = SonioxAudioEncoding.defaultValue,
        opusBitRate: SonioxOpusBitRate = SonioxOpusBitRate.defaultValue,
        flacSampleRate: SonioxFLACSampleRate = SonioxFLACSampleRate.defaultValue,
        profanityFilterEnabled: Bool = false
    ) {
        let makeTransport: @Sendable (URL) -> any WebSocketTransport
        if let transport {
            makeTransport = { _ in transport }
        } else {
            makeTransport = { URLSessionWebSocketTransport(endpoint: $0) }
        }
        self.init(
            apiKey: apiKey,
            diagnostics: diagnostics,
            makeTransport: makeTransport,
            gracefulShutdownTimeout: gracefulShutdownTimeout,
            audioEncoding: audioEncoding,
            opusBitRate: opusBitRate,
            flacSampleRate: flacSampleRate,
            profanityFilterEnabled: profanityFilterEnabled
        )
    }

    private func makeAccumulator() -> SonioxSentenceAccumulator {
        SonioxSentenceAccumulator(filter: profanityFilter)
    }

    public func start() async throws {
        throw TranscriptionSourceError.unavailable(
            "Soniox requires an AudioCaptureSession input stream."
        )
    }

    public func start(
        audioFrames: AsyncStream<CapturedAudioFrame>
    ) async throws {
        try await requireActiveStartup()
        runStartedAt = .now
        await record(category: "provider", name: "run_started", fields: runManifestFields())
        sentenceAccumulator = makeAccumulator()
        let client = makeClient()
        self.client = client
        let events = try await client.start()
        do {
            try await openStream(on: client)
        } catch {
            await client.cancel()
            throw error
        }
        await recordConnected(reconnectAttempt: nil)

        try await requireActiveStartup()
        beginConnection(client: client, events: events)
        audioTask = Task { await sendAudio(audioFrames) }
    }

    private func makeClient() -> SonioxRealtimeClient {
        SonioxRealtimeClient(configuration: configuration, transport: makeTransport(SonioxRealtimeClient.endpoint))
    }

    /// Restarts the encoder and sends whatever must precede audio on a new connection —
    /// Ogg headers for Opus, nothing for PCM. Runs before the connection accepts audio, so
    /// no encoded packet lands on a stream ahead of its header.
    private func openStream(on client: SonioxRealtimeClient) async throws {
        connectionsOpened += 1
        // Soniox times the new stream from zero.
        timeline = SonioxStreamTimeline()
        emittedAudioSent = .zero
        let header = encoder.startStream()
        guard !header.isEmpty else { return }
        try await client.sendAudio(header, audioDuration: .zero)
        bytesSent += header.count
        sendWindow.recordSend(bytes: header.count, send: .zero)
    }

    /// Stamps the run and connection on every event, so a reconnect's events can be told
    /// from the connection before it.
    private func record(
        category: String,
        name: String,
        fields: [String: String] = [:]
    ) async {
        var fields = fields
        fields["run_id"] = runID.uuidString
        if connectionsOpened > 0 {
            fields["connection"] = String(connectionsOpened)
        }
        await diagnostics.record(category: category, name: name, fields: fields)
    }

    /// Everything that decides what this run's numbers mean, recorded once up front.
    private func runManifestFields() -> [String: String] {
        encoder.diagnosticFields.merging([
            "model": SonioxRealtimeConfiguration.defaultModel,
            "encoding": encoder.encoding.rawValue,
            "requested_encoding": requestedEncoding.rawValue,
            "speaker_diarization": "true",
            "endpoint_detection": "false",
            "stream_resume": "true",
            "profanity_filter": String(profanityFilter != nil),
            "logging_mode": "operational",
            "send_window_ms": String(Self.sendWindowInterval.wholeMicroseconds / 1_000),
            "stale_threshold_ms": String(SonioxFreshness.staleThreshold.wholeMicroseconds / 1_000),
            // What an age is measured from; see `SonioxStreamTimeline`.
            "age_origin": "tap_delivery",
        ]) { _, new in new }
    }

    private func recordConnected(reconnectAttempt: Int?) async {
        var fields = encoder.diagnosticFields.merging([
            "model": SonioxRealtimeConfiguration.defaultModel,
            "encoding": encoder.encoding.rawValue,
            "requested_encoding": requestedEncoding.rawValue,
            "speaker_diarization": "true",
            "endpoint_detection": "false",
        ]) { _, new in new }
        if let reconnectAttempt {
            fields["reconnect_attempt"] = String(reconnectAttempt)
        }
        await record(category: "provider", name: "soniox_connected", fields: fields)
    }

    private func beginConnection(
        client: SonioxRealtimeClient,
        events: AsyncThrowingStream<SonioxRealtimeEvent, any Error>
    ) {
        connectionID += 1
        let id = connectionID
        messagesOnConnection = 0
        eventTask = Task { await consumeEvents(events, connectionID: id) }
        startConnectionWatch(client: client, connectionID: id)
    }

    private func startConnectionWatch(client: SonioxRealtimeClient, connectionID id: Int) {
        pingTask = Task { await sendPings(client: client) }
        stallTask = Task { await watchForStall(client: client, connectionID: id) }
    }

    private func consumeEvents(
        _ events: AsyncThrowingStream<SonioxRealtimeEvent, any Error>,
        connectionID id: Int
    ) async {
        do {
            for try await event in events {
                // A retired connection can still deliver what it had buffered. Its
                // preview was already flushed, and the new stream starts fresh.
                guard id == connectionID else { continue }
                messagesOnConnection += 1
                switch event {
                case .transcript(let update):
                    await handleTranscript(update)
                case .heartbeat:
                    break
                case .interrupted(let error):
                    await streamInterrupted(error, connectionID: id)
                case .finished(let completion):
                    await handleFinished(completion)
                }
            }
            // Outside a stop, a stream that ends at all is a connection that ended.
            if !isStopping {
                await connectionLost(
                    SonioxRealtimeClientError.transport("The Soniox stream ended unexpectedly."),
                    connectionID: id
                )
            }
        } catch {
            guard !isStopping else {
                await record(
                    category: "provider",
                    name: "soniox_cancelled",
                    fields: ["message": error.localizedDescription]
                )
                return
            }
            await connectionLost(error, connectionID: id)
        }
    }

    private func handleTranscript(_ update: SonioxTranscriptUpdate) async {
        let freshnessFields = await observeFreshness(of: update)
        let finalizedSegments =
            sentenceAccumulator.consume(
                finalizedTokens:
                    update.newlyFinalizedTokens
            )
        if !finalizedSegments.isEmpty {
            publish(
                .finalizedSegments(finalizedSegments)
            )
        }
        publish(
            .volatileSegments(
                sentenceAccumulator.preview(
                    nonFinalTokens:
                        update.nonFinalTokens
                )
            )
        )
        await record(
            category: "transcript",
            name: "soniox_update",
            fields: freshnessFields.merging([
                "sent_audio_ms":
                    String(update.metrics.sentAudioMilliseconds),
                "final_tokens":
                    String(update.newlyFinalizedTokens.count),
                "volatile_tokens":
                    String(update.nonFinalTokens.count),
                "final_audio_ms":
                    String(
                        update.metrics
                            .finalizedAudioMilliseconds
                    ),
                "processing_lag_ms":
                    String(
                        update.metrics
                            .processingLagMilliseconds
                    ),
                "speaker_ids":
                    Set(
                        update.newlyFinalizedTokens
                            .compactMap(\.speaker)
                    )
                    .sorted()
                    .joined(separator: ","),
            ]) { _, new in new }
        )
    }

    private func handleFinished(_ completion: SonioxStreamCompletion) async {
        didReceiveFinished = true
        let trailingSegments =
            sentenceAccumulator.finish()
        if !trailingSegments.isEmpty {
            publish(
                .finalizedSegments(trailingSegments)
            )
        }
        await record(
            category: "provider",
            name: "soniox_finished",
            fields: [
                "final_audio_ms":
                    String(
                        completion.metrics
                            .finalizedAudioMilliseconds
                    ),
                "bytes_sent": String(bytesSent),
                "stop_to_finished_ms":
                    stopStartedAt.map {
                        String($0.duration(to: .now).milliseconds)
                    } ?? "",
            ]
        )
    }

    /// Runs for the life of the source, across reconnects. The client's event stream is
    /// the authoritative failure channel — a failed send also fails that stream — so a
    /// send error here only means the frame is dropped.
    private func sendAudio(_ audioFrames: AsyncStream<CapturedAudioFrame>) async {
        for await frame in audioFrames {
            guard !Task.isCancelled else { break }
            let dequeuedAt = ContinuousClock.now
            if sourceFormat == nil {
                sourceFormat =
                    "\(Int(frame.buffer.format.sampleRate))Hz/\(frame.buffer.format.channelCount)ch"
            }
            // Checked before encoding: an Opus packet encoded now would be dropped, leaving
            // a gap in the page sequence of the stream `openStream(on:)` restarts next.
            guard let client, reconnectTask == nil else {
                audioDroppedWhileDisconnected += frame.duration
                sendWindow.droppedDisconnected += frame.duration
                await reportSendWindowIfDue()
                continue
            }
            guard let data = encoder.encode(frame.buffer) else {
                sendWindow.conversionFailures += 1
                await record(
                    category: "audio",
                    name: "soniox_conversion_failed",
                    fields: [
                        "input_rate":
                            String(frame.buffer.format.sampleRate),
                        "input_channels":
                            String(frame.buffer.format.channelCount),
                    ]
                )
                continue
            }
            let encodeDuration = dequeuedAt.duration(to: .now)
            timeline.append(duration: frame.duration, capturedAt: frame.capturedAt)
            let emitted = encoder.emittedDuration
            sendWindow.recordFrame(
                audioDuration: frame.duration,
                encode: encodeDuration,
                queueAge: frame.capturedAt.duration(to: dequeuedAt),
                // Audio fed but not yet out of the encoder: every caption waits this long.
                encoderHold: .microseconds(timeline.fedMicroseconds) - emitted
            )
            // The encoder is holding a partial packet.
            guard !data.isEmpty else { continue }
            do {
                let sendStartedAt = ContinuousClock.now
                try await client.sendAudio(data, audioDuration: emitted - emittedAudioSent)
                emittedAudioSent = emitted
                bytesSent += data.count
                sendWindow.recordSend(bytes: data.count, send: sendStartedAt.duration(to: .now))
            } catch {
                guard !isStopping else { return }
                audioDroppedWhileDisconnected += frame.duration
                sendWindow.droppedDisconnected += frame.duration
            }
            await reportSendWindowIfDue()
        }
    }

    /// Logs the uplink's cost for the window just ended and folds it into the run's totals.
    /// `force` closes a partial window at the end of a run.
    private func reportSendWindowIfDue(force: Bool = false) async {
        let now = ContinuousClock.now
        let elapsed = sendWindowStartedAt.duration(to: now)
        guard force || elapsed >= Self.sendWindowInterval else { return }
        let window = sendWindow
        sendWindow = SonioxSendWindow()
        sendWindowStartedAt = now
        runSendTotals.merge(window)
        guard !window.isEmpty else { return }

        var fields = window.fields()
        fields["window_ms"] = String(elapsed.wholeMicroseconds / 1_000)
        fields["bytes_total"] = String(bytesSent)
        fields["source_format"] = sourceFormat ?? "unknown"
        await record(category: "network", name: "audio_send_window", fields: fields)
    }

    /// Turns Soniox's stream positions into ages against capture time, and tracks stale
    /// intervals. Returns the ages for this update's event.
    ///
    /// A position the timeline no longer holds reads "unavailable", never zero: a missing
    /// measurement must not look like a perfect one.
    private func observeFreshness(of update: SonioxTranscriptUpdate) async -> [String: String] {
        let now = ContinuousClock.now
        // The stop drain is not live captioning: audio has stopped, so every age grows until
        // the stream closes. It is reported but kept out of the run's distributions.
        let isLive = !isStopping
        var fields: [String: String] = [:]
        func age(at streamMilliseconds: Int?) -> Duration? {
            streamMilliseconds
                .flatMap { timeline.capturedAt(streamMilliseconds: $0) }
                .map { $0.duration(to: now) }
        }
        func note(_ age: Duration?, as name: String, into histogram: inout LatencyHistogram) {
            guard let age else {
                fields[name] = "unavailable"
                return
            }
            fields[name] = String(age.wholeMicroseconds / 1_000)
            if isLive { histogram.record(age) }
        }

        let processedAge = age(at: update.metrics.totalProcessedAudioMilliseconds)
        note(processedAge, as: "processed_age_ms", into: &freshness.processedAge)
        note(
            age(at: update.metrics.finalizedAudioMilliseconds),
            as: "finalized_age_ms",
            into: &freshness.finalizedAge
        )
        let visibleEnd = (update.newlyFinalizedTokens + update.nonFinalTokens)
            .compactMap(\.endMilliseconds).max()
        if visibleEnd != nil {
            note(age(at: visibleEnd), as: "visible_token_age_ms", into: &freshness.visibleTokenAge)
        }
        let finalEnd = update.newlyFinalizedTokens.compactMap(\.endMilliseconds).max()
        if finalEnd != nil {
            note(age(at: finalEnd), as: "final_token_age_ms", into: &freshness.finalTokenAge)
        }
        // No later token can start before the finalized watermark.
        timeline.discard(before: update.metrics.finalizedAudioMilliseconds)

        if isLive, let processedAge,
            let transition = freshness.observe(processedAge: processedAge, at: now)
        {
            await recordStale(transition, reason: "caught_up", currentAge: processedAge)
        }
        return fields
    }

    private func recordStale(
        _ transition: SonioxFreshness.StaleTransition,
        reason: String,
        currentAge: Duration? = nil
    ) async {
        switch transition {
        case .began:
            await record(
                category: "transcript",
                name: "caption_stale_started",
                fields: [
                    "processed_age_ms": String((currentAge ?? .zero).wholeMicroseconds / 1_000),
                    "threshold_ms": String(SonioxFreshness.staleThreshold.wholeMicroseconds / 1_000),
                ]
            )
        case .ended(let duration, let worstAge):
            await record(
                category: "transcript",
                name: "caption_stale_ended",
                fields: [
                    "duration_ms": String(duration.wholeMicroseconds / 1_000),
                    "worst_age_ms": String(worstAge.wholeMicroseconds / 1_000),
                    "reason": reason,
                ]
            )
        }
    }

    private func sendPings(client: SonioxRealtimeClient) async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            do {
                let interval =
                    await client.isResumable
                    ? reconnectPolicy.resumablePingInterval : reconnectPolicy.pingInterval
                try await delay.sleep(interval)
                guard !Task.isCancelled else { return }
                let started = clock.now
                try await client.sendPing()
                await record(
                    category: "network",
                    name: "websocket_ping",
                    fields: [
                        "latency_ms": String(started.duration(to: clock.now).milliseconds)
                    ]
                )
            } catch is CancellationError {
                return
            } catch {
                await record(
                    category: "network",
                    name: "websocket_ping_failed",
                    fields: [
                        "message": error.localizedDescription
                    ]
                )
                return
            }
        }
    }

    /// Catches the half-dead socket: after an interface change the old connection can go
    /// silent without URLSession reporting anything, leaving captions frozen while the
    /// session still claims to be listening.
    private func watchForStall(client: SonioxRealtimeClient, connectionID id: Int) async {
        var lastSeen = messagesOnConnection
        while !Task.isCancelled {
            let timeout =
                await client.isResumable
                ? reconnectPolicy.resumableStallTimeout : reconnectPolicy.stallTimeout
            do {
                try await delay.sleep(timeout)
            } catch {
                return
            }
            guard !Task.isCancelled, !isStopping, id == connectionID else { return }
            if messagesOnConnection == lastSeen {
                let error = SonioxRealtimeClientError.transport(
                    "Soniox sent nothing for \(timeout.components.seconds) seconds."
                )
                // A resumable stream reports the interruption through its event stream.
                if await client.interrupt(because: error) { return }
                await connectionLost(error, connectionID: id)
                return
            }
            lastSeen = messagesOnConnection
        }
    }

    private func requireActiveStartup() async throws {
        guard !Task.isCancelled, !isStopping else {
            await client?.cancel()
            throw CancellationError()
        }
    }

    private func publish(_ result: CaptionResult) {
        guard !didEndDelivery else { return }
        guard delivery.yield(result) else {
            didEndDelivery = true
            // CaptionSession cancels its consumer before retiring the provider.
            // That must still allow the existing graceful finish to drain.
            guard delivery.didFail else { return }
            audioTask?.cancel()
            pingTask?.cancel()
            stallTask?.cancel()
            reconnectTask?.cancel()
            resumeTask?.cancel()
            let client = client
            Task { await client?.cancel() }
            return
        }
    }

    private func reportFailure(_ error: any Error) async {
        publish(.failure(error.localizedDescription))
        await record(
            category: "provider",
            name: "soniox_error",
            fields: [
                "type": String(describing: type(of: error)),
                "message": error.localizedDescription,
            ]
        )
    }

    /// Whether a new stream might succeed where this one failed. Network loss and the
    /// provider's own "try again" errors (overload, the 300-minute stream cap) qualify;
    /// a rejected key or configuration will fail identically on every attempt.
    static func isRecoverable(_ error: any Error) -> Bool {
        switch error as? SonioxRealtimeClientError {
        case .transport:
            return true
        case .provider(let providerError):
            return providerError.retryDisposition == .newRequestMaySucceed
        default:
            return false
        }
    }

    // MARK: - Reconnection

    private func connectionLost(_ error: any Error, connectionID id: Int) async {
        // Checked and claimed before the first suspension: the event stream, the stall
        // watchdog, and a stream that ends can all report the same loss.
        guard !isStopping, !didEndDelivery, id == connectionID, reconnectTask == nil, resumeTask == nil else {
            return
        }
        guard Self.isRecoverable(error) else {
            await reportFailure(error)
            return
        }

        let lostClient = client
        client = nil
        // Retire the connection now, so anything it still reports — buffered events, a
        // late error, its stall watchdog — is recognizably stale.
        connectionID += 1
        pingTask?.cancel()
        pingTask = nil
        stallTask?.cancel()
        stallTask = nil
        audioDroppedWhileDisconnected = .zero
        // After a failed resume, the outage began at the drop, not now.
        disconnectedSince = disconnectedSince ?? .now
        reconnectTask = Task { await reconnect() }

        // A new stream starts with no context, so words already final on this one would
        // otherwise sit in the preview forever. What was still volatile is lost.
        let flushed = sentenceAccumulator.finish()
        if !flushed.isEmpty {
            publish(.finalizedSegments(flushed))
        }
        publish(.volatileSegments([]))
        publish(.connectionInterrupted(Self.connectionLostMessage))

        await record(
            category: "provider",
            name: "soniox_connection_lost",
            fields: [
                "type": String(describing: type(of: error)),
                "message": error.localizedDescription,
                "bytes_sent": String(bytesSent),
            ]
        )
        // The outage is accounted as disconnected time from here, not as staleness.
        if let transition = freshness.endStale(at: .now) {
            await recordStale(transition, reason: "connection_lost")
        }
        await lostClient?.cancel()
    }

    private func reconnect() async {
        let path = makePathObserver()
        defer { path.cancel() }
        let deadline = Task { [weak self, delay, reconnectPolicy] in
            try? await delay.sleep(reconnectPolicy.maxOutage)
            guard !Task.isCancelled else { return }
            await self?.giveUpReconnecting()
        }
        defer { deadline.cancel() }

        var attempt = 0
        while !Task.isCancelled, !isStopping {
            do {
                try await path.waitForSatisfiedPath()
                attempt += 1
                try await waitForBackoff(reconnectPolicy.backoff(beforeAttempt: attempt), path: path)
                await record(
                    category: "provider",
                    name: "soniox_reconnect_attempt",
                    fields: ["attempt": String(attempt)]
                )
                try await connectReplacement(attempt: attempt)
                reconnectTask = nil
                publish(.connectionRestored)
                return
            } catch {
                guard !Task.isCancelled, !isStopping else { return }
                guard Self.isRecoverable(error) else {
                    await reportFailure(error)
                    return
                }
                await record(
                    category: "provider",
                    name: "soniox_reconnect_failed",
                    fields: [
                        "attempt": String(attempt),
                        "message": error.localizedDescription,
                    ]
                )
            }
        }
    }

    /// Backoff ends early when the network changes — joining Wi-Fi in the garage should
    /// reconnect now, not after the rest of a 30-second wait.
    private func waitForBackoff(_ duration: Duration, path: any NetworkPathObserving) async throws {
        guard duration > .zero else { return }
        try await withThrowingTaskGroup(of: Void.self) { [delay] group in
            group.addTask { try await delay.sleep(duration) }
            group.addTask { try await path.waitForPathChange() }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func connectReplacement(attempt: Int) async throws {
        let client = makeClient()
        self.client = client
        let timeout = Task { [delay, reconnectPolicy] in
            try? await delay.sleep(reconnectPolicy.connectTimeout)
            guard !Task.isCancelled else { return false }
            await client.cancel()
            return true
        }
        let events: AsyncThrowingStream<SonioxRealtimeEvent, any Error>
        do {
            events = try await client.start()
            timeout.cancel()
        } catch {
            timeout.cancel()
            if self.client === client { self.client = nil }
            if await timeout.value {
                throw SonioxRealtimeClientError.transport("Timed out connecting to Soniox.")
            }
            throw error
        }
        guard !Task.isCancelled, !isStopping else {
            await client.cancel()
            if self.client === client { self.client = nil }
            throw CancellationError()
        }

        do {
            try await openStream(on: client)
        } catch {
            await client.cancel()
            if self.client === client { self.client = nil }
            throw error
        }

        sentenceAccumulator = makeAccumulator()
        // Before the new stream's events start flowing, so none of them is counted
        // against the old stream's speakers.
        publish(.speakerNumberingRestarted)
        beginConnection(client: client, events: events)
        reconnects += 1
        let outage = disconnectedSince.map { $0.duration(to: .now) } ?? .zero
        disconnectedTotal += outage
        disconnectedSince = nil
        await recordConnected(reconnectAttempt: attempt)
        await record(
            category: "provider",
            name: "soniox_reconnected",
            fields: [
                "attempt": String(attempt),
                "dropped_audio_ms": String(audioDroppedWhileDisconnected.milliseconds),
                "outage_ms": String(outage.milliseconds),
            ]
        )
    }

    // MARK: - Resume

    /// The connection dropped but the stream can be rejoined. Unlike `connectionLost`, the
    /// preview stays: the stream picks up where it left off, words still volatile included.
    private func streamInterrupted(_ error: SonioxRealtimeClientError, connectionID id: Int) async {
        guard !isStopping, !didEndDelivery, id == connectionID, reconnectTask == nil, resumeTask == nil,
            let client
        else { return }
        pingTask?.cancel()
        pingTask = nil
        stallTask?.cancel()
        stallTask = nil
        disconnectedSince = .now
        resumeTask = Task { await resumeStream(client: client, connectionID: id) }
        publish(.connectionInterrupted(Self.connectionLostMessage))
        await record(
            category: "provider",
            name: "soniox_connection_interrupted",
            fields: [
                "message": error.localizedDescription,
                "bytes_sent": String(bytesSent),
            ]
        )
        if let transition = freshness.endStale(at: .now) {
            await recordStale(transition, reason: "connection_lost")
        }
    }

    /// Tries to rejoin the stream until Soniox would have given up on it, then falls back to
    /// a new stream.
    private func resumeStream(client: SonioxRealtimeClient, connectionID id: Int) async {
        let path = makePathObserver()
        defer { path.cancel() }
        let deadline = ContinuousClock.now + reconnectPolicy.resumeWindow
        var attempt = 0
        var reason = "window_elapsed"

        while !Task.isCancelled, !isStopping {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, await waitForSatisfiedPath(path, upTo: remaining) else { break }
            guard let url = await client.reconnectURL else {
                reason = "no_reconnect_url"
                break
            }
            attempt += 1
            await record(
                category: "provider",
                name: "soniox_resume_attempt",
                fields: ["attempt": String(attempt)]
            )
            let transport = makeTransport(url)
            let timeout = Task { [delay, reconnectPolicy] in
                try? await delay.sleep(reconnectPolicy.resumeAttemptTimeout)
                guard !Task.isCancelled else { return }
                // Fails the attempt's pending connect or receive. Not 1000: that would
                // end the stream we are trying to rejoin.
                await transport.close(code: .goingAway)
            }
            do {
                // A stop mid-attempt shouldn't wait out the attempt's timeout.
                let replayed = try await withTaskCancellationHandler {
                    try await client.resume(using: transport)
                } onCancel: {
                    Task { await transport.close(code: .goingAway) }
                }
                timeout.cancel()
                guard !Task.isCancelled, !isStopping, id == connectionID else { return }
                await streamResumed(client: client, connectionID: id, attempt: attempt, replayed: replayed)
                return
            } catch {
                timeout.cancel()
                guard !Task.isCancelled, !isStopping else { return }
                await record(
                    category: "provider",
                    name: "soniox_resume_failed",
                    fields: [
                        "attempt": String(attempt),
                        "message": error.localizedDescription,
                    ]
                )
                guard Self.mayResumeAgain(after: error) else {
                    reason = "refused"
                    break
                }
            }
        }
        guard !Task.isCancelled, !isStopping else { return }

        await record(
            category: "provider",
            name: "soniox_resume_abandoned",
            fields: ["attempts": String(attempt), "reason": reason]
        )
        resumeTask = nil
        await connectionLost(
            SonioxRealtimeClientError.transport("The Soniox stream could not be rejoined."),
            connectionID: id
        )
    }

    /// Whether a failed attempt to rejoin the stream is worth repeating: the network failing
    /// again is, Soniox telling us to start a new stream is not.
    nonisolated static func mayResumeAgain(after error: any Error) -> Bool {
        switch error as? SonioxRealtimeClientError {
        case .transport, .cancelled:
            return true
        case .provider(let providerError):
            return providerError.allowsAnotherReconnect
        default:
            return false
        }
    }

    /// False if the deadline passes first.
    private func waitForSatisfiedPath(_ path: any NetworkPathObserving, upTo limit: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { [delay] group in
            group.addTask {
                (try? await path.waitForSatisfiedPath()) != nil
            }
            group.addTask {
                try? await delay.sleep(limit)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    private func streamResumed(
        client: SonioxRealtimeClient,
        connectionID id: Int,
        attempt: Int,
        replayed: Int
    ) async {
        resumeTask = nil
        resumes += 1
        let outage = disconnectedSince.map { $0.duration(to: .now) } ?? .zero
        disconnectedTotal += outage
        disconnectedSince = nil
        startConnectionWatch(client: client, connectionID: id)
        publish(.connectionRestored)
        await record(
            category: "provider",
            name: "soniox_resumed",
            fields: [
                "attempt": String(attempt),
                "outage_ms": String(outage.milliseconds),
                "replayed_messages": String(replayed),
            ]
        )
    }

    private func giveUpReconnecting() async {
        guard let reconnectTask, !isStopping else { return }
        reconnectTask.cancel()
        await client?.cancel()
        client = nil
        await record(
            category: "provider",
            name: "soniox_reconnect_gave_up",
            fields: [
                "max_outage_seconds": String(reconnectPolicy.maxOutage.components.seconds)
            ]
        )
        publish(.failure(Self.reconnectGaveUpMessage))
    }

    // MARK: - Shutdown

    /// Shutting down cleanly means sending the empty text frame Soniox uses as end-of-stream
    /// and waiting for the server to flush its remaining tokens and close. That takes a
    /// couple of seconds, and a second stop arriving during it would find the client
    /// mid-finish and cancel the socket instead, throwing away those final tokens. So
    /// concurrent callers join the teardown already running rather than starting another.
    public func stop() async {
        if let stopTask {
            await stopTask.value
            return
        }

        let task = Task { await performStop() }
        stopTask = task
        await task.value
    }

    private func performStop() async {
        isStopping = true
        stopStartedAt = .now
        pingTask?.cancel()
        pingTask = nil
        stallTask?.cancel()
        stallTask = nil
        // Mid-reconnect there is no stream worth finishing; abandon the attempt. Stopping
        // never rejoins a dropped stream: the client is cancelled below, which ends it.
        reconnectTask?.cancel()
        resumeTask?.cancel()

        let watchdog = startShutdownWatchdog()
        defer { watchdog.cancel() }

        if let audioTask {
            await audioTask.value
        }
        audioTask = nil
        await reportSendWindowIfDue(force: true)
        if let reconnectTask {
            await reconnectTask.value
        }
        reconnectTask = nil
        if let resumeTask {
            await resumeTask.value
        }
        resumeTask = nil

        if let client {
            let state = await client.state
            if state == .streaming {
                do {
                    try await client.finish()
                } catch {
                    // A watchdog cancellation is our own doing, not a provider fault, and
                    // surfacing it would put an error caption on screen every time a stop
                    // timed out.
                    if !didForceShutdown {
                        publish(.failure(error.localizedDescription))
                    }
                    await client.cancel()
                }
            } else if state != .finished {
                await client.cancel()
            }
        }

        if let eventTask {
            await eventTask.value
        }
        eventTask = nil
        await recordRunCompleted()
        delivery.finish()
    }

    /// The run's totals, so comparing encodings needs one event per session rather than a
    /// replay of every window and update.
    private func recordRunCompleted() async {
        let now = ContinuousClock.now
        if let transition = freshness.endStale(at: now) {
            await recordStale(transition, reason: "stopped")
        }
        if let since = disconnectedSince {
            disconnectedTotal += since.duration(to: now)
            disconnectedSince = nil
        }
        let outcome: String
        if didReceiveFinished {
            outcome = "finished"
        } else if didForceShutdown {
            outcome = "finish_timeout"
        } else {
            outcome = "not_finished"
        }

        var fields = runSendTotals.fields()
        fields.merge(freshness.fields()) { _, new in new }
        fields.merge([
            "duration_ms": String(
                runStartedAt.map { $0.duration(to: now).milliseconds } ?? 0
            ),
            "encoding": encoder.encoding.rawValue,
            "requested_encoding": requestedEncoding.rawValue,
            "source_format": sourceFormat ?? "unknown",
            "connections": String(connectionsOpened),
            "reconnects": String(reconnects),
            "resumes": String(resumes),
            "disconnected_ms": String(disconnectedTotal.milliseconds),
            "bytes_total": String(bytesSent),
            "finish_outcome": outcome,
        ]) { _, new in new }
        await record(category: "provider", name: "run_completed", fields: fields)
    }

    /// Bounds the graceful shutdown.
    ///
    /// Nothing on the clean path is bounded on its own: `client.finish()` waits on the
    /// server's `finished` message, and `eventTask` ends only when the server closes the
    /// socket. A server that goes quiet would otherwise retain this retired provider
    /// indefinitely. CaptionSession lets this drain finish independently of a new capture.
    ///
    /// One watchdog covers every wait: cancelling the client closes the transport, which
    /// fails the pending finish and terminates the event stream. `audioTask` is cancelled
    /// directly because it waits on the capture frame stream, which the client knows nothing
    /// about.
    private func startShutdownWatchdog() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            try? await delay.sleep(gracefulShutdownTimeout)
            guard !Task.isCancelled else { return }

            didForceShutdown = true
            await record(
                category: "provider",
                name: "soniox_finish_timeout",
                fields: [
                    "timeout_seconds":
                        String(gracefulShutdownTimeout.components.seconds),
                    "bytes_sent": String(bytesSent),
                ]
            )
            audioTask?.cancel()
            await client?.cancel()
        }
    }
}

extension CapturedAudioFrame {
    fileprivate var duration: Duration {
        let sampleRate = buffer.format.sampleRate
        guard sampleRate > 0 else { return .zero }
        return .seconds(Double(buffer.frameLength) / sampleRate)
    }
}

extension Duration {
    fileprivate var milliseconds: Int64 {
        components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
    }
}
