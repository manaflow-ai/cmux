import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Regression tests for `MenuFieldEditor` (manaflow-ai/cmux#71504, #72356): defining a custom
/// designated `init()` that called `super.init(frame: .zero)` hid `NSTextView`'s designated
/// `init(frame:textContainer:)`, trapping with `_swift_stdlib_reportUnimplementedInitializer`
/// (`SIGTRAP`) whenever a right-click menu opened.
@MainActor @Suite(.closesItsWindows)
struct MenuFieldEditorTests {
    @Test func allInitializersConstructWithoutTrapping() {
        let editor = MenuFieldEditor()
        #expect(editor.isFieldEditor)
        #expect(editor.textContainer != nil)
        #expect(editor.textStorage != nil)

        let framed = MenuFieldEditor(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        #expect(framed.isFieldEditor)
        #expect(framed.textContainer != nil)

        let bare = MenuFieldEditor(frame: .zero, textContainer: nil)
        #expect(bare.isFieldEditor)
        #expect(bare.textContainer == nil)
    }

    @Test func menuEditingCellsSupplyMenuFieldEditorOnlyInsideAMenuItem() throws {
        let nameField = MenuNameField(name: "api", placeholder: "Name", onRename: { _ in })
        let nameCell = try #require(nameField.cell as? MenuEditingTextFieldCell)
        #expect(nameCell.fieldEditor(for: nameField) == nil, "outside a menu item, the cell defers to the window")

        let nameItem = NSMenuItem()
        nameItem.view = nameField
        defer { withExtendedLifetime(nameItem) {} }
        #expect(nameCell.fieldEditor(for: nameField) is MenuFieldEditor)

        let searchField = MenuSearchField(frame: NSRect(x: 0, y: 0, width: 180, height: 22))
        let searchCell = try #require(searchField.cell as? MenuEditingSearchFieldCell)
        #expect(searchCell.fieldEditor(for: searchField) == nil, "outside a menu item, the search cell defers to the window")

        let searchItem = NSMenuItem()
        searchItem.view = searchField
        defer { withExtendedLifetime(searchItem) {} }
        #expect(searchCell.fieldEditor(for: searchField) is MenuFieldEditor)
    }
}
