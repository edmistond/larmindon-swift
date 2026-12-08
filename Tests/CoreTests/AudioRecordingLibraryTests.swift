import XCTest
@testable import LarmindonKit

final class AudioRecordingLibraryTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appending(path: "RecordingLibrary-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    @discardableResult
    private func makeRecording(_ name: String, ended: Bool = true, audioBytes: Int = 1_000) throws -> URL {
        let folder = directory.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var metadata = AudioRecordingMetadata(
            startedAt: AudioRecordingMetadata.timestamp(.now),
            appVersion: "1", appBuild: "1", device: "test", operatingSystem: "test",
            provider: "soniox", encoding: "alac", voiceProcessingRequested: true,
            route: [:], microphone: [:]
        )
        if ended { metadata.endedAt = AudioRecordingMetadata.timestamp(.now) }
        try AudioRecordingMetadata.write(metadata, to: folder)
        try Data(count: audioBytes).write(to: folder.appending(path: "audio.caf"))
        try Data("{}\n".utf8).write(to: folder.appending(path: "captions.jsonl"))
        return folder
    }

    func testListsNewestFirstWithSizes() throws {
        try makeRecording("2026-12-08T10-00-00-000 apple")
        try makeRecording("2026-12-08T11-00-00-000 soniox", audioBytes: 5_000)
        let recordings = AudioRecordingLibrary.load(from: directory)
        XCTAssertEqual(
            recordings.map(\.name),
            ["2026-12-08T11-00-00-000 soniox", "2026-12-08T10-00-00-000 apple"]
        )
        XCTAssertGreaterThan(recordings[0].sizeBytes, 5_000)
        XCTAssertEqual(
            AudioRecordingLibrary.totalSize(of: recordings),
            recordings[0].sizeBytes + recordings[1].sizeBytes
        )
    }

    func testMissingDirectoryIsAnEmptyList() {
        XCTAssertTrue(AudioRecordingLibrary.load(from: directory).isEmpty)
    }

    func testUnfinishedRecordingIsMarkedIncomplete() throws {
        try makeRecording("a", ended: false)
        XCTAssertTrue(AudioRecordingLibrary.load(from: directory)[0].isIncomplete)
    }

    func testLabelIsSavedAndClearedInTheMetadata() throws {
        try makeRecording("a")
        var recording = AudioRecordingLibrary.load(from: directory)[0]
        try AudioRecordingLibrary.setLabel("  VP on, kitchen ", for: recording)
        recording = AudioRecordingLibrary.load(from: directory)[0]
        XCTAssertEqual(recording.metadata?.label, "VP on, kitchen")
        try AudioRecordingLibrary.setLabel("", for: recording)
        XCTAssertNil(AudioRecordingLibrary.load(from: directory)[0].metadata?.label)
    }

    func testDeleteRemovesTheWholeFolder() throws {
        let folder = try makeRecording("a")
        try AudioRecordingLibrary.delete(AudioRecordingLibrary.load(from: directory)[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
    }

    /// AirDrop must deliver every file of a recording, so sharing uses one zip of the folder.
    func testArchiveIsOneZipContainingEveryFile() throws {
        try makeRecording("2026-12-08T11-00-00-000 soniox")
        let recording = AudioRecordingLibrary.load(from: directory)[0]
        let zip = try AudioRecordingLibrary.archive(recording)
        defer { try? FileManager.default.removeItem(at: zip) }
        XCTAssertEqual(zip.pathExtension, "zip")
        XCTAssertEqual(zip.deletingPathExtension().lastPathComponent, recording.name)

        let listing = try Data(contentsOf: zip)
        for file in ["audio.caf", "captions.jsonl", "recording.json"] {
            XCTAssertNotNil(listing.range(of: Data(file.utf8)), "\(file) is in the zip")
        }
    }

    func testTimestampsRoundTrip() {
        let date = Date(timeIntervalSince1970: 1_796_747_854.642)
        let parsed = AudioRecordingMetadata.date(fromTimestamp: AudioRecordingMetadata.timestamp(date))
        XCTAssertEqual(parsed?.timeIntervalSince1970 ?? 0, date.timeIntervalSince1970, accuracy: 0.001)
    }
}
