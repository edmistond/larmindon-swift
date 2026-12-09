#if os(iOS)
import Observation
import SwiftUI
import UIKit
import XCTest
@testable import LarmindonKit

/// Exercise the real SwiftUI/UIScrollView layout as partial captions arrive. Policy
/// tests cover gesture intent; these catch mismatches between that policy and layout.
@MainActor
final class CaptionDisplayLayoutTests: XCTestCase {
    @Observable
    final class Fixture {
        var finalized: [TranscriptChunk] = []
        var volatile: [VolatileCaption] = []
        var height: CGFloat = 560
        var fontSize: Double = 38
        let probe = CaptionRenderProbe()
    }

    private struct FixtureView: View {
        let fixture: Fixture

        var body: some View {
            CaptionDisplayView(
                finalizedChunks: fixture.finalized,
                volatileCaptions: fixture.volatile,
                fontSize: fixture.fontSize
            )
            .frame(height: fixture.height)
            .frame(maxHeight: .infinity, alignment: .top)
            .environment(\.captionRenderProbe, fixture.probe)
        }
    }

    private final class QuietSource: TranscriptionSource {
        let name = "Layout fixture"
        let results: AsyncStream<CaptionResult>
        let continuation: AsyncStream<CaptionResult>.Continuation
        let levelUpdates = AsyncStream<AudioLevelSnapshot> { $0.finish() }

        init() { (results, continuation) = AsyncStream.makeStream() }
        func start() async throws {}
        func stop() async {}
    }

    func testErrorBannerChangesRealViewportWithoutReplacingScrollView() async throws {
        let session = CaptionSession(selectedSourceKind: .fake)
        let source = QuietSource()
        session.sourceFactory = { _, _ in source }
        session.store.appendFinalized("A short caption stays at the top.")
        let window = try hostContent(LarmindonRootView(session: session))
        defer { window.isHidden = true }
        await settle()
        session.start()
        await settle()
        XCTAssertNil(session.lastError)
        let scroll = try XCTUnwrap(findScrollView(in: window))
        let originalHeight = scroll.bounds.height
        let originalViewportHeight = viewportHeight(scroll)
        let originalTop = scroll.convert(scroll.bounds, to: window).minY + scroll.adjustedContentInset.top
        let originalInsets = scroll.adjustedContentInset
        assertAtTop(scroll)

        source.continuation.yield(.failure("An example provider error for the layout test."))
        await settle()
        XCTAssertNotNil(session.lastError)
        XCTAssertTrue(findScrollView(in: window) === scroll)
        XCTAssertLessThan(scroll.bounds.height, originalHeight)
        // UIKit can remove its navigation-bar inset when the banner moves the scroll
        // view away from that edge. Compare the usable viewport, not raw insets.
        XCTAssertLessThan(viewportHeight(scroll), originalViewportHeight)
        XCTAssertGreaterThan(
            scroll.convert(scroll.bounds, to: window).minY + scroll.adjustedContentInset.top, originalTop)
        assertAtTop(scroll)

        session.sourceFactory = { _, _ in QuietSource() }
        session.start()
        await settle()
        XCTAssertNil(session.lastError)
        XCTAssertTrue(findScrollView(in: window) === scroll)
        XCTAssertEqual(scroll.bounds.height, originalHeight, accuracy: 1)
        XCTAssertEqual(scroll.adjustedContentInset, originalInsets)
        assertAtTop(scroll)
        await session.stop()
    }

