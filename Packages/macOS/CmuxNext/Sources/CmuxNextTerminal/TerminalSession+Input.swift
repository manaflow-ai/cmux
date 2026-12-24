public import AppKit
import GhosttyNextKit

extension TerminalSession {
    /// Activates `text` as a Cmd-click on a link Ghostty detected does (its `open_url` action).
    @discardableResult
    public func activateLink(_ text: String) -> Bool {
        surfaceView.applyAction(.openURL(text))
    }

    /// Whether `responder` is this terminal's view or inside it: this terminal has the keyboard.
    public func hasKeyboard(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return view === surfaceView || view.isDescendant(of: self.view)
    }

    /// Sends bytes as typed, in order with this terminal's keys (they join the same queue to
    /// `io.write`): input the daemon gave back from a creation that did not take it.
    public func sendBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        input.send(data)
    }

    /// Sends text as if pasted (Ghostty applies bracketed paste when the
    /// program enabled it). The encoded bytes reach `io.write`.
    public func sendText(_ text: String) {
        guard let surface = surfaceView.surface, !text.isEmpty else { return }
        text.withCString { pointer in
            ghostty_surface_text(surface, pointer, UInt(text.utf8.count))
        }
    }

    func enqueueFilePaste(_ pasteboard: TerminalFilePaste) {
        input.pasteFiles(pasteboard)
    }
}
