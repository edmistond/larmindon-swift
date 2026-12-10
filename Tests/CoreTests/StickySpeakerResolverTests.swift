import XCTest
@testable import LarmindonKit

final class StickySpeakerResolverTests: XCTestCase {
    private let boundary: CGFloat = 100
    private let band: CGFloat = 30

    private func row(_ minY: CGFloat, _ maxY: CGFloat, _ speaker: String?, start: Bool) -> StickySpeakerRow {
        StickySpeakerRow(
            minY: minY, maxY: maxY, speaker: speaker.map { SpeakerKey(scope: 0, id: $0) }, isBlockStart: start)
    }

    private func resolve(_ rows: [StickySpeakerRow]) -> StickySpeakerState? {
        StickySpeakerResolver.resolve(rows: rows, boundary: boundary, bandHeight: band)
    }

    func testNoRowsShowsNothing() {
        XCTAssertNil(resolve([]))
    }

    func testTurnWhoseOwnLabelIsInViewIsNotPinned() {
        XCTAssertNil(resolve([row(124, 200, "1", start: true), row(200, 260, "1", start: false)]))
    }

    func testMidTurnLineAtTopPinsItsSpeaker() {
        let state = resolve([row(80, 160, "2", start: false), row(160, 220, "2", start: false)])
        XCTAssertEqual(state, StickySpeakerState(speaker: SpeakerKey(scope: 0, id: "2"), offset: 0))
    }

    func testTurnStartPartlyScrolledUnderIsPinned() {
        XCTAssertEqual(resolve([row(90, 170, "1", start: true)])?.speaker.id, "1")
    }

    func testRowsWhollyAboveTheBoundaryAreIgnored() {
        // A lazy stack keeps off-screen rows mounted; the one above the boundary is stale.
        let state = resolve([
            row(0, 60, "1", start: false), row(60, 100, "1", start: false), row(100, 180, "2", start: true),
        ])
        XCTAssertNil(state, "speaker 2's own label is at the top, so nothing is pinned")
    }

    func testNoSpeakerShowsNothing() {
        XCTAssertNil(resolve([row(80, 160, nil, start: false), row(160, 220, nil, start: false)]))
    }

    func testIncomingTurnPushesThePinnedLabelUp() {
        // Speaker 2's label reaches 10 pt into the band, so the band moves up by 10.
        let state = resolve([row(60, 120, "1", start: false), row(120, 200, "2", start: true)])
        XCTAssertEqual(state, StickySpeakerState(speaker: SpeakerKey(scope: 0, id: "1"), offset: -10))
    }

    func testDistantNextTurnDoesNotPush() {
        let state = resolve([row(60, 140, "1", start: false), row(140, 220, "2", start: true)])
        XCTAssertEqual(state?.offset, 0)
    }

    func testRowOrderDoesNotMatter() {
        let rows = [row(160, 220, "1", start: false), row(80, 160, "3", start: false)]
        XCTAssertEqual(resolve(rows)?.speaker.id, "3")
    }

    func testLabelSizeHasAFloor() {
        XCTAssertEqual(SpeakerLabel.fontSize(forCaptionSize: 35), 21, accuracy: 0.001)
        XCTAssertEqual(SpeakerLabel.fontSize(forCaptionSize: 20), 13)
        XCTAssertEqual(SpeakerLabel.title(for: "2"), "Speaker 2")
        XCTAssertEqual(SpeakerLabel.title(for: "2", name: "Dana"), "Dana")
    }
}
