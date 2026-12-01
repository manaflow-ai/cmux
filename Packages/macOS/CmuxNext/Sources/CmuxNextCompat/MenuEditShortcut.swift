#if canImport(AppKit)
public import AppKit

/// The standard edit shortcuts (⌘A, ⌘C, ⌘V, ⌘X, ⌘Z, ⇧⌘Z) for a text field shown inside a menu (an
/// `NSMenuItem`'s view: the workspace menu's name field, the device menu's search).
///
/// A field elsewhere gets them from the main menu's Edit items, as key equivalents. While a menu tracks
/// the main menu can't run: AppKit hands the key to the menu's field editor, which binds no action to a
/// Command key and drops it, or the key reaches the app, where `MenuPickKeyHold` holds it until the menu
/// closes. So ⌘A did nothing in the workspace menu's name field (manaflow-ai/cmux#71459). Both paths run
/// the shortcut here, in the field's own editor.
@MainActor
public struct MenuEditShortcut {
    public init() {}
    /// The edit action `event` asks for, nil for any other key. Read from the typed character, so a
    /// Dvorak ⌘A is still Select All; a layout whose letters aren't Latin falls back to the ANSI key.
    public nonisolated static func action(for event: NSEvent) -> Selector? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let shifted = modifiers == [.command, .shift]
        guard modifiers == .command || shifted else { return nil }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let key = typed.count == 1 && typed.unicodeScalars.allSatisfy(\.isASCII) ? typed : ansiLetters[event.keyCode] ?? ""
        switch (key, shifted) {
        case ("a", false): return #selector(NSText.selectAll(_:))
        case ("c", false): return #selector(NSText.copy(_:))
        case ("v", false): return #selector(NSText.paste(_:))
        case ("x", false): return #selector(NSText.cut(_:))
        case ("z", false): return undo
        case ("z", true): return redo
        default: return nil
        }
    }

    public nonisolated static let undo = Selector(("undo:"))
    public nonisolated static let redo = Selector(("redo:"))

    /// The letters on the ANSI keys the shortcuts use (kVK_ANSI_A, _C, _V, _X, _Z).
    private nonisolated static let ansiLetters: [UInt16: String] = [0: "a", 8: "c", 9: "v", 7: "x", 6: "z"]

    /// The text view that edits inside a menu item in `window` now (a menu field's field editor), if any.
    public static func menuEditor(in window: NSWindow?) -> NSTextView? {
        guard let editor = window?.firstResponder as? NSTextView, editor.enclosingMenuItem != nil else { return nil }
        return editor
    }

    /// Runs `event`'s edit shortcut in `editor` when the editor sits in a menu item; false for any
    /// other key or editor (it goes on as before).
    @discardableResult
    public static func perform(_ event: NSEvent, in editor: NSTextView) -> Bool {
        guard editor.enclosingMenuItem != nil, let action = action(for: event) else { return false }
        switch action {
        case undo:
            if editor.undoManager?.canUndo == true { editor.undoManager?.undo() }
        case redo:
            if editor.undoManager?.canRedo == true { editor.undoManager?.redo() }
        default:
            // The editor's own copy:, paste:, cut: and selectAll: (NSTextView's), never the responder chain's.
            editor.perform(action, with: nil)
        }
        return true
    }

    /// Runs `event`'s edit shortcut in the menu field that edits in `window`; false when none edits.
    public static func perform(_ event: NSEvent, inMenuOf window: NSWindow?) -> Bool {
        guard let editor = menuEditor(in: window) else { return false }
        return perform(event, in: editor)
    }
}
#endif
