#if os(iOS)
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
}
#endif
