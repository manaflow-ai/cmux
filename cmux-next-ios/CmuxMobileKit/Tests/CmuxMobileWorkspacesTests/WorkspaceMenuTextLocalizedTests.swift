#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces row and group menus handed English literals to UIKit, so they read English on every
/// phone. Their titles come from the Workspaces and Model catalogs now; English is unchanged.
@MainActor @Suite struct WorkspaceMenuTextLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(WorkspaceMenuText.rename == "Rename")
        #expect(WorkspaceMenuText.closeWorkspace == "Close Workspace")
        #expect(WorkspaceMenuText.showMac("Studio") == "Show Studio")
        #expect(WorkspaceBulkClose.others.title == "Close Other Workspaces")
        #expect(WorkspaceSortKey.lastUsed.shortTitle == "By Last Used")
        #expect(NewWorkspacePlacement.top.title == "New Workspace at Top")
        #expect(WorkspaceCreator.duplicateTitle == "Duplicate Workspace")
        #expect(ChiefMessageAbout.menuTitle == "Mention in Chief…")
    }

    @Test func everyMenuTitleIsTranslated() throws {
        let catalogs: [(Bundle, String)] = [(WorkspaceTabsSource.catalogBundle, "Workspaces"), (WorkspaceBulkClose.catalogBundle, "Model")]
        for (bundle, name) in catalogs {
            for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
                let path = try #require(bundle.path(forResource: language, ofType: "lproj"), "\(name) \(language)")
                let table = try #require(Bundle(path: path))
                let keys = Self.keys(in: name)
                #expect(!keys.isEmpty)
                for key in keys {
                    let line = table.localizedString(forKey: key, value: "-", table: nil)
                    #expect(line != "-" && line != key, "\(name) \(language) has no \(key)")
                }
            }
        }
        let path = try #require(WorkspaceTabsSource.catalogBundle.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        #expect(german.localizedString(forKey: "mobile.workspaces.menu.closeWorkspace", value: "-", table: nil) == "Arbeitsbereich schließen")
    }

    static func keys(in catalog: String) -> [String] {
        catalog == "Workspaces"
            ? ["rename", "closeWorkspace", "appearance", "options", "markRead", "markUnread", "copyLink", "ungroup", "showMac"]
                .map { "mobile.workspaces.menu.\($0)" }
            : ["moveAbove", "sortByName", "byName", "closeOthers", "moveToTop", "newAbove", "mentionInChief", "duplicate"]
                .map { "mobile.workspaces.menu.\($0)" }
    }
}
#endif
