public import Foundation

/// Formats Ghostty-style in-terminal error messages when a terminal fails to allocate a PTY or
/// launch its shell/command, matching `ghostty-next/src/termio/Thread.zig` (lines 158–232):
/// hide cursor (`\e[?25l`), erase display and home cursor (`\e[2J\e[H`), and print a plain-language
/// explanation directly inside the terminal surface instead of leaving a silently blank tab.
public nonisolated enum TerminalLaunchErrorMessage {
    /// DECTCEM off (hide cursor) + ED complete (erase display) + CUP home.
    private static let screenPrelude = "\u{1b}[?25l\u{1b}[2J\u{1b}[H"

    /// Plain-language message for a terminal launch failure, or `nil` for non-launch host losses.
    public static func message(for hostLoss: TerminalHostLoss, detail: String? = nil) -> String? {
        switch hostLoss {
        case .restartFailedNoFreeTerminal:
            return """
            Your system cannot allocate any more pty devices.

            cmux requires a pty device to launch a new terminal (ENXIO / kern.tty.ptmx_max exhausted).
            This error is usually due to having too many terminal tabs or workspaces open,
            or having another program that is using too many pty devices.

            Please free up some pty devices by closing unused terminal tabs or workspaces,
            parking idle tabs, or raising kern.tty.ptmx_max on macOS, then restart this terminal.
            """
        case .restartFailed:
            let header = cleanedDetail(detail).map { "error starting terminal: \($0)" }
                ?? "error starting terminal"
            return """
            \(header)

            The underlying shell or command was unable to be started.
            This error is usually due to exhausting a system resource.
            If this looks like a bug, please report it.

            This terminal is non-functional. Close it or restart this terminal.
            """
        case .hostEnded, .sessionShutdown, .hostMissing, .restartExhausted:
            return nil
        }
    }

    /// VT stream payload that hides the cursor, clears the screen, and prints the launch error.
    public static func vtPayload(for hostLoss: TerminalHostLoss, detail: String? = nil) -> Data? {
        guard let text = message(for: hostLoss, detail: detail) else { return nil }
        let crlf = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        return Data((screenPrelude + crlf).utf8)
    }

    private static func cleanedDetail(_ detail: String?) -> String? {
        guard var text = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        if let range = text.range(of: "respawn-failed: ") {
            text = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    /// Renders the Ghostty-style in-terminal error directly into `session`'s surface when a newly
    /// created terminal has no content and failed to allocate a PTY or launch its shell.
    @MainActor static func sync(in session: TerminalSession) {
        guard !session.surfaceHasContent, let hostLoss = session.hostLoss,
              let payload = vtPayload(for: hostLoss, detail: session.hostLossDetail)
        else { return }
        guard session.renderedLaunchErrorPayload != payload else { return }
        session.renderedLaunchErrorPayload = payload
        session.surfaceView.lane?.renderInTerminalMessage(payload)
    }
}
