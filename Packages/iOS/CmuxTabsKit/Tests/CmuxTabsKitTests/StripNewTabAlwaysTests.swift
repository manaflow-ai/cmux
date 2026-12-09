#if os(iOS)
@testable import CmuxTabsKit
import Testing

/// The strip's New Tab chip is part of the row whatever the source can make (Aziz, 2026-12-09:
/// the + "often disappears when the connection isn't active"): the row is the tabs, then New Tab,
/// with or without options; only a workspace with no tab on screen has no row at all.
struct StripNewTabAlwaysTests {
    private func tab(_ id: String) -> TabsKitTab {
        TabsKitTab(id: id, kind: .terminal, title: id, address: .placeholder(id))
    }

    @Test func newTabEndsEveryRow() {
        let tabs = [tab("a"), tab("b"), tab("c")]
        for active in ["a", "b", "c"] {
            let row = StripEntry.row(tabs, activeID: active, activeTab: tabs.first { $0.id == active })
            #expect(row.map(\.id) == ["a", "b", "c", PagedTabStrip.newTabID])
        }
        let one = StripEntry.row([tab("a")], activeID: "a", activeTab: tab("a"))
        #expect(one.map(\.id) == ["a", PagedTabStrip.newTabID])
    }

    @Test func anActiveTabTheListMissesStillHasNewTab() {
        let row = StripEntry.row([], activeID: "x", activeTab: tab("x"))
        #expect(row.map(\.id) == ["x", PagedTabStrip.newTabID])
    }

    @Test func noTabOnScreenIsNoRow() {
        #expect(StripEntry.row([tab("a")], activeID: nil, activeTab: nil).isEmpty)
    }
}
#endif
