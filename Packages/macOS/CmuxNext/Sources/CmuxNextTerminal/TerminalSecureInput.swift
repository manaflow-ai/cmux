import AppKit
import Carbon.HIToolbox
import GhosttyNextKit

/// macOS secure keyboard entry for terminal views (``TerminalSecureInputScopes`` decides; this
/// calls Carbon). One per process, owned by ``GhosttyRuntime`` (`secureInput`). A password prompt
/// asks for it through the daemon (`password-input`, the PTY's echo off) with
/// `macos-auto-secure-input`; Ghostty's `toggle_secure_input` keybind asks through
/// `GHOSTTY_ACTION_SECURE_INPUT`. Every enable is balanced by one disable.
final class TerminalSecureInput {
    private var scopes = TerminalSecureInputScopes()
    /// True after a successful `EnableSecureEventInput` not yet disabled.
    private(set) var isEnabled = false

    init() {}

    /// Ghostty's secure input action for `view` (the `toggle_secure_input` keybind).
    static func apply(_ mode: ghostty_action_secure_input_e, for view: TerminalSurfaceView) {
        GhosttyRuntime.shared.secureInput.update(ObjectIdentifier(view)) { scope in
            switch mode {
            case GHOSTTY_SECURE_INPUT_ON: scope.manual = true
            case GHOSTTY_SECURE_INPUT_OFF: scope.manual = false
            default: scope.manual.toggle()
            }
        }
    }

    /// `view`'s program reads a password (and the config asks for secure input) or not, and
    /// whether `view` has keyboard focus.
    static func setPasswordPrompt(_ requested: Bool, focused: Bool, for view: TerminalSurfaceView) {
        GhosttyRuntime.shared.secureInput.update(ObjectIdentifier(view)) { scope in
            scope.passwordPrompt = requested
            scope.focused = focused
        }
    }

    static func release(_ view: TerminalSurfaceView) {
        release(id: ObjectIdentifier(view))
    }

    static func release(id: ObjectIdentifier) {
        GhosttyRuntime.shared.secureInput.remove(id)
    }

    /// The app became active or resigned (``GhosttyRuntime``'s activation observer): secure input
    /// is yielded while inactive, since it would hide keys from other apps too, and taken back on
    /// return, as Ghostty does.
    func setAppActive(_ active: Bool) {
        guard scopes.appActive != active else { return }
        scopes.appActive = active
        sync()
    }

    private func update(_ id: ObjectIdentifier, _ change: (inout TerminalSecureInputScopes.Scope) -> Void) {
        scopes.update(id, change)
        scopes.appActive = NSApp?.isActive ?? true
        sync()
    }

    private func remove(_ id: ObjectIdentifier) {
        guard scopes.scopes[id] != nil else { return }
        scopes.remove(id)
        sync()
    }

    private func sync() {
        let wanted = scopes.wantsSecureInput
        guard wanted != isEnabled else { return }
        let status = wanted ? EnableSecureEventInput() : DisableSecureEventInput()
        if status == noErr { isEnabled = wanted }
    }
}
