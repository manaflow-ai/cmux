public import AppKit
import CmuxNextCompat

/// `app.shortcutLayout` Keep QWERTY Positions (Settings › Keyboard › Keyboard
/// Layout, design/keyboard-style.md): a Command or Control shortcut means the
/// key at its US QWERTY position rather than the character the selected layout
/// types, as macOS's "Dvorak - QWERTY Command" layout. A Dvorak typist then
/// finds Cmd-C, Cmd-V and Cmd-T where a US keyboard has them. Follow My Layout
/// (the default) keeps the typed character (#16237). The switch is
/// ``ActionRegistry/matchesQwertyPositions``; key readers take it as an
/// argument. This is the native half until the app FFI pin carries
/// cmux-keymap (`cmux_keymap_candidates`, the same table in Rust); then the
/// readers call it instead.
extension Shortcut {
    /// The character each printable key types on US ANSI QWERTY, by key code
    /// (``NSEvent/ansiKeyCharacters``, the table a non-Latin layout's chord reads too).
    public nonisolated static var qwertyKeys: [UInt16: String] { NSEvent.ansiKeyCharacters }

    /// The QWERTY key a key-down means when `qwerty` is on and Command or
    /// Control is held; nil otherwise (or for a key with no QWERTY character,
    /// such as an arrow), which keeps the typed-letter reading.
    nonisolated static func qwertyKey(for event: NSEvent, qwerty: Bool) -> String? {
        guard qwerty, !event.modifierFlags.intersection([.command, .control]).isEmpty else { return nil }
        return qwertyKeys[event.keyCode]
    }
}

extension ActionRegistry {
    /// ``shortcuts(for:qwerty:)`` with this registry's `app.shortcutLayout`.
    public func shortcuts(for event: NSEvent) -> [Shortcut] {
        Self.shortcuts(for: event, qwerty: matchesQwertyPositions)
    }
}

extension ActionRegistry {
    /// The stroke a key-down records in the shortcut recorder: its first
    /// reading (as the dispatcher matches it), or nil for a bare modifier.
    public func stroke(for event: NSEvent) -> Shortcut? {
        shortcuts(for: event).first { !$0.key.isEmpty }
    }
}
