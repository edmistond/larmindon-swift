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

final class RecordingRetentionTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appending(path: "Retention-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    @discardableResult
    private func makeRecording(_ name: String, startedAt: Date, label: String? = nil) throws -> URL {
        let folder = directory.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var metadata = AudioRecordingMetadata(
            startedAt: AudioRecordingMetadata.timestamp(startedAt),
            appVersion: "1", appBuild: "1", device: "test", operatingSystem: "test",
            provider: "apple", encoding: "alac", voiceProcessingRequested: false,
            route: [:], microphone: [:]
        )
        metadata.label = label
        metadata.endedAt = metadata.startedAt
        try AudioRecordingMetadata.write(metadata, to: folder)
        return folder
    }

    private func names() -> Set<String> {
        Set(AudioRecordingLibrary.load(from: directory).map(\.name))
    }

    func testDefaultIsThreeDaysAndOnlyTheOffersAreAccepted() {
        let defaults = UserDefaults(suiteName: "RetentionTests-\(UUID().uuidString)")!
        XCTAssertEqual(RecordingRetention.load(from: defaults), .threeDays)
        defaults.set(30, forKey: "recordingRetentionDays")
        XCTAssertEqual(RecordingRetention.load(from: defaults), .thirtyDays)
        defaults.set(5, forKey: "recordingRetentionDays")
        XCTAssertEqual(RecordingRetention.load(from: defaults), .threeDays)
        XCTAssertEqual(RecordingRetention.allCases.map(\.days), [3, 7, 30])
    }

    func testOnlyUnlabeledRecordingsPastRetentionAreRemoved() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        try makeRecording("old", startedAt: now - 4 * day)
        try makeRecording("old labeled", startedAt: now - 40 * day, label: "VP pair A")
        try makeRecording("recent", startedAt: now - 2 * day)

        let removed = AudioRecordingLibrary.removeExpired(
            retention: .threeDays, now: now, excluding: nil, from: directory)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(names(), ["old labeled", "recent"])

        AudioRecordingLibrary.removeExpired(retention: .sevenDays, now: now + 10 * day, excluding: nil, from: directory)
        XCTAssertEqual(names(), ["old labeled"], "a label keeps a recording indefinitely")
    }

    func testTheRecordingBeingWrittenIsNeverRemoved() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let active = try makeRecording("active", startedAt: now - 100 * 86_400)
        AudioRecordingLibrary.removeExpired(retention: .threeDays, now: now, excluding: active, from: directory)
        XCTAssertEqual(names(), ["active"])
    }

    func testExpiryIsRetentionAfterTheStart() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try makeRecording("a", startedAt: start)
        try makeRecording("b", startedAt: start, label: "keep")
        let recordings = AudioRecordingLibrary.load(from: directory)
        let unlabeled = recordings.first { $0.name == "a" }!
        let labeled = recordings.first { $0.name == "b" }!
        XCTAssertEqual(
            unlabeled.expiresAt(retention: .sevenDays)?.timeIntervalSince(start) ?? 0,
            7 * 86_400,
            accuracy: 3_600
        )
        XCTAssertNil(labeled.expiresAt(retention: .sevenDays))
    }
}
