import Foundation
import XCTest
@testable import LarmindonKit

/// Soniox stream reconnect (#12): a dropped connection rejoins the same stream, with the
/// newest token, the last response seen, and every message the server never got.
final class SonioxStreamResumeTests: XCTestCase {
    static let reconnectMessage =
        #"{"type":"reconnect","reconnect_token":"token-1","reconnect_url":"wss://stt-rt.soniox.com/transcribe-websocket?reconnect=true&r=abc"}"#

    private func makeClient(transport: FakeWebSocketTransport) -> SonioxRealtimeClient {
        SonioxRealtimeClient(
            configuration: SonioxRealtimeConfiguration(apiKey: "test-api-key", reconnectEnabled: true),
            transport: transport
        )
    }

    func testConfigurationAsksForReconnectOnlyWhenEnabled() throws {
        func json(_ configuration: SonioxRealtimeConfiguration) throws -> [String: Any] {
            let data = try JSONEncoder().encode(configuration)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertNil(try json(SonioxRealtimeConfiguration(apiKey: "k"))["enable_reconnect"])
        XCTAssertEqual(
            try json(SonioxRealtimeConfiguration(apiKey: "k", reconnectEnabled: true))["enable_reconnect"] as? Bool,
            true
        )
    }

    func testOutboundLogNumbersFromOneAndForgetsWhatIsAcknowledged() {
        var log = SonioxOutboundLog()
        for byte in UInt8(1)...4 { log.append(.binary(Data([byte]))) }
        XCTAssertEqual(log.sentCount, 4)
        XCTAssertEqual(log.message(number: 1), .binary(Data([1])))

        log.acknowledge(through: 2)
        XCTAssertNil(log.message(number: 2))
        XCTAssertEqual(log.message(number: 3), .binary(Data([3])))
        XCTAssertEqual(log.unacknowledgedCount, 2)

        log.acknowledge(through: 1)  // older acknowledgement: nothing changes
        XCTAssertEqual(log.unacknowledgedCount, 2)
        log.acknowledge(through: 99)
        XCTAssertEqual(log.unacknowledgedCount, 0)
        log.append(.text(""))
        XCTAssertEqual(log.message(number: 5), .text(""))
    }

    func testOutboundLogStaysBoundedAndRefusesAReplayItCannotComplete() {
        var log = SonioxOutboundLog(byteLimit: 10)
        for _ in 0..<5 { log.append(.binary(Data(count: 4))) }
        XCTAssertEqual(log.sentCount, 5)
        XCTAssertEqual(log.unacknowledgedCount, 2)
        XCTAssertNil(log.message(number: 3))
        XCTAssertNotNil(log.message(number: 4))
        XCTAssertFalse(log.canReplay(after: 2), "message 3 is gone")
        XCTAssertTrue(log.canReplay(after: 3))
        XCTAssertFalse(SonioxTranscriptionSource.mayResumeAgain(after: SonioxRealtimeClientError.resumeUnavailable("")))
    }

    func testDroppedConnectionRejoinsTheStreamAndResendsWhatTheServerMissed() async throws {
        let first = FakeWebSocketTransport()
        let second = FakeWebSocketTransport()
        let client = makeClient(transport: first)
        let stream = try await client.start()
        var events = stream.makeAsyncIterator()

        await first.enqueue(.text(Self.reconnectMessage))
        await first.enqueue(.text(#"{"seq":1,"tokens":[{"text":"Hi","is_final":true}]}"#))
        let firstUpdate = try await events.next()
        guard case .transcript = firstUpdate else { return XCTFail("Expected a transcript") }
        let isResumable = await client.isResumable
        XCTAssertTrue(isResumable)

        for byte in UInt8(1)...3 { try await client.sendAudio(Data([byte])) }
        await first.dropConnection()
        let interrupted = try await events.next()
        guard case .interrupted = interrupted else {
            return XCTFail("Expected an interruption, got \(String(describing: interrupted))")
        }
        let closes = await first.closeCodes
        XCTAssertEqual(closes, [.goingAway], "1000 would end the stream we want back")

        // Capture keeps going while the connection is down: held, not an error.
        try await client.sendAudio(Data([4]))
        let reconnectURL = await client.reconnectURL
        XCTAssertEqual(reconnectURL?.absoluteString.contains("reconnect=true"), true)

        // The server had messages 1 and 2 (frames 1 and 2).
        await second.enqueue(.text(#"{"type":"reconnected","reconnect_token":"token-2","last_request":2}"#))
        let replayed = try await client.resume(using: second)
        XCTAssertEqual(replayed, 2)
        await second.waitForBinaryMessageCount(2)

        let headers = await second.connectionHeaders
        XCTAssertEqual(headers, ["Authorization": "Bearer test-api-key"])
        let requestMessages = await second.sentTextMessages
        let request = try XCTUnwrap(requestMessages.first)
        let requestJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any]
        )
        XCTAssertEqual(requestJSON["type"] as? String, "reconnect")
        XCTAssertEqual(requestJSON["reconnect_token"] as? String, "token-1")
        XCTAssertEqual(requestJSON["last_seq"] as? Int, 1)
        let resent = await second.sentBinaryMessages
        XCTAssertEqual(resent, [Data([3]), Data([4])])

        // A repeat of a response already delivered is dropped; the next one comes through.
        await second.enqueue(.text(#"{"seq":1,"tokens":[{"text":"Hi","is_final":true}]}"#))
        await second.enqueue(.text(#"{"seq":2,"tokens":[{"text":" there","is_final":true}]}"#))
        let next = try await events.next()
        guard case .transcript(let update) = next else { return XCTFail("Expected a transcript") }
        XCTAssertEqual(update.newlyFinalizedText, " there")

        // New audio goes straight out again.
        try await client.sendAudio(Data([5]))
        let afterResume = await second.sentBinaryMessages
        XCTAssertEqual(afterResume.last, Data([5]))
        let state = await client.state
        XCTAssertEqual(state, .streaming)

        await client.cancel()
        let finalCloses = await second.closeCodes
        XCTAssertEqual(finalCloses.last, .normalClosure, "a deliberate cancel ends the stream")
    }

    /// Stop can land while missed audio is still going out again: the end-of-audio signal
    /// must follow that audio, not jump ahead of it or fail.
    func testFinishDuringReplayQueuesBehindTheReplayedAudio() async throws {
        let first = FakeWebSocketTransport()
        let second = FakeWebSocketTransport()
        let client = makeClient(transport: first)
        let stream = try await client.start()
        var events = stream.makeAsyncIterator()
        await first.enqueue(.text(Self.reconnectMessage))
        await first.enqueue(.text(#"{"seq":1,"tokens":[]}"#))
        _ = try await events.next()
        try await client.sendAudio(Data([1]))
        try await client.sendAudio(Data([2]))
        await first.dropConnection()
        _ = try await events.next()

        let gate = AsyncGate()
        await second.pauseBinary(on: gate)
        await second.enqueue(.text(#"{"type":"reconnected","reconnect_token":"token-2","last_request":0}"#))
        let resume = Task { try await client.resume(using: second) }
        await gate.waitUntilEntered()
        let finish = Task { try await client.finish() }
        // Hold the replay until Stop has registered, or the replay may finish first and
        // the signal go out directly (also correct, but not what this test is about).
        while await client.state != .finishing { await Task.yield() }
        await gate.release()
        await second.waitForTextMessageCount(2)

        let binary = await second.sentBinaryMessages
        XCTAssertEqual(binary, [Data([1]), Data([2])])
        let text = await second.sentTextMessages
        XCTAssertEqual(text.last, "")
        let replayed = try await resume.value
        XCTAssertEqual(replayed, 3)

        await second.enqueue(.text(#"{"seq":2,"tokens":[],"finished":true}"#))
        try await finish.value
        let state = await client.state
        XCTAssertEqual(state, .finished)
    }

    func testPongReleasesMessagesTheServerConfirmed() async throws {
        let first = FakeWebSocketTransport()
        let second = FakeWebSocketTransport()
        let client = makeClient(transport: first)
        let stream = try await client.start()
        var events = stream.makeAsyncIterator()
        await first.enqueue(.text(Self.reconnectMessage))

        try await client.sendAudio(Data([1]))
        try await client.sendAudio(Data([2]))
        try await client.sendPing()
        let pingMessages = await first.sentTextMessages
        let ping = try XCTUnwrap(pingMessages.last)
        XCTAssertEqual(ping, #"{"type":"ping","id":1}"#)
        await first.enqueue(.text(#"{"type":"pong","id":1}"#))
        let heartbeat = try await events.next()
        XCTAssertEqual(heartbeat, .heartbeat)

        try await client.sendAudio(Data([3]))
        await first.dropConnection()
        _ = try await events.next()

        // The server claims only message 1; message 2 was already released by the pong,
        // so only 3 is left to resend.
        await second.enqueue(.text(#"{"type":"reconnected","reconnect_token":"token-2","last_request":2}"#))
        let replayed = try await client.resume(using: second)
        XCTAssertEqual(replayed, 1)
        let resent = await second.sentBinaryMessages
        XCTAssertEqual(resent, [Data([3])])
        await client.cancel()
    }

    func testRefusedResumeLeavesTheStreamInterruptedAndSaysWhetherToRetry() async throws {
        let first = FakeWebSocketTransport()
        let second = FakeWebSocketTransport()
        let client = makeClient(transport: first)
        let stream = try await client.start()
        var events = stream.makeAsyncIterator()
        await first.enqueue(.text(Self.reconnectMessage))
        // Once a transcript is through, the reconnect message ahead of it has been read.
        await first.enqueue(.text(#"{"seq":1,"tokens":[]}"#))
        _ = try await events.next()
        try await client.sendAudio(Data([1]))
        await first.dropConnection()
        _ = try await events.next()

        await second.enqueue(
            .text(
                #"{"tokens":[],"error_code":400,"error_type":"reconnect_failed","error_message":"The stream has ended. Start a new stream."}"#
            )
        )
        do {
            try await client.resume(using: second)
            XCTFail("The refusal must surface")
        } catch {
            XCTAssertFalse(SonioxTranscriptionSource.mayResumeAgain(after: error))
        }
        let state = await client.state
        XCTAssertEqual(state, .interrupted)
        let closes = await second.closeCodes
        XCTAssertEqual(closes, [.goingAway])

        XCTAssertTrue(
            SonioxTranscriptionSource.mayResumeAgain(
                after: SonioxRealtimeClientError.provider(
                    SonioxProviderError(
                        code: 400, type: "reconnect_failed",
                        message: "The reconnect token was already used. Reconnect with the newest token.",
                        moreInfo: nil, requestID: nil)
                )
            )
        )
        XCTAssertTrue(SonioxTranscriptionSource.mayResumeAgain(after: SonioxRealtimeClientError.transport("lost")))
        await client.cancel()
    }

    /// Without a token there is nothing to rejoin: a drop fails the stream as before, and
    /// the source falls back to a new one.
    func testDropBeforeAnyReconnectTokenFailsTheStream() async throws {
        let transport = FakeWebSocketTransport()
        let client = makeClient(transport: transport)
        let stream = try await client.start()
        var events = stream.makeAsyncIterator()
        await transport.dropConnection()
        do {
            _ = try await events.next()
            XCTFail("The drop must end the stream")
        } catch {}
        let state = await client.state
        XCTAssertEqual(state, .failed)
    }
}
