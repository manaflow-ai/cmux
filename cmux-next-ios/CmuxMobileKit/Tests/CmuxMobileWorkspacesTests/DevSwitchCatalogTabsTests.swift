#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Testing

/// The `tabs.history` switch's catalog entry and CmuxTabsKit's reader agree: the same key, every
/// style listed once, and the catalog's default is what ships.
@Suite struct DevSwitchCatalogTabsTests {
    @Test func tabHistoryCatalogMatchesTabsKit() throws {
        let entry = try #require(DevSwitches.named("tabs.history"))
        #expect(entry.key == TabsKitHistoryStyle.defaultsKey)
        #expect(Set(entry.options.map(\.value)) == Set(TabsKitHistoryStyle.allCases.map(\.rawValue)))
        #expect(entry.options.count == TabsKitHistoryStyle.allCases.count)
        #expect(entry.defaultValue == TabsKitHistoryStyle.shipped.rawValue)
        for style in TabsKitHistoryStyle.allCases { #expect(entry.label(of: style.rawValue) == style.title) }
    }

    /// `tabs.quickSlide`: the catalog lists every prototype WorkspaceScreen accepts, with
    /// CmuxTabsKit's labels, and its default is the DEBUG default WorkspaceScreen uses.
    @Test func quickSlideCatalogMatchesTabsKit() throws {
        let entry = try #require(DevSwitches.named("tabs.quickSlide"))
        #expect(entry.key == CmuxMobilePreferences.Key.quickSlide)
        #expect(Set(entry.options.map(\.value)) == Set(TabsKitQuickSlide.allCases.map(\.rawValue)))
        #expect(entry.options.count == TabsKitQuickSlide.allCases.count)
        #expect(entry.defaultValue == CmuxMobilePreferences.defaultQuickSlide)
        for mode in TabsKitQuickSlide.allCases { #expect(entry.label(of: mode.rawValue) == mode.label) }
    }
}
#endif
