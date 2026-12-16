import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Testing

/// The browser chrome is assembled while the launch snapshot restores its first
/// window. The omnibar's NSTextView must stay deferred until AppKit actually
/// asks the cell for a field editor, otherwise that launch path can contend with
/// AppKit's dyld metadata lock (hq#59604, hang-watch 82296a2086).
@MainActor @Suite(.serialized, .closesItsWindows) struct OmnibarFieldEditorLifecycleTests {
    @Test func fieldEditorIsDeferredUntilAppKitRequestsEditing() throws {
        _ = NSApplication.shared
        let field = AddressField(frame: .zero)
        let cell = try #require(field.cell as? AddressFieldCell)

        #expect(cell.editorIfCreated == nil)
        #expect(cell.restLinePadding(for: field) == 2)
        #expect(cell.editorIfCreated == nil)

        let editor = try #require(cell.fieldEditor(for: field) as? OmnibarFieldEditor)
        #expect(cell.editorIfCreated === editor)
        #expect(cell.fieldEditor(for: field) === editor)
    }
}
