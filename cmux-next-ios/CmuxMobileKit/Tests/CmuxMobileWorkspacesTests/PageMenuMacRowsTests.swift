import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxTabsKit

/// A tab's page menu holds the rows the Mac's tab menu holds, once (redundant-UI audit,
/// workspaces-26 and workspaces-27):
/// - no "All Workspaces": the top-left Back leaves the workspace on every tab, so the row did the
///   same thing twice (Reveal in Workspaces List, the Mac's Reveal Workspace in Sidebar, stays);
/// - Reopen / Delete Saved Tab Group… and Turn On / Off Prompt Queueing are palette-only rows on the
///   Mac (its catalog keeps them out of the tab menu), so the phone lists them in the command
///   palette and not in the menu.
@MainActor @Suite(.serialized) struct PageMenuMacRowsTests {
    static let leave = "All Workspaces"
    static let reveal = "Reveal in Workspaces List"
    static let saved = ["Reopen Saved Tab Group…", "Delete Saved Tab Group…"]
    static let queueing = ["Turn On Prompt Queueing", "Turn Off Prompt Queueing"]

    func make(on tab: String) -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": tab]))
        store.requestOpen(tabID: tab, in: "ws-cmux")
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        return (store, WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: creator))
    }

    func menuTitles(_ source: WorkspaceTabsSource, _ id: String) throws -> [String] {
        let tab = try #require(source.tabs.first { $0.id == id })
        return source.pageMenu(for: tab).flatMap { $0 }.map(\.title)
    }

    /// Agent, terminal and browser tabs: no All Workspaces row; Reveal in Workspaces List stays.
    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func noAllWorkspacesRow(_ id: String) throws {
        let (_, source) = make(on: id)
        let titles = try menuTitles(source, id)
        #expect(!titles.contains(Self.leave), "\(id): Back already leaves the workspace")
        #expect(titles.contains(Self.reveal), "\(id): Reveal in Workspaces List stays")
        #expect(!source.paletteActions().map(\.title).contains(Self.leave))
    }

    /// The saved-group rows leave every tab's menu and stay in the palette.
    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func savedGroupRowsArePaletteOnly(_ id: String) throws {
        let (_, source) = make(on: id)
        let titles = try menuTitles(source, id)
        for row in Self.saved { #expect(!titles.contains(row), "\(id): \(row) is the palette's") }
        #expect(source.activeTabID == id)
        let palette = source.paletteActions().map(\.title)
        for row in Self.saved { #expect(palette.contains(row), "\(id): \(row) stays searchable") }
    }

    /// Prompt Queueing is one setting for every chat: not in an agent tab's menu, in the palette
    /// while an agent tab is on screen (as before), and nowhere for a terminal.
    @Test func promptQueueingIsPaletteOnly() throws {
        let (_, chat) = make(on: "t-claude")
        let titles = try menuTitles(chat, "t-claude")
        #expect(!titles.contains { Self.queueing.contains($0) })
        let row = try #require(chat.paletteActions().first { $0.id == "menu.chat.toggleQueueing" })
        #expect(Self.queueing.contains(row.title))

        let (_, terminal) = make(on: "t-zsh")
        #expect(!terminal.paletteActions().contains { $0.id == "menu.chat.toggleQueueing" })
    }
}
#endif
