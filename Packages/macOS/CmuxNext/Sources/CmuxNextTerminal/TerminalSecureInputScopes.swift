import Foundation

/// Who wants macOS secure keyboard entry, and whether it should be on: the state machine behind
/// ``TerminalSecureInput``, with no AppKit or Carbon calls so tests drive it.
///
/// Secure keyboard entry is one switch for the whole process. Each terminal view is a scope:
/// - `passwordPrompt`: its program reads a password (the daemon saw its PTY in canonical mode with
///   echo off) and `macos-auto-secure-input` is on. It counts only while the view has focus, as
///   in Ghostty (`SecureInput.setScoped(_:focused:)`), so typing in another pane is not hidden.
/// - `manual`: Ghostty's `toggle_secure_input` keybind turned it on for this view; it counts with
///   or without focus.
///
/// It is on while the app is active and any scope wants it; Ghostty yields it when the app
/// resigns active, since it would also hide keys from other apps' event taps.
nonisolated struct TerminalSecureInputScopes: Equatable, Sendable {
    struct Scope: Equatable, Sendable {
        var manual = false
        var passwordPrompt = false
        var focused = false

        var wantsSecureInput: Bool { manual || (passwordPrompt && focused) }
        /// Focus alone asks for nothing: the scope is forgotten (every focus change passes it anew).
        fileprivate var isEmpty: Bool { !manual && !passwordPrompt }
    }

    private(set) var scopes: [ObjectIdentifier: Scope] = [:]
    var appActive = true

    init() {}

    /// Whether secure keyboard entry should be on now.
    var wantsSecureInput: Bool {
        appActive && scopes.values.contains { $0.wantsSecureInput }
    }

    func scope(_ id: ObjectIdentifier) -> Scope { scopes[id] ?? Scope() }

    /// Changes one view's scope; a scope with nothing set is forgotten.
    mutating func update(_ id: ObjectIdentifier, _ change: (inout Scope) -> Void) {
        var scope = scopes[id] ?? Scope()
        change(&scope)
        scopes[id] = scope.isEmpty ? nil : scope
    }

    /// The view went away: it wants nothing any more.
    mutating func remove(_ id: ObjectIdentifier) {
        scopes[id] = nil
    }
}

/// What a terminal does about its program's password prompt (``TerminalIOEvent/passwordInput(_:)``),
/// from the two Ghostty keys that govern it.
nonisolated struct TerminalPasswordInputPolicy: Equatable, Sendable {
    /// `macos-auto-secure-input` (default true): secure keyboard entry at a password prompt.
    var autoSecureInput = true
    /// `macos-secure-input-indication` (default true): the lock badge. Classic cmux's
    /// `terminal.showPasswordInputIndicator` = false imports as this key off.
    var indication = true

    /// Whether this terminal asks for secure keyboard entry (it applies only while focused).
    func requestsSecureInput(passwordPrompt: Bool) -> Bool { passwordPrompt && autoSecureInput }

    /// Whether the lock badge shows.
    func showsBadge(passwordPrompt: Bool) -> Bool { passwordPrompt && indication }
}
