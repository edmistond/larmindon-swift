import Foundation

/// One saved recording folder, as the Recordings list shows it.
struct SavedRecording: Identifiable, Equatable, Sendable {
    let folder: URL
    /// Nil when `recording.json` is missing or unreadable.
    let metadata: AudioRecordingMetadata?
    let sizeBytes: Int64

    var id: URL { folder }

    /// Whether `other` names this recording's folder. URLs for the same directory can differ
    /// by a trailing slash, so compare standardized paths.
    func isFolder(_ other: URL?) -> Bool {
        guard let other else { return false }
        return Self.path(of: folder) == Self.path(of: other)
    }

    private static func path(of url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
    var name: String { folder.lastPathComponent }
    /// Never finished: the app stopped before the recording ended (or it is still running).
    var isIncomplete: Bool { metadata?.endedAt == nil }
    /// Labeled recordings are never deleted automatically.
    var isLabeled: Bool { metadata?.label != nil }
    /// When the recording started; the folder's creation date if the metadata is unreadable.
    let startedAt: Date?

    /// When an unlabeled recording is deleted automatically. Nil for a labeled one.
    func expiresAt(retention: RecordingRetention) -> Date? {
        guard !isLabeled, let startedAt else { return nil }
        return Calendar.current.date(byAdding: .day, value: retention.days, to: startedAt)
    }
}

/// Reads and changes the saved recordings under `AudioRecordingStore.directory`.
enum AudioRecordingLibrary {
    /// Newest first. Folder names start with the start time, so they sort by name.
    static func load(from directory: URL = AudioRecordingStore.directory) -> [SavedRecording] {
        let folders =
            (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        return
            folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { folder in
                let metadata = readMetadata(in: folder)
                return SavedRecording(
                    folder: folder,
                    metadata: metadata,
                    sizeBytes: size(of: folder),
                    startedAt: metadata.flatMap { AudioRecordingMetadata.date(fromTimestamp: $0.startedAt) }
                        ?? (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate)
                )
            }
            .sorted { $0.name > $1.name }
    }

    /// Deletes unlabeled recordings older than `retention`, never the one being written.
    /// Returns how many were removed.
    @discardableResult
    static func removeExpired(
        retention: RecordingRetention,
        now: Date = .now,
        excluding active: URL?,
        from directory: URL = AudioRecordingStore.directory
    ) -> Int {
        var removed = 0
        for recording in load(from: directory) where !recording.isFolder(active) {
            guard let expiresAt = recording.expiresAt(retention: retention), expiresAt <= now else { continue }
            if (try? delete(recording)) != nil { removed += 1 }
        }
        return removed
    }

    static func totalSize(of recordings: [SavedRecording]) -> Int64 {
        recordings.reduce(0) { $0 + $1.sizeBytes }
    }

    static func delete(_ recording: SavedRecording) throws {
        try FileManager.default.removeItem(at: recording.folder)
    }

    /// Sets or clears the label in `recording.json`. An empty label clears it.
    static func setLabel(_ label: String, for recording: SavedRecording) throws {
        guard var metadata = readMetadata(in: recording.folder) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.label = trimmed.isEmpty ? nil : trimmed
        try AudioRecordingMetadata.write(metadata, to: recording.folder)
    }

    /// One zip holding every file of the recording, for AirDrop and the share sheet.
    static func archive(_ recording: SavedRecording) throws -> URL {
        try FolderArchive.zip(recording.folder)
    }

    static func readMetadata(in folder: URL) -> AudioRecordingMetadata? {
        guard let data = try? Data(contentsOf: folder.appending(path: "recording.json")) else { return nil }
        return try? JSONDecoder().decode(AudioRecordingMetadata.self, from: data)
    }

    private static func size(of folder: URL) -> Int64 {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )) ?? []
        return files.reduce(0) { total, file in
            total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
}

/// Automatic cleanup of expired recordings, run at launch and whenever a recording starts.
/// No background timer, so it costs nothing while the app is idle.
public enum AudioRecordingCleanup {
    @MainActor
    public static func run(defaults: UserDefaults = .standard) async {
        let retention = RecordingRetention.load(from: defaults)
        let active = AudioRecordingStore.activeFolder
        await Task.detached(priority: .utility) {
            _ = AudioRecordingLibrary.removeExpired(retention: retention, excluding: active)
        }.value
    }
}
