import AppKit
import CmuxTerminal
import CmuxTerminalCore

extension GhosttyNSView {
    func recordDirectAgentHibernationTerminalInput() {
        guard let terminalSurface else { return }
        GhosttyApp.terminalSurfaceRuntimeDependencies
            .hibernationRecorder.recordTerminalInput(
                workspaceId: terminalSurface.tabId,
                panelId: terminalSurface.id
            )
    }

    @IBAction func paste(_ sender: Any?) {
        let event = sender as? NSEvent ?? (sender is NSMenuItem ? NSApp?.currentEvent : nil)
        paste(from: event, reason: "paste.missingSurface")
    }

    /// Pastes clipboard text as plain text, stripping any rich formatting.
    @IBAction func pasteAsPlainText(_ sender: Any?) {
        paste(from: nil, reason: "pasteAsPlainText.missingSurface")
    }

    private func paste(from event: NSEvent?, reason: String) {
        let retry = pasteRetry(for: event)
        guard prepareSurfaceForPaste(reason: reason) else { return }
        recordDirectAgentHibernationTerminalInput()
        if performBindingAction("paste_from_clipboard", pasteRetry: retry) {
            terminalSurface?.didAcceptExplicitInput()
        }
    }

    /// Capture the clipboard generation before deferral. Only the queued
    /// write can establish delivery, so check it when the request is ready.
    func pasteRetry(for event: NSEvent?) -> GhosttySurfaceCallbackContext.PasteRetry? {
        guard let write = terminalAccessibilityText.beginInput(paste: event) else { return nil }
        return (GhosttyApp.terminalPasteboard.standardClipboardChangeCount, { text, address, generation in
            write.delivery?.matches(text, on: .init(surfaceAddress: address, generation: generation)) == true
        })
    }

    /// The clipboard's plain text when it spans several lines, the case where
    /// "Paste as One Line" differs from Paste.
    var multiLineClipboardPlainText: String? {
        guard let pasteboard = GhosttyApp.terminalPasteboard.pasteboard(for: GHOSTTY_CLIPBOARD_STANDARD),
              let text = GhosttyApp.terminalPasteboard.fallbackPlainTextContents(from: pasteboard),
              TerminalPasteLineJoin(text).spansMultipleLines else {
            return nil
        }
        return text
    }

    /// Pastes the clipboard's plain text with its line breaks joined into one
    /// line, so a command that was copied with a break at every wrap point
    /// reaches the shell whole. It goes through the same paste path as
    /// `cmux paste` and never presses Return.
    @IBAction func pasteAsOneLine(_ sender: Any?) {
        guard let text = multiLineClipboardPlainText else { return }
        let joined = TerminalPasteLineJoin(text).joined
        guard !joined.isEmpty else { return }
        _ = terminalSurface?.sendTextResult(joined)
    }
}
