public import Foundation

/// Formats Ghostty-style in-terminal error messages when a terminal fails to allocate a PTY or
/// launch its shell/command, matching `ghostty-next/src/termio/Thread.zig` (lines 158–232):
/// hide cursor (`\e[?25l`), erase display and home cursor (`\e[2J\e[H`), and print a plain-language
/// explanation directly inside the terminal surface instead of leaving a silently blank tab.
public nonisolated struct TerminalLaunchErrorMessage {
    public nonisolated init() {}
    /// DECTCEM off (hide cursor) + ED complete (erase display) + CUP home.
    private static let screenPrelude = "\u{1b}[?25l\u{1b}[2J\u{1b}[H"

    /// Plain-language message for a terminal launch failure, or `nil` for non-launch host losses.
    public static func message(for hostLoss: TerminalHostLoss, detail: String? = nil) -> String? {
        switch hostLoss {
        case .restartFailedNoFreeTerminal:
            return """
            Your system cannot allocate any more pty devices.

            cmux requires a pty device to launch a new terminal
            (ENXIO / kern.tty.ptmx_max exhausted). This error is usually due to
            having too many terminal tabs or workspaces open, or having another
            program that is using too many pty devices.

            Please free up some pty devices by closing unused terminal tabs or
            workspaces, parking idle tabs, or raising kern.tty.ptmx_max on macOS,
            then restart this terminal.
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
        let prefix = "respawn-failed: "
        if text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Strip C0/C1 control characters (including ESC/CSI/OSC bytes) before writing into the VT parser.
        let sanitized = String(text.unicodeScalars.compactMap { scalar -> Character? in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: return " "
            case 0x00..<0x20, 0x7F, 0x80...0x9F: return nil
            default: return Character(scalar)
            }
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? nil : sanitized
    }

    /// Atomically updates `hostLoss`, `hostLossCause`, and `hostLossDetail` on `session` so revival
    /// or state transitions never trigger intermediate/spurious VT renders.
    @MainActor public static func applyHostLoss(_ loss: TerminalHostLoss?,
                                                cause: TerminalHostLossCause?,
                                                detail: String?,
                                                to session: TerminalSession) {
        let changedBanner = session.hostLoss != loss || session.hostLossCause != cause
        let changedError = session.hostLoss != loss || session.hostLossDetail != detail
        session.suppressHostLossSync = true
        session.hostLossDetail = detail
        session.hostLossCause = cause
        session.hostLoss = loss
        session.suppressHostLossSync = false
        if changedBanner { session.view.showHostLoss(loss, cause: cause) }
        if changedError { sync(in: session) }
    }

    /// Re-renders an active launch error after the surface lays out or resizes so text never
    /// stays hard-wrapped at the pre-layout default width. Leaves `renderedLaunchErrorPayload`
    /// intact after revival (`hostLoss == nil`) so the first revived output still triggers
    /// `swapSurface()` to clear the error screen and restore cursor visibility.
    @MainActor static func reflow(in session: TerminalSession) {
        guard !session.surfaceHasContent, session.renderedLaunchErrorPayload != nil,
              let hostLoss = session.hostLoss,
              let payload = vtPayload(for: hostLoss, detail: session.hostLossDetail)
        else { return }
        session.renderedLaunchErrorPayload = payload
        session.surfaceView.lane?.renderInTerminalMessage(payload)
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
