#if os(iOS) && DEBUG
@testable import CmuxTabsKit
import CmuxMobileSupport
import Observation
import SwiftUI
import Testing
import UIKit

/// Aziz, 2026-12-18: menus make him "chase" their options. The tab grid's (+) New and More menus
/// were built inline in the grid's body, which reads the tabs: every title an agent sets and every
/// page load's progress ran it again, and built the menus again with it, open or not, so their
/// rows re-laid out under the finger. Each is its own view of plain values and kept actions now
/// (`OverviewNewTabMenu`, `OverviewMoreMenu`), equal from one run of the grid to the next.
@MainActor @Suite(.serialized) struct TabsGridMenusStillTests {
    @Observable @MainActor final class Source: TabsDataSource {
        var tabs = [TabsKitTab(id: "a", kind: .web, title: "A", address: .title("A"), features: [.pageMenu]),
                    TabsKitTab(id: "b", kind: .web, title: "B", address: .title("B"), features: [.pageMenu])]
        var activeTabID: TabsKitTab.ID? = "a"
        // Two kinds: (+) is a menu.
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web),
                             TabsKitNewTabOption(id: "term", title: "New Terminal", systemImage: "terminal", kind: .web)]

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View { Color.clear }
    }

    func settle(_ window: UIWindow, frames: Int = 5) async {
        for _ in 0 ..< frames {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @Test func tabTitlesDoNotRebuildTheGridsMenus() async {
        let source = Source()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: TabsView(source: source, isShowingOverview: .constant(true)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // The zoom to the grid and its idle work, before anything is counted.
        await settle(window, frames: 120)
        // This grid's own More: other suites open grids in the same process.
        let moreProbe = OverviewMoreMenu<Source>.probe(source)
        let new = MenuBuildProbe.count("tabs.grid.new"), more = MenuBuildProbe.count(moreProbe)
        #expect(new > 0, "the grid's (+) menu was never built")
        #expect(more > 0, "the grid's More menu was never built")
        // Twenty titles an agent sets on a tab (each re-runs the grid).
        for n in 1 ... 20 {
            source.tabs[1].title = "B \(n)"
            await settle(window)
        }
        #expect(MenuBuildProbe.count("tabs.grid.new") == new,
                "(+) was built \(MenuBuildProbe.count("tabs.grid.new") - new) more times over 20 tab title changes")
        #expect(MenuBuildProbe.count(moreProbe) == more,
                "More was built \(MenuBuildProbe.count(moreProbe) - more) more times over 20 tab title changes")
    }
}
#endif
