#if os(iOS)
@testable import CmuxTabsKit
import Observation
import SwiftUI
import Testing
import UIKit

/// The grid's More shows the host's own sections (`TabsDataSource.overviewMenu()`). What those
/// rows read (a workspace's pin, its Mac's groups and link) changes while the grid is on screen:
/// the rows are read in a view of their own, so a change re-runs the menu's rows and never the
/// grid, its cards or the page (as CMUX-15 found for the page menu, built in `TabsView.body`).
@MainActor @Suite(.serialized) struct OverviewMenuIsolationTests {
    @Observable @MainActor final class Source: TabsDataSource {
        var tabs = [TabsKitTab(id: "a", kind: .web, title: "A", address: .title("A"), features: [.pageMenu]),
                    TabsKitTab(id: "b", kind: .web, title: "B", address: .title("B"), features: [.pageMenu])]
        var activeTabID: TabsKitTab.ID? = "a"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        /// What a row of the host's sections reads, as a workspace's pin.
        var pinned = false
        @ObservationIgnored var overviewMenuCalls = 0
        @ObservationIgnored var contentCalls = 0
        @ObservationIgnored var tabsReads = 0

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View {
            contentCalls += 1
            return Color.clear
        }

        func overviewMenu() -> [TabsKitMenuSection] {
            overviewMenuCalls += 1
            return [TabsKitMenuSection(title: "cmux", [TabsKitMenuItem(title: pinned ? "Unpin" : "Pin", systemImage: "pin") {}])]
        }
    }

    func settle(_ window: UIWindow, frames: Int = 5) async {
        for _ in 0 ..< frames {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @Test func whatTheHostsRowsReadNeverReRunsTheGrid() async {
        let source = Source()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: TabsView(source: source, isShowingOverview: .constant(true)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // The zoom to the grid, and everything the grid does once it rests (its idle work comes
        // seconds later on a busy host): quiet for 2 s before anything is counted.
        await settle(window, frames: 90)
        var quiet = 0, last = source.contentCalls
        for _ in 0 ..< 1200 where quiet < 120 {
            await settle(window, frames: 1)
            quiet = source.contentCalls == last ? quiet + 1 : 0
            last = source.contentCalls
        }
        #expect(source.contentCalls > 0, "the tab view never rendered")
        #expect(quiet >= 120, "the grid never came to rest")
        let (content, menu) = (source.contentCalls, source.overviewMenuCalls)
        for _ in 0 ..< 20 {
            source.pinned.toggle()
            await settle(window)
        }
        #expect(source.contentCalls == content, "the menu's rows re-ran the page \(source.contentCalls - content) times")
        // At most once per change: the rows alone (none while the menu's rows are not made).
        #expect(source.overviewMenuCalls - menu <= 20, "the host's rows were read \(source.overviewMenuCalls - menu) times for 20 changes")
    }
}
#endif
