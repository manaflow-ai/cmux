#if canImport(AppKit)
public import AppKit

// The standard edit shortcuts (⌘A, ⌘C, ⌘V, ⌘X, ⌘Z, ⇧⌘Z) for a text field shown inside a menu (an
// `NSMenuItem`'s view: the workspace menu's name field, the device menu's search).
//
// A field elsewhere gets them from the main menu's Edit items, as key equivalents. While a menu tracks
// the main menu can't run: AppKit hands the key to the menu's field editor, which binds no action to a
// Command key and drops it, or the key reaches the app, where `MenuPickKeyHold` holds it until the menu
// closes. So ⌘A did nothing in the workspace menu's name field (manaflow-ai/cmux#71459). Both paths run
// the shortcut in the field's own editor (`NSTextView.performMenuEditShortcut(_:)`).

extension NSEvent {
    /// The edit action this key asks for in a menu's text field (`selectAll:`, `copy:`, `paste:`, `cut:`,
    /// `undo:`, `redo:`), nil for any other key. Read from the typed character, so a Dvorak ⌘A is still
    /// Select All; a layout whose letters aren't Latin falls back to the ANSI key.
    public var menuEditAction: Selector? {
        guard type == .keyDown else { return nil }
        let modifiers = modifierFlags.intersection([.command, .shift, .option, .control])
        let shifted = modifiers == [.command, .shift]
        guard modifiers == .command || shifted else { return nil }
        let typed = charactersIgnoringModifiers?.lowercased() ?? ""
        let key = typed.count == 1 && typed.unicodeScalars.allSatisfy(\.isASCII) ? typed : Self.ansiEditLetters[keyCode] ?? ""
        switch (key, shifted) {
        case ("a", false): return #selector(NSText.selectAll(_:))
        case ("c", false): return #selector(NSText.copy(_:))
        case ("v", false): return #selector(NSText.paste(_:))
        case ("x", false): return #selector(NSText.cut(_:))
        case ("z", false): return Selector(("undo:"))
        case ("z", true): return Selector(("redo:"))
        default: return nil
        }
    }

    /// The letters on the ANSI keys the edit shortcuts use (kVK_ANSI_A, _C, _V, _X, _Z).
    private static let ansiEditLetters: [UInt16: String] = [0: "a", 8: "c", 9: "v", 7: "x", 6: "z"]
}

extension NSTextView {
    /// Runs `event`'s edit shortcut (``NSEvent/menuEditAction``) here when this text view sits in a menu
    /// item; false for any other key or a text view outside a menu (the key goes on as before).
    @discardableResult
    public func performMenuEditShortcut(_ event: NSEvent) -> Bool {
        guard enclosingMenuItem != nil, let action = event.menuEditAction else { return false }
        switch action {
        case Selector(("undo:")):
            if undoManager?.canUndo == true { undoManager?.undo() }
        case Selector(("redo:")):
            if undoManager?.canRedo == true { undoManager?.redo() }
        default:
            // This view's own copy:, paste:, cut: and selectAll:, never the responder chain's.
            perform(action, with: nil)
        }
        return true
    }
}

extension NSWindow {
    /// The text view editing inside a menu item in this window now (a menu field's field editor), if any.
    public var menuFieldEditor: NSTextView? {
        guard let editor = firstResponder as? NSTextView, editor.enclosingMenuItem != nil else { return nil }
        return editor
    }

    /// Runs `event`'s edit shortcut in the menu field editing in this window; false when none edits or the
    /// key is no edit shortcut.
    public func performMenuEditShortcut(_ event: NSEvent) -> Bool {
        menuFieldEditor?.performMenuEditShortcut(event) ?? false
    }
}
#endif
