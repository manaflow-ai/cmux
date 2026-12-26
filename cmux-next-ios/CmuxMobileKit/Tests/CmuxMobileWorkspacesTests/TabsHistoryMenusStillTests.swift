#if os(iOS) && DEBUG
@testable import CmuxTabsKit
import CmuxMobileSupport
import Observation
import SwiftUI
import Testing
import UIKit

/// Aziz, 2026-12-18: menus make him "chase" their options. A page's back and forward history
/// menus (a hold on ‹ or ›) were declared in the toolbar, which runs again with every run of the
/// tab view, and the tab view reads every tab: each title an agent sets in another tab built the
/// history menus again, open or not.
@MainActor @Suite(.serialized) struct TabsHistoryMenusStillTests {
    @Observable @MainActor final class Source: TabsDataSource {
        // The page on screen has somewhere to go back and forward to (its ‹ › show).
        var tabs = [TabsKitTab(id: "a", kind: .web, title: "A", address: .title("A"),
                               navigation: TabsKitNavigationState(canGoBack: true, canGoForward: true)),
                    TabsKitTab(id: "b", kind: .web, title: "B", address: .title("B"))]
        var activeTabID: TabsKitTab.ID? = "a"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        var providesHistoryMenus: Bool { true }

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View { Color.clear }
        func history(_ direction: TabsKitHistoryDirection, for id: TabsKitTab.ID) -> [TabsKitHistoryItem] {
            [TabsKitHistoryItem(id: "\(direction)-1", title: "Earlier page"), TabsKitHistoryItem(id: "\(direction)-2", title: "First page")]
        }
    }

    func settle(_ window: UIWindow, frames: Int = 5) async {
        for _ in 0 ..< frames {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @Test func anotherTabsTitlesDoNotRebuildTheHistoryMenus() async throws {
        let source = Source()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: TabsView(source: source, isShowingOverview: .constant(false)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await settle(window, frames: 120)
        let built = MenuBuildProbe.count("tabs.history")
        try #require(built > 0, "the page's history menus were never built")
        // Twenty titles an agent sets on the other tab (each re-runs the tab view).
        for n in 1 ... 20 {
            source.tabs[1].title = "B \(n)"
            await settle(window)
        }
        #expect(MenuBuildProbe.count("tabs.history") == built,
                "the history menus were built \(MenuBuildProbe.count("tabs.history") - built) more times over 20 title changes of another tab")
    }
}
#endif
