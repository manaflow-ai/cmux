import AppKit
import CmuxNextCompat
import CmuxNextWakeups

/// Owns the native save panel for one agent pane: the inspector's log and side panel documents.
@MainActor
final class AgentPaneSavePanel {
    private var isSaving = false

    /// Asks where to save `save` and writes its text there off the main actor. Returns false when
    /// the user cancels or a save panel is already up.
    func save(_ save: AgentPaneSave, window: NSWindow?, work: BackgroundWork? = nil) async throws -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        let panel = NSSavePanel()
        panel.title = save.kind == .log
            ? String(localized: "agentPane.inspector.saveLog", defaultValue: "Save ACP Log", bundle: .localizedModule)
            : String(localized: "agentPane.saveDocument", defaultValue: "Save Document", bundle: .localizedModule)
        panel.nameFieldStringValue = save.suggestedName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return false }
        let text = save.text
        if let work {
            try await work.run(.userBlocking, mayBlock: .files, shutdown: .blockShutdown) {
                try Data(text.utf8).blockingWrite(to: url, options: .atomic)
            }
        } else {
            try await Self.writeOffMain(text, to: url)
        }
        return true
    }

    @concurrent private nonisolated static func writeOffMain(_ text: String, to url: URL) async throws {
        try Data(text.utf8).blockingWrite(to: url, options: .atomic)
    }
}
