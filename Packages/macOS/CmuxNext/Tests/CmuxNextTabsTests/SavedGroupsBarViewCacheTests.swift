import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

@MainActor @Suite struct SavedGroupsBarViewCacheTests {
    @Test func cachesSyncLayoutAndScrollUpdates() {
        let model = SavedGroupsBarModel(groups: [
            SavedTabGroupItem(id: TabGroupID("g1"), name: "Frontend", colorToken: .blue, tabCount: 3),
            SavedTabGroupItem(id: TabGroupID("g2"), name: "Backend", colorToken: .green, tabCount: 4),
            SavedTabGroupItem(id: TabGroupID("g3"), name: "Docs", colorToken: .orange, tabCount: 2),
        ])
        let bar = SavedGroupsBarView(model: model)
        bar.frame = NSRect(x: 0, y: 0, width: 120, height: SavedGroupsBarView.preferredHeight)

        var syncCalls = 0
        var layoutPasses = 0
        var scrollApplies = 0
        bar.onSync = { syncCalls += 1 }
        bar.onLayoutPass = { layoutPasses += 1 }
        bar.onApplyScroll = { scrollApplies += 1 }

        bar.sync()
        bar.sync()
        #expect(syncCalls == 1)

        bar.layout()
        bar.layout()
        #expect(layoutPasses == 1)
        #expect(scrollApplies == 1)

        // Scrolling by a non-zero offset when overflowing updates scroll once.
        if bar.maxScrollOffset > 0 {
            _ = bar.scroll(by: 16)
            #expect(scrollApplies == 2)
            _ = bar.scroll(by: 0)
            #expect(scrollApplies == 2)
        }

        // Updating model groups invalidates SyncKey and LayoutKey cleanly.
        model.groups.append(SavedTabGroupItem(id: TabGroupID("g4"), name: "Infra", colorToken: .purple, tabCount: 1))
        bar.sync()
        #expect(syncCalls == 2)
        bar.layout()
        #expect(layoutPasses == 2)
    }
}
