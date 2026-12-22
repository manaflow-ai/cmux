import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextTerminal
import CmuxNextTerminalSharing

extension TerminalCursorDefault {
    /// The user's Ghostty `cursor-style` and `cursor-style-blink`.
    @MainActor static var user: TerminalCursorDefault {
        GhosttyRuntime.shared.cursorDefaults.map { TerminalCursorDefault(style: $0.style, blink: $0.blink) } ?? .ghostty
    }
}

extension DaemonTerminalIO: TerminalOwnerIO {
    var attachmentDescription: String { attachPhase.journalName }
}
