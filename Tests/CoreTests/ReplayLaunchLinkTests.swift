import XCTest
@testable import LarmindonKit

/// Issue #30: `larmindon://replay?…` starts a replay with per-run setting overrides.
final class ReplayLaunchLinkTests: XCTestCase {
    private func link(_ query: String) throws(ReplayLaunchLink.Failure) -> ReplayLaunchLink {
        try ReplayLaunchLink(url: URL(string: "larmindon://replay?\(query)")!)
    }

    private func failure(_ query: String) -> ReplayLaunchLink.Failure? {
        do {
            _ = try link(query)
            return nil
        } catch {
            return error
        }
    }

    func testMatchesOnlyReplayLinks() {
        XCTAssertTrue(ReplayLaunchLink.matches(URL(string: "larmindon://replay?source=/a")!))
        XCTAssertFalse(ReplayLaunchLink.matches(CaptionLaunchLink.url))
        XCTAssertFalse(ReplayLaunchLink.matches(URL(string: "https://replay/x")!))
    }

    func testSourceAloneOverridesNothing() throws {
        let parsed = try link("source=/tmp/My%20Recording&request=abc-123")
        XCTAssertEqual(parsed.source.path(percentEncoded: false), "/tmp/My Recording")
        XCTAssertEqual(parsed.requestID, "abc-123")

        var stored = SessionSettings()
        stored.provider = .soniox
        stored.processing.noiseReduction = .localVQE
        stored.soniox.audioEncoding = .opus
        XCTAssertEqual(parsed.applied(to: stored), stored)
    }

    func testEveryOverrideUsesItsStoredSpelling() throws {
        let parsed = try link(
            "source=/r&provider=soniox&noise=localvqe_small&chunk=256ms&encoding=flac"
                + "&opus_bit_rate=80000&flac_sample_rate=24000")
        let settings = parsed.applied(to: SessionSettings())

        XCTAssertEqual(settings.provider, .soniox)
        XCTAssertEqual(settings.processing.noiseReduction, .localVQESmall)
        XCTAssertEqual(settings.processing.localVQEChunk, .ms256)
        XCTAssertEqual(settings.soniox.audioEncoding, .flac)
        XCTAssertEqual(settings.soniox.opusBitRate, .kbps80)
        XCTAssertEqual(settings.soniox.flacSampleRate, .hz24000)
        XCTAssertEqual(try link("source=/r&provider=apple").provider, .appleSpeech)
        XCTAssertEqual(try link("source=/r&noise=off").noiseReduction, .off)
    }

    /// A typo must not quietly run a different configuration than the one asked for.
    func testUnknownOrInvalidValuesAreRefused() {
        XCTAssertNotNil(failure("source=/r&provider=server"), "stored raw value is not the provider name")
        XCTAssertNotNil(failure("source=/r&noise=vqe1.2"))
        XCTAssertNotNil(failure("source=/r&chunk=16"))
        XCTAssertNotNil(failure("source=/r&opus_bit_rate=64000"))
        XCTAssertNotNil(failure("source=/r&noise_reduction=off"))
        XCTAssertNotNil(failure("source=/r&noise=off&noise=localvqe"))
    }

    func testRefusalKeepsWhatItCouldReadForReporting() {
        let refused = failure("source=/r&request=run-1&noise=nope")
        XCTAssertEqual(refused?.source?.path(percentEncoded: false), "/r")
        XCTAssertEqual(refused?.requestID, "run-1")
        XCTAssertEqual(refused?.reason, "“nope” is not a valid noise")
    }

    func testSourceMustBeAnAbsolutePath() {
        XCTAssertEqual(failure("provider=apple")?.reason, "“source” is required")
        XCTAssertEqual(failure("source=relative/dir")?.reason, "“source” must be an absolute path")
    }

    /// The request ID becomes part of a file name.
    func testRequestIDCannotLeaveTheFolder() {
        XCTAssertNotNil(failure("source=/r&request=../../x"))
        XCTAssertNotNil(failure("source=/r&request=a%2Fb"))
        XCTAssertTrue(ReplayLaunchLink.isSafeRequestID("2C1F-abc_9"))
    }
}

@MainActor
final class ReplayLaunchHandlerTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appending(path: "ReplayLink-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func url(_ query: String) -> URL {
        var components = URLComponents()
        components.scheme = "larmindon"
        components.host = "replay"
        components.query = query
        return components.url!
    }

    private func refusal(_ requestID: String) throws -> ReplayLinkRefusal {
        let file = directory.appending(path: "replays/rejected-\(requestID).json")
        return try JSONDecoder().decode(ReplayLinkRefusal.self, from: Data(contentsOf: file))
    }

    /// The folder exists but holds no recording: refused, with the reason written beside it.
    func testRefusalIsWrittenBesideTheRecording() throws {
        let session = CaptionSession(diagnostics: DiagnosticRecorder(capacity: 50))
        let outcome = ReplayLaunchHandler.handle(
            url("source=\(directory.path(percentEncoded: false))&request=req-1"), session: session)

        guard case .refused(let reason) = outcome else { return XCTFail("expected a refusal") }
        XCTAssertEqual(try refusal("req-1").reason, reason)
        XCTAssertTrue(session.canStartIfIdle, "nothing started")
    }

    func testBadParameterIsAlsoReportedBesideTheRecording() throws {
        let session = CaptionSession(diagnostics: DiagnosticRecorder(capacity: 50))
        let outcome = ReplayLaunchHandler.handle(
            url("source=\(directory.path(percentEncoded: false))&request=req-2&chunk=1s"), session: session)

        XCTAssertEqual(outcome, .refused("“1s” is not a valid chunk"))
        XCTAssertEqual(try refusal("req-2").reason, "“1s” is not a valid chunk")
    }

    func testNoRequestIDMeansNothingIsWritten() {
        let session = CaptionSession(diagnostics: DiagnosticRecorder(capacity: 50))
        ReplayLaunchHandler.handle(url("source=\(directory.path(percentEncoded: false))"), session: session)

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "replays").path))
    }
}
