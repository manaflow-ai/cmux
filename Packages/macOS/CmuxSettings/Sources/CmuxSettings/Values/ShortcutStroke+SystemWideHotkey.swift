import Foundation

extension ShortcutStroke {
    /// Whether this stroke carries enough modifiers to be registered as a
    /// system-wide hotkey.
    ///
    /// Command, Option, or Control always qualify. Shift alone qualifies only
    /// with Space; Shift with a letter, digit, symbol, or editing key (Tab,
    /// Return, arrows) would take that keystroke away from every app.
    public var hasSystemWideHotkeyModifier: Bool {
        if command || option || control {
            return true
        }
        guard shift else { return false }
        // Registration uses a recorded key code as-is, so it must be Space's.
        if let keyCode {
            return keyCode == Self.spaceKeyCode
        }
        return canonicalized().key == "space"
    }

    private static let spaceKeyCode: UInt16 = 49
}
