import AppKit

/// Owns the native save panel for one agent pane: the inspector's log and side panel documents.
@MainActor
final class AgentPaneSavePanel {
    private var isSaving = false

    func shareOption(for kind: AgentPaneSave.Kind) -> NSButton? {
        switch kind {
        case .html, .svg, .markdown:
            let title = String(localized: "agentPane.shareAfterSaving", defaultValue: "Share after saving", bundle: .localizedModule)
            let option = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            option.sizeToFit()
            return option
        case .log, .csv, .json:
            return nil
        }
    }

    /// Asks where to save `save` and writes its text there. Returns false when the user cancels
    /// or a save panel is already up.
    func save(_ save: AgentPaneSave, window: NSWindow?) async throws -> Bool {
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
        let share = window?.contentView == nil ? nil : shareOption(for: save.kind)
        panel.accessoryView = share
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = panel.runModal()
        }
        return try finish(save, destination: response == .OK ? panel.url : nil, share: share) { url in
            guard let view = window?.contentView, window?.isVisible == true else { return }
            let anchor = NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            NSSharingServicePicker(items: [url]).show(relativeTo: anchor, of: view, preferredEdge: .minY)
        }
    }

    func finish(_ save: AgentPaneSave, destination: URL?, share: NSButton?, showPicker: (URL) -> Void) throws -> Bool {
        guard let url = destination else { return false }
        try Data(save.text.utf8).write(to: url, options: .atomic)
        if share?.state == .on { showPicker(url) }
        return true
    }
}
