#if canImport(AppKit)
import AppKit
import CmuxNextCompat
import Testing

/// manaflow-ai/cmux#71459: ⌘A did nothing in the workspace menu's name field. While a menu tracks, the main menu's
/// Edit items can't run, so every text field in a menu runs ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z and ⇧⌘Z in its own editor.
@MainActor
@Suite struct MenuEditShortcutTests {
    private static func key(_ character: String, _ modifiers: NSEvent.ModifierFlags = .command, keyCode: UInt16 = 0) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
    }

    /// Records the edit actions it gets, so no test writes the person's clipboard.
    private final class RecordingEditor: NSTextView {
        var ran: [String] = []
        override func copy(_ sender: Any?) { ran.append("copy") }
        override func paste(_ sender: Any?) { ran.append("paste") }
        override func cut(_ sender: Any?) { ran.append("cut") }
        override func selectAll(_ sender: Any?) { ran.append("selectAll") }
    }

    /// A field editor inside a menu item's view, first responder of a window, as the open menu has it.
    private func menuEditor() -> (RecordingEditor, NSWindow, NSMenuItem) {
        let editor = RecordingEditor(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        editor.isFieldEditor = true
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        container.addSubview(editor)
        let item = NSMenuItem()
        item.view = container
        let window = NSWindow(contentRect: container.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = container
        window.makeFirstResponder(editor)
        return (editor, window, item)
    }

    @Test func theStandardEditKeysMapToTheirActions() throws {
        #expect(MenuEditShortcut.action(for: try Self.key("a")) == #selector(NSText.selectAll(_:)))
        #expect(MenuEditShortcut.action(for: try Self.key("c")) == #selector(NSText.copy(_:)))
        #expect(MenuEditShortcut.action(for: try Self.key("v")) == #selector(NSText.paste(_:)))
        #expect(MenuEditShortcut.action(for: try Self.key("x")) == #selector(NSText.cut(_:)))
        #expect(MenuEditShortcut.action(for: try Self.key("z")) == MenuEditShortcut.undo)
        #expect(MenuEditShortcut.action(for: try Self.key("Z", [.command, .shift])) == MenuEditShortcut.redo)
        // A layout whose letters aren't Latin: the ANSI A key is still Select All.
        #expect(MenuEditShortcut.action(for: try Self.key("ф", keyCode: 0)) == #selector(NSText.selectAll(_:)))
    }

    @Test func otherKeysAreNotEditShortcuts() throws {
        #expect(MenuEditShortcut.action(for: try Self.key("a", [])) == nil, "a plain letter types")
        #expect(MenuEditShortcut.action(for: try Self.key("a", [.command, .option])) == nil)
        #expect(MenuEditShortcut.action(for: try Self.key("A", [.command, .shift])) == nil, "⇧⌘A is not Select All")
        #expect(MenuEditShortcut.action(for: try Self.key("w")) == nil)
    }

    @Test func aMenuFieldRunsEachEditKeyInItsOwnEditor() throws {
        let (editor, window, item) = menuEditor()
        defer { window.close() }
        #expect(item.view != nil)
        for character in ["a", "c", "v", "x"] {
            #expect(MenuEditShortcut.perform(try Self.key(character), inMenuOf: window), "⌘\(character) did nothing in the menu's field")
        }
        #expect(editor.ran == ["selectAll", "copy", "paste", "cut"])
        #expect(!MenuEditShortcut.perform(try Self.key("w"), inMenuOf: window), "⌘W is no edit key: it goes on")
    }

    @Test func undoAndRedoRunInTheMenuFieldsUndoManager() throws {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        editor.isFieldEditor = true
        editor.allowsUndo = true
        let item = NSMenuItem()
        item.view = editor
        let window = NSWindow(contentRect: editor.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.close() }
        window.contentView = editor
        window.makeFirstResponder(editor)
        editor.insertText("api", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        #expect(MenuEditShortcut.perform(try Self.key("z"), in: editor))
        #expect(editor.string.isEmpty, "⌘Z left \(editor.string)")
        #expect(MenuEditShortcut.perform(try Self.key("Z", [.command, .shift]), in: editor))
        #expect(editor.string == "api")
    }

    @Test func aFieldOutsideAMenuIsLeftToTheMainMenu() throws {
        let editor = RecordingEditor(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
        let window = NSWindow(contentRect: editor.frame, styleMask: .borderless, backing: .buffered, defer: true)
        defer { window.close() }
        window.contentView = editor
        window.makeFirstResponder(editor)
        #expect(!MenuEditShortcut.perform(try Self.key("a"), inMenuOf: window))
        #expect(editor.ran.isEmpty)
    }

    /// The key path: while a menu tracks, `MenuPickKeyHold` held every key that reached the app until the menu
    /// closed, ⌘A typed into the menu's name field included. Now it runs in the field; other keys still wait.
    @Test func theMenuPickHoldRunsAMenuFieldsEditKeyInsteadOfHoldingIt() throws {
        let center = NotificationCenter(), menu = NSMenu(title: "Workspace")
        var replayed: [String] = []
        let hold = MenuPickKeyHold(tracking: MenuTracking(center: center), replay: { replayed.append($0.characters ?? "") },
                                   afterMenuAction: { $0() })
        let (editor, window, _) = menuEditor()
        defer { window.close() }
        center.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(hold.capture(try Self.key("a"), in: window))
        #expect(editor.ran == ["selectAll"], "⌘A was held, not run in the field")
        #expect(hold.capture(try Self.key("h", []), in: window), "a typed key during a pick's blink is still held")
        center.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(replayed == ["h"], "the edit key was replayed after the menu closed")
    }
}
#endif
