import Foundation

/// Acts on a `ReplayLaunchLink` (issue #30): starts the replay, or explains the refusal.
///
/// A link opened with `open` has no way to answer, so a refusal is written beside the
/// recording as `replays/rejected-<request>.json`, where the script waiting on that request
/// finds it. That needs a request ID and a source folder that exists; diagnostics record
/// every refusal either way.
@MainActor
public enum ReplayLaunchHandler {
    public enum Outcome: Equatable, Sendable {
        case started
        case refused(String)
    }

    /// Refuses while any session is running or starting: a link never stops, restarts, or
    /// replaces what is already going.
    @discardableResult
    public static func handle(
        _ url: URL,
        session: CaptionSession,
        defaults: UserDefaults = .standard
    ) -> Outcome {
        let link: ReplayLaunchLink
        do {
            link = try ReplayLaunchLink(url: url)
        } catch {
            return refuse(error.reason, source: error.source, requestID: error.requestID, session: session)
        }
        guard session.canStartIfIdle else {
            return refuse(
                "a session is already running; stop it or wait for the current replay to finish",
                source: link.source, requestID: link.requestID, session: session)
        }
        do {
            let folder = try ReplayArchive.recordingFolder(for: link.source)
            let settings = link.applied(to: .load(from: defaults))
            try session.startReplay(of: folder, settings: settings, requestID: link.requestID)
        } catch {
            return refuse(error.localizedDescription, source: link.source, requestID: link.requestID, session: session)
        }
        Task { [diagnostics = session.diagnostics] in
            await diagnostics.record(
                category: "state", name: "replay_link_started",
                fields: ["request": link.requestID ?? "none", "recording": link.source.lastPathComponent])
        }
        return .started
    }

    private static func refuse(_ reason: String, source: URL?, requestID: String?, session: CaptionSession) -> Outcome {
        Task { [diagnostics = session.diagnostics] in
            await diagnostics.record(
                category: "error", name: "replay_link_refused",
                fields: ["request": requestID ?? "none", "reason": reason])
        }
        if let source, let requestID {
            try? ReplayLinkRefusal(requestID: requestID, reason: reason).write(beside: source)
        }
        return .refused(reason)
    }
}

/// `replays/rejected-<request>.json`.
struct ReplayLinkRefusal: Codable, Equatable, Sendable {
    var requestID: String
    var reason: String
    var refusedAt = AudioRecordingMetadata.timestamp(.now)

    /// A zip source's run folder is the folder it unzips to, so the refusal goes there.
    static func replaysFolder(for source: URL) -> URL {
        let folder = source.pathExtension.lowercased() == "zip" ? source.deletingPathExtension() : source
        return folder.appending(path: "replays", directoryHint: .isDirectory)
    }

    func write(beside source: URL) throws {
        let recordingFolder = Self.replaysFolder(for: source).deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: recordingFolder.path(percentEncoded: false), isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return }
        let folder = Self.replaysFolder(for: source)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: folder.appending(path: "rejected-\(requestID).json"), options: .atomic)
    }
}
