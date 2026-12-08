import Foundation

/// One saved recording folder, as the Recordings list shows it.
struct SavedRecording: Identifiable, Equatable, Sendable {
    let folder: URL
    /// Nil when `recording.json` is missing or unreadable.
    let metadata: AudioRecordingMetadata?
    let sizeBytes: Int64

    var id: URL { folder }
    var name: String { folder.lastPathComponent }
    /// Never finished: the app stopped before the recording ended (or it is still running).
    var isIncomplete: Bool { metadata?.endedAt == nil }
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
            .map { SavedRecording(folder: $0, metadata: readMetadata(in: $0), sizeBytes: size(of: $0)) }
            .sorted { $0.name > $1.name }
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
