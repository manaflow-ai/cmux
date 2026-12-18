import AppKit

/// A password prompt in this terminal (``TerminalIOEvent/passwordInput(_:)``): the PTY's owner,
/// the daemon, saw its program turn echo off. The view the person types into asks for macOS secure
/// keyboard entry while it has focus (`macos-auto-secure-input`), and the host shows the lock badge
/// (`macos-secure-input-indication`), as classic cmux did from Ghostty's own termios poll. The
/// Ghostty surface here mirrors the screen and has no PTY, so it cannot see the prompt itself.
extension TerminalSession {
    func setPasswordInput(_ active: Bool) {
        guard model.isPasswordInput != active else { return }
        model.isPasswordInput = active
        surfaceView.syncSecureInput(focused: model.isFocused)
        view.needsLayout = true // the badge (TerminalHostView.layoutPasswordInputBadge)
    }

    /// A lost link or an ended program reads no password any more; an attach that finds the prompt
    /// still there says so again first.
    func passwordInputLinkChanged(_ status: TerminalConnectionStatus) {
        switch status {
        case .disconnected, .exited: setPasswordInput(false)
        default: break
        }
    }
}

extension TerminalSurfaceView {
    /// Tells ``TerminalSecureInput`` whether this view asks for secure keyboard entry: its
    /// terminal is at a password prompt, the config allows it, and (applied there) it has focus.
    func syncSecureInput(focused: Bool) {
        let prompt = session?.model.isPasswordInput ?? false
        let requested = prompt && GhosttyRuntime.shared.passwordInputPolicy.requestsSecureInput(passwordPrompt: true)
        TerminalSecureInput.setPasswordPrompt(requested, focused: focused, for: self)
    }
}
