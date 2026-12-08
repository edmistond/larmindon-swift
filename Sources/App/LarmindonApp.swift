import LarmindonKit
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

@main
struct LarmindonApp: App {
    @State private var session = CaptionSession()

    var body: some Scene {
        WindowGroup {
            LarmindonRootView(session: session)
                // Opens the durable event store, records this launch, prunes aged-out rows,
                // and reports any previous session that never recorded an end — which is
                // how a background kill becomes visible at all.
                .task {
                    await session.diagnostics.activatePersistence()
                }
                // Deletes unlabeled session recordings past their retention (plan 04D).
                .task {
                    await AudioRecordingCleanup.run()
                }
        }
        #if os(macOS)
        .commands {
            TranscriptCommands(session: session)
        }
        #endif

        #if os(macOS)
        Window("Microphone", id: LarmindonWindowID.microphone) {
            MicrophonePanelView(session: session)
                .frame(minWidth: 560, idealWidth: 640, minHeight: 620, idealHeight: 760)
        }
        .defaultSize(width: 640, height: 760)

        Settings {
            PreferencesView()
                .frame(minWidth: 520, idealWidth: 600, minHeight: 520, idealHeight: 620)
        }
        #endif
    }
}

#if os(macOS)
private struct TranscriptCommands: Commands {
    let session: CaptionSession

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Replay Recording…") { chooseRecordingToReplay() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!session.canStartIfIdle)
        }
        CommandGroup(after: .pasteboard) {
            Divider()

            Button("Copy Full Transcript to Clipboard") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(session.store.fullTranscript, forType: .string)
            }
            .disabled(session.store.isEmpty)
        }
    }

    /// A recording folder, or the zip an iPhone shares, played through the provider
    /// selected in Settings, with the current settings (plan 04D).
    @MainActor
    private func chooseRecordingToReplay() {
        let panel = NSOpenPanel()
        panel.title = "Replay Recording"
        panel.message = "Choose a recording folder, or the .zip shared from an iPhone."
        panel.prompt = "Replay"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.zip, .folder]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let folder = try ReplayArchive.recordingFolder(for: url)
            try session.startReplay(of: folder, settings: .load())
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t replay the recording"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
#endif
