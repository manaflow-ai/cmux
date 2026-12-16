import Foundation
import Testing
@testable import CmuxMobileModel

/// Tab group menu items, the saved-group chooser's title and its two messages come from the Model
/// catalog with the Mac's own translations. They were literals: a German phone's page menu read
/// "New Tab Group", and the group-failure toast quoted the English title. Ids stay English.
@Suite struct TabGroupMenuTitleTests {
    @Test func englishIsUnchanged() {
        let titles: [(TabGroupEdit, String)] = [
            (.create, "New Tab Group"), (.add(group: ""), "Add Tab to Group…"), (.remove, "Remove Tab from Group"),
            (.rename(""), "Rename Tab Group…"), (.ungroup, "Ungroup Tabs"), (.close, "Close Tab Group"),
            (.save, "Pin Group"), (.unsave, "Unpin Group"), (.setColor(""), "Set Tab Group Color…"),
            (.setIcon(""), "Set Tab Group Icon…"), (.setIcon(nil), "Remove Tab Group Icon"),
            (.setCollapsed(true), "Collapse Tab Group"), (.setCollapsed(false), "Expand Tab Group"),
            (.moveLeft, "Move Tab Group Left"), (.moveRight, "Move Tab Group Right"),
            (.moveToColumn, "Move Tab Group to New Column"), (.moveToNewWorkspace, "Move Tab Group to New Workspace"),
            (.moveToWorkspace(""), "Move Tab Group to Workspace…"),
        ]
        for (edit, english) in titles { #expect(edit.title == english) }
        #expect(SavedTabGroupAction.reopen.title == "Reopen Saved Tab Group…")
        #expect(SavedTabGroupAction.delete.title == "Delete Saved Tab Group…")
        #expect(SavedTabGroupAction.alreadyOpen == "The saved group is already open.")
        #expect(SavedTabGroupAction.gone == "That saved tab group no longer exists.")
    }

    @Test func idsStayEnglish() {
        #expect(TabGroupEdit.create.menuID == "New Tab Group")
        #expect(TabGroupEdit.add(group: "x").menuID == "Add Tab to Group…")
        #expect(TabGroupEdit.remove.menuID == "Remove Tab from Group")
        #expect(SavedTabGroupAction.reopen.menuID == "Reopen Saved Tab Group…")
    }

    @Test func sheetTitleDropsOnlyAnEllipsis() {
        #expect(SavedTabGroupAction.reopen.sheetTitle == "Reopen Saved Tab Group")
        #expect(SavedTabGroupAction.delete.sheetTitle == "Delete Saved Tab Group")
    }

    #if os(iOS)
    /// The catalog is compiled only in the Apple build; Linux reads the English defaults above.
    @Test func germanComesFromTheCatalog() throws {
        let path = try #require(Bundle.module.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("mobile.tabGroup.menu.create") == "Neue Tabgruppe")
        #expect(de("mobile.tabGroup.menu.savedAlreadyOpen") == "Die gespeicherte Gruppe ist bereits geöffnet.")
    }
    #endif
}
