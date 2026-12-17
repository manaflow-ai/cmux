#if canImport(Darwin)
import Foundation
import Testing
@testable import CmuxMobileModel

/// The Panes menu ("Split Right", "Swap Pane Left"), the Fork Conversation choices ("To the Right", "In a New
/// Tab"), the new-tab positions and a few other titles were English Strings returned from a switch, so a
/// German phone showed a German "Unterhaltung abzweigen" dialog over English buttons (2026-12-17). They come
/// from the Model catalog now; English is unchanged.
@Suite struct PaneTitlesLocalizedTests {
    @Test func englishIsUnchanged() {
        #expect(PaneSplit.allCases.map(\.title) == ["Split Right", "Split Down", "Split Left", "Split Up"])
        #expect(PaneSwap.left.title == "Swap Pane Left")
        #expect(ChatForkDestination.allCases.map(\.title)
            == ["To the Right", "To the Left", "Above", "Below", "In a New Column", "In a New Tab", "In a New Workspace"])
        #expect(DockEdge.top.title == "Top")
        #expect(NewTabPosition.afterCurrent.title == "New Tab to the Right")
        #expect(TaskLaunch.terminal.title == "Terminal")
    }

    @Test func everyLanguageHasTheWords() throws {
        let keys = ["mobile.panes.split.right", "mobile.panes.swap.left", "mobile.direction.toTheRight", "mobile.direction.below",
                    "mobile.panes.fork.tab", "mobile.panes.dock.top", "mobile.newTab.toRight", "mobile.account.method.password"]
        for language in ["de", "fr", "es", "ar", "ja", "ko", "zh-Hans", "zh-Hant"] {
            let path = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: language, ofType: "lproj"), "no \(language).lproj")
            let table = try #require(Bundle(path: path))
            for key in keys {
                let word = table.localizedString(forKey: key, value: "-", table: nil)
                #expect(word != "-" && word != key, "\(language) has no \(key)")
            }
        }
        let german = try #require(WorkspaceBulkClose.catalogBundle.path(forResource: "de", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(german.localizedString(forKey: "mobile.panes.fork.tab", value: "-", table: nil) == "In einem neuen Tab")
    }
}
#endif
