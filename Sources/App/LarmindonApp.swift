import LarmindonKit
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif

@main
struct LarmindonApp: App {
    @State private var session = CaptionSession()
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #endif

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
                #if os(macOS)
                .onAppear { appDelegate.attach(session) }
                #endif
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
/// Receives `larmindon://replay?…` links (issue #30) as Apple Events, so they reach the
/// existing window instead of SwiftUI opening a new one for each URL. Links that arrive
/// while the app is still launching wait until the session is attached.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    private var session: CaptionSession?
    private var pending: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @MainActor
    func attach(_ session: CaptionSession) {
        guard self.session == nil else { return }
        self.session = session
        let waiting = pending
        pending = []
        waiting.forEach(open)
    }

    @MainActor
    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
            let url = URL(string: text)
        else { return }
        if session == nil {
            pending.append(url)
        } else {
            open(url)
        }
    }

    @MainActor
    private func open(_ url: URL) {
        guard let session, ReplayLaunchLink.matches(url) else { return }
        ReplayLaunchHandler.handle(url, session: session)
    }
}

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
