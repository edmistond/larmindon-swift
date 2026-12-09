import Foundation
import XCTest
@testable import LarmindonKit

/// The table in `plans/soniox-profanity-filter-plan.md`, plus sequence tests through the
/// Soniox accumulator: every published preview and final, not just the end state.
final class ProfanityFilterTests: XCTestCase {
    private let filter = ProfanityFilter()

    func testMasksWholeWordsKeepingPunctuationAndCase() {
        XCTAssertEqual(filter.filter("Oh shit."), "Oh ****.")
        XCTAssertEqual(filter.filter("SHIT, that's FUCKING great!"), "****, that's **** great!")
        XCTAssertEqual(filter.filter("What a bullshit excuse"), "What a **** excuse")
        XCTAssertEqual(filter.filter("\"Bastard,\" she said."), "\"****,\" she said.")
        XCTAssertEqual(filter.filter("He's fuckin' late"), "He's ****' late")
    }

    func testSupportedSpacedFormsAreMaskedWhole() {
        XCTAssertEqual(filter.filter("Oh sh it."), "Oh ****.")
        XCTAssertEqual(filter.filter("total bull shit"), "total ****")
    }

    func testInnocentTextIsLeftAlone() {
        for text in [
            "wash it", "wash it thoroughly", "sh item", "assistance", "Scunthorpe",
            "a hole in the road", "Dick Smith", "the cocktail", "shitake", "class assignment",
            "Sh. It is late.", "shell it",
        ] {
            XCTAssertEqual(filter.filter(text), text, text)
        }
    }

    func testPhraseNeverCrossesPunctuationOrLines() {
        XCTAssertEqual(filter.filter("sh, it"), "sh, it")
        XCTAssertEqual(filter.filter("sh\nit"), "sh\nit")
    }

    // MARK: - Through the accumulator

    private func tokens(_ pieces: [(String, Bool)], speaker: String = "1") throws -> [SonioxToken] {
        let json =
            "["
            + pieces.map { text, isFinal in
                let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
                return #"{"text":"\#(escaped)","is_final":\#(isFinal),"speaker":"\#(speaker)"}"#
            }.joined(separator: ",") + "]"
        return try JSONDecoder().decode([SonioxToken].self, from: Data(json.utf8))
    }

    func testWordSplitAcrossFinalAndNonFinalIsMaskedInThePreview() throws {
        var accumulator = SonioxSentenceAccumulator(filter: filter)
        XCTAssertEqual(accumulator.consume(finalizedTokens: try tokens([("Oh", true), (" sh", true)])), [])
        // Only a fragment so far: fragments may show.
        XCTAssertEqual(accumulator.preview(nonFinalTokens: []), [CaptionSegment(text: "Oh sh", speakerID: "1")])
        XCTAssertEqual(
            accumulator.preview(nonFinalTokens: try tokens([("it", false)])),
            [CaptionSegment(text: "Oh ****", speakerID: "1")]
        )
        XCTAssertEqual(
            accumulator.consume(finalizedTokens: try tokens([("it", true), (".", true)])),
            [CaptionSegment(text: "Oh ****.", speakerID: "1")]
        )
    }

    func testMaskDisappearsWhenTheHypothesisIsRevised() throws {
        var accumulator = SonioxSentenceAccumulator(filter: filter)
        _ = accumulator.consume(finalizedTokens: try tokens([("I", true), (" sh", true)]))
        XCTAssertEqual(
            accumulator.preview(nonFinalTokens: try tokens([("it", false)])),
            [CaptionSegment(text: "I ****", speakerID: "1")]
        )
        XCTAssertEqual(
            accumulator.preview(nonFinalTokens: try tokens([("ipped", false), (" it", false)])),
            [CaptionSegment(text: "I shipped it", speakerID: "1")]
        )
    }

    func testFlushPathsAreFilteredToo() throws {
        var accumulator = SonioxSentenceAccumulator(filter: filter)
        _ = accumulator.consume(finalizedTokens: try tokens([("Damn", true), (" bastards", true)]))
        XCTAssertEqual(accumulator.finish(), [CaptionSegment(text: "Damn ****", speakerID: "1")])
    }

    func testNoFilterLeavesTextUnchanged() throws {
        var accumulator = SonioxSentenceAccumulator()
        XCTAssertEqual(
            accumulator.consume(finalizedTokens: try tokens([("Oh", true), (" shit", true), (".", true)])),
            [CaptionSegment(text: "Oh shit.", speakerID: "1")]
        )
    }

    /// A speaker change splits the line, so words from two people never form a phrase.
    func testPhraseDoesNotSpanSpeakers() throws {
        var accumulator = SonioxSentenceAccumulator(filter: filter)
        _ = accumulator.consume(finalizedTokens: try tokens([("Go", true), (" sh", true)], speaker: "1"))
        XCTAssertEqual(
            accumulator.preview(nonFinalTokens: try tokens([(" it", false)], speaker: "2")),
            [CaptionSegment(text: "Go sh", speakerID: "1"), CaptionSegment(text: "it", speakerID: "2")]
        )
    }

    // MARK: - End to end

    @MainActor
    func testSonioxSourcePublishesOnlyFilteredText() async throws {
        let transport = FakeWebSocketTransport()
        let source = SonioxTranscriptionSource(
            apiKey: "test-key",
            diagnostics: DiagnosticRecorder(capacity: 50),
            transport: transport,
            profanityFilterEnabled: true
        )
        let (frames, frameContinuation) = AsyncStream<CapturedAudioFrame>.makeStream()
        try await source.start(audioFrames: frames)

        await transport.enqueue(
            .text(#"{"tokens":[{"text":"What","is_final":true},{"text":" the","is_final":false}]}"#))
        await transport.enqueue(
            .text(#"{"tokens":[{"text":" the","is_final":true},{"text":" fuck","is_final":false}]}"#)
        )
        await transport.enqueue(.text(#"{"tokens":[{"text":" fuck","is_final":true},{"text":"?","is_final":true}]}"#))
        frameContinuation.finish()
        let stop = Task { await source.stop() }
        await transport.waitForTextMessageCount(2)
        await transport.enqueue(.text(#"{"tokens":[],"finished":true}"#))
        await stop.value

        var texts: [String] = []
        for await result in source.results {
            switch result {
            case .finalizedSegments(let segments), .volatileSegments(let segments):
                texts += segments.map(\.text)
            default:
                break
            }
        }
        XCTAssertTrue(texts.contains("What the ****?"), "\(texts)")
        XCTAssertFalse(texts.contains { $0.lowercased().contains("fuck") }, "\(texts)")
    }
}