    func testStreamingShortTextAndFinalizationStayAtTop() async throws {
        let fixture = Fixture()
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))

        for text in [
            "I th", "I think you", "I think you can read",
            "I think you can read for another 5 minutes",
            "I think you can read for another 5 minutes along, then it's time to go upstairs.",
        ] {
            fixture.volatile = [VolatileCaption(text: text, speakerID: "1")]
            await settle()
            XCTAssertLessThan(scroll.contentSize.height, viewportHeight(scroll))
            assertAtTop(scroll)
        }

        fixture.finalized = [TranscriptChunk(text: fixture.volatile[0].text, speakerID: "1")]
        fixture.volatile = [VolatileCaption(text: "So you're reading a book again, huh?", speakerID: "1")]
        await settle()
        XCTAssertLessThan(scroll.contentSize.height, viewportHeight(scroll))
        assertAtTop(scroll)
    }

    func testOverflowFollowsBottomThenShrinkAndClearReturnToTop() async throws {
        let fixture = Fixture()
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))

        for index in 0..<12 {
            fixture.finalized.append(
                TranscriptChunk(
                    text: "Caption \(index). Another sentence in the conversation.", speakerID: "1"
                ))
            await settle()
            if scroll.contentSize.height > viewportHeight(scroll) + 1 {
                assertAtBottom(scroll)
            } else {
                assertAtTop(scroll)
            }
        }
        XCTAssertGreaterThan(scroll.contentSize.height, viewportHeight(scroll))

        // Rapid replacements must leave the latest layout at the end.
        for index in 0..<20 {
            fixture.volatile = [VolatileCaption(text: String(repeating: "Growing tail \(index). ", count: index + 1))]
        }
        await settle()
        assertAtBottom(scroll)

        fixture.finalized = []
        fixture.volatile = [VolatileCaption(text: "Short corrected result.")]
        await settle()
        XCTAssertLessThan(scroll.contentSize.height, viewportHeight(scroll))
        assertAtTop(scroll)

        fixture.volatile = []
        await settle()
        assertAtTop(scroll)
        fixture.volatile = [VolatileCaption(text: "Starting again.")]
        await settle()
        assertAtTop(scroll)
    }

    func testViewportAndFontChangesReevaluateOverflow() async throws {
        let fixture = Fixture()
        let window = try host(fixture)
        defer { window.isHidden = true }
        fixture.volatile = [VolatileCaption(text: String(repeating: "Another caption sentence. ", count: 4))]
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))
        XCTAssertLessThan(scroll.contentSize.height, viewportHeight(scroll))
        assertAtTop(scroll)

        // The same caption view can shrink for an error banner or landscape controls.
        fixture.height = 180
        await settle()
        XCTAssertGreaterThan(scroll.contentSize.height, viewportHeight(scroll))
        assertAtBottom(scroll)
        fixture.height = 560
        await settle()
        assertAtTop(scroll)

        fixture.fontSize = 72
        await settle()
        XCTAssertGreaterThan(scroll.contentSize.height, viewportHeight(scroll))
        assertAtBottom(scroll)
        fixture.fontSize = 20
        await settle()
        assertAtTop(scroll)
    }

    func testVolatileUpdatesDoNotRebuildFinalizedRows() async throws {
        let fixture = Fixture()
        fixture.finalized = (0..<40).map {
            TranscriptChunk(text: "Finalized caption \($0) in a long meeting.", speakerID: "1")
        }
        fixture.volatile = [VolatileCaption(text: "Partial", speakerID: "1")]
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))
        assertAtBottom(scroll)

        fixture.probe.finalizedListBodies = 0
        fixture.probe.rowBodies = 0
        for text in ["Partial caption", "Partial caption grows", "Partial caption grows longer"] {
            fixture.volatile = [VolatileCaption(text: text, speakerID: "1")]
            await settle()
        }
        XCTAssertEqual(fixture.probe.finalizedListBodies, 0, "a partial update re-ran the finalized list")
        // Only the one volatile row re-renders per update.
        XCTAssertLessThanOrEqual(fixture.probe.rowBodies, 3)
        assertAtBottom(scroll)

        // A new speaker in the tail changes how the last finalized line ends.
        fixture.volatile = [VolatileCaption(text: "Someone else", speakerID: "2")]
        await settle()
        XCTAssertGreaterThan(fixture.probe.finalizedListBodies, 0)

        fixture.probe.finalizedListBodies = 0
        fixture.finalized.append(TranscriptChunk(text: "Someone else finished.", speakerID: "2"))
        fixture.volatile = []
        await settle()
        XCTAssertGreaterThan(fixture.probe.finalizedListBodies, 0)
        assertAtBottom(scroll)
    }

    func testLongTranscriptRendersOnlyVisibleRows() async throws {
        let fixture = Fixture()
        fixture.finalized = (0..<3_000).map {
            TranscriptChunk(text: "Line \($0) of a three-hour meeting transcript.", speakerID: $0 % 7 == 0 ? "2" : "1")
        }
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))
        assertAtBottom(scroll)
        XCTAssertLessThan(fixture.probe.rowBodies, 300, "the finalized list stopped being lazy")
    }

    func testPinnedSpeakerShowsOnlyOnceTheTurnLabelScrollsOff() async throws {
        let fixture = Fixture()
        fixture.finalized = [TranscriptChunk(text: "Short opening line.", speakerID: "3")]
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        XCTAssertNil(fixture.probe.stickySpeakerID, "the turn's own label is in view")

        fixture.finalized += (0..<120).map {
            TranscriptChunk(text: "Line \($0) from the same long turn.", speakerID: "3")
        }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))
        assertAtBottom(scroll)
        XCTAssertEqual(fixture.probe.stickySpeakerID, "3")
    }

    func testNoSpeakersMeansNoPinnedLabel() async throws {
        let fixture = Fixture()
        fixture.finalized = (0..<120).map { TranscriptChunk(text: "On-device line \($0).") }
        let window = try host(fixture)
        defer { window.isHidden = true }
        await settle()
        let scroll = try XCTUnwrap(findScrollView(in: window))
        assertAtBottom(scroll)
        XCTAssertNil(fixture.probe.stickySpeakerID)
    }

    private func host(_ fixture: Fixture) throws -> UIWindow {
        try hostContent(FixtureView(fixture: fixture))
    }

    private func hostContent<Content: View>(_ content: Content) throws -> UIWindow {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "Layout tests require a connected window scene from the app host."
        )
        let window = UIWindow(windowScene: scene)
        // Keep text wrapping stable across simulator screen sizes.
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        window.rootViewController = UIHostingController(rootView: content)
        window.makeKeyAndVisible()
        return window
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    private func findScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findScrollView(in: $0) }.first
    }

    private func viewportHeight(_ scroll: UIScrollView) -> CGFloat {
        scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom
    }

    private func assertAtTop(_ scroll: UIScrollView, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(scroll.contentOffset.y + scroll.adjustedContentInset.top, 0, accuracy: 1, file: file, line: line)
    }

    private func assertAtBottom(_ scroll: UIScrollView, file: StaticString = #filePath, line: UInt = #line) {
        let expected = max(
            -scroll.adjustedContentInset.top,
            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
        XCTAssertEqual(scroll.contentOffset.y, expected, accuracy: 1, file: file, line: line)
    }
}
#endif
