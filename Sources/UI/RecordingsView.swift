import SwiftUI

#if os(macOS)
import AppKit
#endif

/// Saved session recordings (plan 04D): browse, label, share, and delete them.
struct RecordingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var recordings: [SavedRecording] = []
    @State private var pendingDeletion: SavedRecording?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if recordings.isEmpty {
                    ContentUnavailableView(
                        "No Recordings",
                        systemImage: "waveform",
                        description: Text("Turn on Save session audio, then start captions.")
                    )
                } else {
                    Section {
                        ForEach(recordings) { recording in
                            NavigationLink(value: recording.folder) {
                                RecordingRow(recording: recording)
                            }
                            .swipeActions {
                                if !recording.isActive {
                                    Button(role: .destructive) {
                                        pendingDeletion = recording
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(summary)
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
            .navigationTitle("Recordings")
            .navigationDestination(for: URL.self) { folder in
                RecordingDetailView(folder: folder, onChange: reload)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete this recording?",
                isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                titleVisibility: .visible,
                presenting: pendingDeletion
            ) { recording in
                Button("Delete", role: .destructive) { delete(recording) }
            } message: { recording in
                Text("\(recording.title). Its audio, captions, and details are removed from this device.")
            }
            .task {
                await AudioRecordingCleanup.run()
                reload()
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private var summary: String {
        let count = recordings.count == 1 ? "1 recording" : "\(recordings.count) recordings"
        let size = ByteCountFormatter.string(
            fromByteCount: AudioRecordingLibrary.totalSize(of: recordings),
            countStyle: .file
        )
        return "\(count) · \(size)"
    }

    private func reload() {
        recordings = AudioRecordingLibrary.load()
    }

    private func delete(_ recording: SavedRecording) {
        do {
            try AudioRecordingLibrary.delete(recording)
            errorMessage = nil
        } catch {
            errorMessage = "Couldn’t delete: \(error.localizedDescription)"
        }
        reload()
    }
}

private struct RecordingRow: View {
    let recording: SavedRecording

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(recording.title)
            if let label = recording.metadata?.label {
                Text(label).font(.subheadline)
            }
            Text(recording.details)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct RecordingDetailView: View {
    let folder: URL
    let onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var recording: SavedRecording?
    @State private var label = ""
    @State private var archiveURL: URL?
    @State private var isPreparing = false
    @State private var isConfirmingDeletion = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            if let recording {
                Section {
                    TextField("For example, “VP on, kitchen”", text: $label)
                        .onSubmit(saveLabel)
                        .disabled(recording.isActive || recording.metadata == nil)
                } header: {
                    Text("Label")
                } footer: {
                    Text("Labeled recordings are kept until you delete them.")
                }
                Section("Details") {
                    ForEach(recording.detailRows, id: \.0) { name, value in
                        LabeledContent(name, value: value)
                    }
                }
                Section {
                    shareControls(recording)
                    Button("Delete Recording", role: .destructive) { isConfirmingDeletion = true }
                        .disabled(recording.isActive)
                } footer: {
                    if recording.isActive {
                        Text("Still recording. Stop captions to share or delete it.")
                    }
                }
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
        }
        .navigationTitle(recording?.title ?? "Recording")
        .confirmationDialog("Delete this recording?", isPresented: $isConfirmingDeletion, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
        }
        .onAppear(perform: load)
        .onDisappear(perform: saveLabel)
    }

    @ViewBuilder
    private func shareControls(_ recording: SavedRecording) -> some View {
        #if os(iOS)
        if let archiveURL {
            ShareLink(item: archiveURL) {
                Label("Share Recording", systemImage: "square.and.arrow.up")
            }
        } else {
            Button(isPreparing ? "Preparing…" : "Prepare for Sharing") { prepareArchive(recording) }
                .disabled(isPreparing || recording.isActive)
        }
        Text("Shares one zip with the audio, captions, and details, ready for AirDrop.")
            .font(.caption)
            .foregroundStyle(.secondary)
        #else
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([recording.folder])
        }
        #endif
    }

    private func load() {
        recording = AudioRecordingLibrary.load().first { $0.isFolder(folder) }
        label = recording?.metadata?.label ?? ""
    }

    private func saveLabel() {
        guard let recording, !recording.isActive, label != (recording.metadata?.label ?? "") else { return }
        do {
            try AudioRecordingLibrary.setLabel(label, for: recording)
            errorMessage = nil
            load()
            onChange()
        } catch {
            errorMessage = "Couldn’t save the label: \(error.localizedDescription)"
        }
    }

    private func prepareArchive(_ recording: SavedRecording) {
        saveLabel()
        isPreparing = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try AudioRecordingLibrary.archive(recording) }
            }.value
            isPreparing = false
            switch result {
            case .success(let url):
                archiveURL = url
                errorMessage = nil
            case .failure(let error):
                errorMessage = "Couldn’t prepare it: \(error.localizedDescription)"
            }
        }
    }

    private func delete() {
        guard let recording else { return }
        do {
            try AudioRecordingLibrary.delete(recording)
            onChange()
            dismiss()
        } catch {
            errorMessage = "Couldn’t delete: \(error.localizedDescription)"
        }
    }
}

extension SavedRecording {
    @MainActor var isActive: Bool { isFolder(AudioRecordingStore.activeFolder) }

    private var startDate: Date? {
        metadata.flatMap { AudioRecordingMetadata.date(fromTimestamp: $0.startedAt) }
    }

    private var providerName: String {
        guard let id = metadata?.provider else { return "Unknown provider" }
        return TranscriptionMode.allCases.first { $0.diagnosticProviderID == id }?.providerName ?? id
    }

    var title: String {
        let date = startDate?.formatted(date: .abbreviated, time: .shortened) ?? name
        return "\(date) · \(providerName)"
    }

    var details: String {
        var parts: [String] = []
        if let seconds = metadata?.durationSeconds, metadata?.endedAt != nil {
            parts.append(Self.durationText(seconds))
        } else {
            parts.append("Incomplete")
        }
        parts.append(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
        if let active = metadata?.voiceProcessingActive {
            parts.append(active ? "Voice processing on" : "Voice processing off")
        }
        parts.append(retentionText)
        return parts.joined(separator: " · ")
    }

    /// “Kept” for a labeled recording, otherwise when it will be deleted.
    var retentionText: String {
        guard let expiresAt = expiresAt(retention: RecordingRetention.load()) else { return "Kept" }
        return "Deletes \(expiresAt.formatted(.relative(presentation: .named)))"
    }

    var detailRows: [(String, String)] {
        guard let metadata else { return [("Details", "recording.json is missing or unreadable")] }
        var rows: [(String, String)] = [
            ("Provider", providerName),
            (
                "Kept until",
                expiresAt(retention: RecordingRetention.load())
                    .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Deleted only by you (labeled)"
            ),
            ("Started", startDate?.formatted(date: .abbreviated, time: .standard) ?? metadata.startedAt),
            ("Duration", metadata.endedAt == nil ? "Incomplete" : Self.durationText(metadata.durationSeconds)),
            ("Size", ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)),
            ("Encoding", metadata.encoding == "float32" ? "32-bit float (bit-exact)" : "Apple Lossless"),
            ("Voice processing", Self.voiceProcessingText(metadata)),
            ("Input", metadata.route["active_input_name"] ?? "Unknown"),
            ("Input type", metadata.route["active_input_kind"] ?? "Unknown"),
        ]
        if let mode = metadata.route["mode"] { rows.append(("Session mode", mode)) }
        if let micMode = metadata.microphone["system_mic_mode_active"] { rows.append(("Mic mode", micMode)) }
        if let pattern = metadata.microphone["polar_pattern"], pattern != "none" {
            rows.append(("Polar pattern", pattern))
        }
        rows.append(("Segments", String(metadata.segments.count)))
        if metadata.framesLost > 0 { rows.append(("Frames lost", String(metadata.framesLost))) }
        if metadata.writeFailures > 0 { rows.append(("Write failures", String(metadata.writeFailures))) }
        rows.append(("Device", "\(metadata.device), \(metadata.operatingSystem)"))
        rows.append(("App", "\(metadata.appVersion) (\(metadata.appBuild))"))
        return rows
    }

    private static func voiceProcessingText(_ metadata: AudioRecordingMetadata) -> String {
        let requested = metadata.voiceProcessingRequested ? "requested" : "not requested"
        switch metadata.voiceProcessingActive {
        case .some(true): return "On (\(requested))"
        case .some(false): return "Off (\(requested))"
        case .none: return "Unknown (\(requested))"
        }
    }

    private static func durationText(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }
}
