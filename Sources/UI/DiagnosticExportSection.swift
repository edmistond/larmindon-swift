import SwiftUI

#if os(macOS)
import AppKit
#endif

/// Builds the diagnostic bundle (a single zip) and hands it to
/// the share sheet on iOS or a save panel on macOS. Owns its own progress and error state,
/// so preparing a bundle does not invalidate the rest of the Microphone panel.
struct DiagnosticExportSection: View {
    let session: CaptionSession
    @State private var includeTranscriptInExport = false
    @State private var diagnosticExportURL: URL?
    @State private var diagnosticExportError: String?
    @State private var isPreparingDiagnosticExport = false

    var body: some View {
        Section("Diagnostics Export") {
            Toggle(
                "Include transcript text",
                isOn: $includeTranscriptInExport
            )
            Text(
                "API keys, authorization data, and raw audio are never included."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            Button(
                isPreparingDiagnosticExport
                    ? "Preparing…"
                    : "Prepare Diagnostic Bundle"
            ) {
                prepareDiagnosticExport()
            }
            .disabled(isPreparingDiagnosticExport)

            if let diagnosticExportURL {
                #if os(iOS)
                ShareLink(item: diagnosticExportURL) {
                    Label(
                        "Share Diagnostic Bundle",
                        systemImage: "square.and.arrow.up"
                    )
                }
                #else
                Button {
                    saveDiagnosticBundle(diagnosticExportURL)
                } label: {
                    Label(
                        "Save Diagnostic Bundle…",
                        systemImage: "square.and.arrow.down"
                    )
                }
                #endif
            }

            if let diagnosticExportError {
                Text(diagnosticExportError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private func prepareDiagnosticExport() {
        isPreparingDiagnosticExport = true
        diagnosticExportError = nil
        Task {
            do {
                let transcript =
                    includeTranscriptInExport
                    ? session.store.fullTranscript
                    : nil
                diagnosticExportURL = try await session.diagnostics
                    .makeExportBundle(transcript: transcript)
                // Returns a zip now, not a folder — a directory doesn't survive AirDrop
                // through the share sheet the way a single file does.
            } catch {
                diagnosticExportError = error.localizedDescription
            }
            isPreparingDiagnosticExport = false
        }
    }

    #if os(macOS)
    private func saveDiagnosticBundle(_ sourceURL: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = sourceURL.lastPathComponent
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let destination = panel.url else {
            return
        }
        do {
            try FileManager.default.copyItem(
                at: sourceURL,
                to: destination
            )
            diagnosticExportError = nil
        } catch {
            diagnosticExportError = error.localizedDescription
        }
    }
    #endif
}
