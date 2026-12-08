import Foundation

/// Zips a folder for sharing, so AirDrop and the share sheet deliver it as one file with
/// everything inside. Used for diagnostics bundles and session recordings.
enum FolderArchive {
    /// Archives a directory using `NSFileCoordinator`'s `.forUploading` option, which hands
    /// back a temporary zip. The zip is copied somewhere stable before the closure returns,
    /// because the coordinator deletes its temporary copy immediately afterward.
    static func zip(_ directory: URL) throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent(directory.lastPathComponent)
            .appendingPathExtension("zip")

        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }

        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: directory,
            options: [.forUploading],
            error: &coordinatorError
        ) { temporaryZip in
            do {
                try FileManager.default.copyItem(at: temporaryZip, to: destination)
            } catch {
                copyError = error
            }
        }

        if let coordinatorError { throw coordinatorError }
        if let copyError { throw copyError }
        return destination
    }
}
