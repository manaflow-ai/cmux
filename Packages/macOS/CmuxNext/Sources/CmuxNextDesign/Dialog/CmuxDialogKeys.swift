/// The dialog keyboard as a pure function, so every dialog answers keys the
/// same way: Return presses the default button, Escape (or Command-period)
/// the cancel button, Command plus a button's `key` that button, Tab and
/// Shift-Tab move focus inside the dialog only (the focus trap).
public nonisolated struct CmuxDialogKeys {
    public nonisolated init() {}
    public enum Key: Equatable, Sendable {
        case `return`
        case escape
        case tab
        case character(Character)
    }

    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1 << 0)
        public static let shift = Modifiers(rawValue: 1 << 1)
        public static let option = Modifiers(rawValue: 1 << 2)
        public static let control = Modifiers(rawValue: 1 << 3)
    }

    public enum Action: Equatable, Sendable {
        case press(String)
        case focusNext
        case focusPrevious
    }

    /// The action for one key press in a dialog showing `spec` (`dialog.action`); nil lets
    /// the key reach the focused control (typing in a field).
    public static func action(for key: Key, modifiers: Modifiers, in spec: CmuxDialogSpec) -> Action? {
        let request = ActionRequest(key: key.wireName, modifiers: modifiers.rawValue, spec: DialogWireSpec(spec))
        return DesignCore.value("dialog.action", request, else: DialogWireAction?.none)?.action
    }

    /// The key that presses `button` in a dialog showing `spec` (`dialog.hint`), the inverse of
    /// ``action(for:modifiers:in:)``: Return for the default button, Escape for the
    /// cancel button, else Command plus the button's `key`; nil when no key presses it.
    public static func hint(for button: CmuxDialogButton, in spec: CmuxDialogSpec) -> CmuxDialogKeyHint? {
        DialogWireButtonInSpec(button, spec).hint("dialog.hint")
    }

    /// The control after (or before) `current` among `count` controls (`dialog.focus`),
    /// wrapping at both ends; with none focused, the first (or last).
    public static func focus(after current: Int?, count: Int, backward: Bool) -> Int? {
        DesignCore.value("dialog.focus", FocusRequest(current: current, count: count, backward: backward), else: Int?.none)
    }

    private nonisolated struct ActionRequest: Encodable {
        let key: String
        let modifiers: Int
        let spec: DialogWireSpec
    }

    private nonisolated struct FocusRequest: Encodable {
        let current: Int?
        let count: Int
        let backward: Bool
    }
}
