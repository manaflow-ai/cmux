#if canImport(AppKit)
import AppKit
import CmuxNextCompat
import CmuxNextTestSupport
import Testing

/// manaflow-ai/cmux#71459 (`NSEvent.menuEditAction`, `NSTextView.performMenuEditShortcut`): ⌘A did nothing in the workspace menu's name field. While a menu tracks, the main menu's
/// Edit items can't run, so every text field in a menu runs ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z and ⇧⌘Z in its own editor.
@MainActor
@Suite(.closesItsWindows) struct MenuEditShortcutTests {
    private static func key(_ character: String, _ modifiers: NSEvent.ModifierFlags = .command, keyCode: UInt16 = 0) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
    }

    /// A window the test holds and closes. AppKit must not release it on close too: a second release
    /// crashed the suite (signal 11) when the test let it go.
    private static func window(_ frame: NSRect) -> NSWindow {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// A text view that reports `item` as its menu item. Only the open menu's own window keeps a view's
    /// `enclosingMenuItem`; a test window takes the view out of its item (measured on macOS 26.7 and 27.0).
    private class MenuItemEditor: NSTextView {
        var item: NSMenuItem?
        override var enclosingMenuItem: NSMenuItem? { item ?? super.enclosingMenuItem }
    }

    /// Records the edit actions it gets, so no test writes the person's clipboard.
    private final class RecordingEditor: MenuItemEditor {
        var ran: [String] = []
        override func copy(_ sender: Any?) { ran.append("copy") }
        override func paste(_ sender: Any?) { ran.append("paste") }
        override func cut(_ sender: Any?) { ran.append("cut") }
        override func selectAll(_ sender: Any?) { ran.append("selectAll") }
    }

    /// A field editor inside a menu item's view, first responder of a window, as the open menu has it.
    private func menuEditor() -> (RecordingEditor, NSWindow) {
        let editor = RecordingEditor(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        editor.isFieldEditor = true
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        container.addSubview(editor)
        let window = Self.window(container.frame)
        window.contentView = container
        window.makeFirstResponder(editor)
        editor.item = NSMenuItem()
        return (editor, window)
    }

    @Test func theStandardEditKeysMapToTheirActions() throws {
        #expect(try Self.key("a").menuEditAction == #selector(NSText.selectAll(_:)))
        #expect(try Self.key("c").menuEditAction == #selector(NSText.copy(_:)))
        #expect(try Self.key("v").menuEditAction == #selector(NSText.paste(_:)))
        #expect(try Self.key("x").menuEditAction == #selector(NSText.cut(_:)))
        #expect(try Self.key("z").menuEditAction == Selector(("undo:")))
        #expect(try Self.key("Z", [.command, .shift]).menuEditAction == Selector(("redo:")))
        // A layout whose letters aren't Latin: the ANSI A key is still Select All.
        #expect(try Self.key("ф", keyCode: 0).menuEditAction == #selector(NSText.selectAll(_:)))
    }

    @Test func otherKeysAreNotEditShortcuts() throws {
        #expect(try Self.key("a", []).menuEditAction == nil, "a plain letter types")
        #expect(try Self.key("a", [.command, .option]).menuEditAction == nil)
        #expect(try Self.key("A", [.command, .shift]).menuEditAction == nil, "⇧⌘A is not Select All")
        #expect(try Self.key("w").menuEditAction == nil)
    }

    @Test func aMenuFieldRunsEachEditKeyInItsOwnEditor() throws {
        let (editor, window) = menuEditor()
        defer { window.close() }
        for character in ["a", "c", "v", "x"] {
            #expect(window.performMenuEditShortcut(try Self.key(character)), "⌘\(character) did nothing in the menu's field")
        }
        #expect(editor.ran == ["selectAll", "copy", "paste", "cut"])
        #expect(!window.performMenuEditShortcut(try Self.key("w")), "⌘W is no edit key: it goes on")
    }

    @Test func undoAndRedoRunInTheMenuFieldsUndoManager() throws {
        let editor = MenuItemEditor(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        editor.isFieldEditor = true
        editor.allowsUndo = true
        editor.item = NSMenuItem()
        let window = Self.window(editor.frame)
        defer { window.close() }
        window.contentView = editor
        window.makeFirstResponder(editor)
        editor.insertText("api", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        #expect(editor.performMenuEditShortcut(try Self.key("z")))
        #expect(editor.string.isEmpty, "⌘Z left \(editor.string)")
        #expect(editor.performMenuEditShortcut(try Self.key("Z", [.command, .shift])))
        #expect(editor.string == "api")
    }

    @Test func aFieldOutsideAMenuIsLeftToTheMainMenu() throws {
        let editor = RecordingEditor(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        let window = Self.window(editor.frame)
        defer { window.close() }
        window.contentView = editor
        window.makeFirstResponder(editor)
        #expect(!window.performMenuEditShortcut(try Self.key("a")))
        #expect(editor.ran.isEmpty)
    }

    /// The key path: while a menu tracks, `MenuPickKeyHold` held every key that reached the app until the menu
    /// closed, ⌘A typed into the menu's name field included. Now it runs in the field; other keys still wait.
    @Test func theMenuPickHoldRunsAMenuFieldsEditKeyInsteadOfHoldingIt() throws {
        let center = NotificationCenter(), menu = NSMenu(title: "Workspace")
        var replayed: [String] = []
        let hold = MenuPickKeyHold(tracking: MenuTracking(center: center), replay: { replayed.append($0.characters ?? "") },
                                   afterMenuAction: { $0() })
        let (editor, window) = menuEditor()
        defer { window.close() }
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(hold.capture(try Self.key("a"), in: window))
        #expect(editor.ran == ["selectAll"], "⌘A was held, not run in the field")
        #expect(hold.capture(try Self.key("h", []), in: window), "a typed key during a pick's blink is still held")
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(replayed == ["h"], "the edit key was replayed after the menu closed")
    }

    /// A key held during a pick's blink stays first: an edit key typed after it waits behind it, not ahead of it
    /// ("h" then ⌘V never pastes before the "h").
    @Test func anEditKeyBehindHeldKeysWaitsInTypingOrder() throws {
        let center = NotificationCenter(), menu = NSMenu(title: "Workspace")
        var replayed: [String] = []
        let hold = MenuPickKeyHold(tracking: MenuTracking(center: center), replay: { replayed.append($0.characters ?? "") },
                                   afterMenuAction: { $0() })
        let (editor, window) = menuEditor()
        defer { window.close() }
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(hold.capture(try Self.key("h", []), in: window))
        #expect(hold.capture(try Self.key("v"), in: window))
        #expect(editor.ran.isEmpty, "⌘V ran ahead of the held \"h\"")
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(replayed == ["h", "v"])
    }
}
#endif
