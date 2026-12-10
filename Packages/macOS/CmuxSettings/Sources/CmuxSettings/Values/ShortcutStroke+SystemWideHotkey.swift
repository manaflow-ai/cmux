import Foundation

extension ShortcutStroke {
    /// Whether this stroke carries enough modifiers to be registered as a
    /// system-wide hotkey.
    ///
    /// Command, Option, or Control always qualify. Shift alone qualifies only
    /// with Space, a common quick-terminal binding; Shift with a letter, digit,
    /// symbol, or editing key (Tab, Return, arrows) would take that keystroke
    /// away from every app.
    public var hasSystemWideHotkeyModifier: Bool {
        if command || option || control {
            return true
        }
        return shift && canonicalized().key == "space"
    }
}
