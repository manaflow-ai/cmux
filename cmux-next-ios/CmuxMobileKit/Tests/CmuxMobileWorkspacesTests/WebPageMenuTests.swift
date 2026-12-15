#if os(iOS)
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

/// A web page's ≡ (its bottom row's menu) beside the tab drawer: short, one line a row, no
/// dimmed rows, and every row the drawer lists still reachable (Aziz, 2026-12-13: the menu "looks
/// deformed": about 14 rows, two-line titles such as "Mirror from Aziz's MacBook Pro (NIGH…", a
/// disabled Open in Safari, over the bottom row).
@MainActor @Suite(.serialized) struct WebPageMenuTests {
    func make() -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        return (store, WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: PageMenuVariantsTests.GhosttyLikeTerminal(),
                                           creator: creator))
    }

    @Test func theMenuIsShortAndKeepsEveryDrawerRowReachable() throws {
        let (_, source) = make()
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        source.activate(docs.id)
        let menu = source.webPageMenu(for: docs)
        let top = menu.flatMap { $0 }
        // The page's tools first, More, Close Tab last.
        #expect(top.count <= 8, "\(top.map(\.title))")
        #expect(top.first?.id == "browser.find" || top.first?.id == "Copy Link", "\(top.map(\.title))")
        #expect(menu.last?.map(\.id) == [WorkspaceTabsSource.closeTabItemID])
        #expect(top.contains { $0.id == WorkspaceTabsSource.shareItemID })
        // Reload is the row's own ⟳, never a menu row.
        #expect(!top.contains { $0.id == WorkspaceTabsSource.reloadTitle })
        let more = try #require(top.first { $0.id == WorkspaceTabsSource.moreItemID })
        let inMore = Set(more.children.flatMap { $0 }.map(\.id))
        for id in ["Rename Tab…", "Move Tab to Workspace…", "Hard Reload", WorkspaceTabsSource.paletteItemID] {
            #expect(inMore.contains(id), "\(id) in More: \(inMore)")
        }
        // Every row the drawer lists that can run now is here, at the top or in More.
        let drawer = Set(source.drawerMenu(for: docs).flatMap { $0 }.filter(\.isEnabled).map(\.id)).subtracting([WorkspaceTabsSource.reloadTitle])
        let reachable = Set(top.map(\.id)).union(inMore)
        #expect(drawer.isSubset(of: reachable), "missing \(drawer.subtracting(reachable))")
    }

    /// Short titles only at the top (no Mac name in them), and no disabled row anywhere.
    @Test func noLongTitlesAndNoDisabledRows() throws {
        let (store, source) = make()
        let macID = try #require(store.workspace(id: "ws-cmux")?.macID)
        for t in store.teams.indices {
            for m in store.teams[t].macs.indices where store.teams[t].macs[m].id == macID {
                store.teams[t].macs[m].name = "Aziz's MacBook Pro (NIGHTLY, very long name)"
            }
        }
        #expect(source.macName.hasPrefix("Aziz's MacBook Pro"))
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        source.activate(docs.id)
        let menu = source.webPageMenu(for: docs)
        let top = menu.flatMap { $0 }
        let all = top + top.flatMap { $0.children.flatMap { $0 } }
        let disabled = all.filter { !$0.isEnabled }.map(\.title)
        #expect(disabled.isEmpty, "\(disabled)")
        for item in top {
            #expect(item.title.count <= 18, "\(item.title) is long")
            #expect(!item.title.contains("MacBook"), "\(item.title)")
        }
    }

    /// A page with no web address (a Mac file, an empty tab): no Open in Safari, Share… or Copy Link
    /// rows that could not run, instead of dimmed ones.
    @Test func aPageWithNoWebAddressLeavesOutItsWebRows() throws {
        let (store, source) = make()
        store.updateWorkspace("ws-cmux") { ws in
            if let i = ws.tabs.firstIndex(where: { $0.id == "t-docs" }) { ws.tabs[i].url = nil; ws.tabs[i].subtitle = nil }
        }
        let docs = try #require(source.tabs.first { $0.id == "t-docs" })
        source.activate(docs.id)
        let ids = source.webPageMenu(for: docs).flatMap { $0 }.map(\.id)
        #expect(!ids.contains("Open in Safari"), "\(ids)")
        #expect(!ids.contains(WorkspaceTabsSource.shareItemID), "\(ids)")
        #expect(ids.last == WorkspaceTabsSource.closeTabItemID)
    }
}
#endif
