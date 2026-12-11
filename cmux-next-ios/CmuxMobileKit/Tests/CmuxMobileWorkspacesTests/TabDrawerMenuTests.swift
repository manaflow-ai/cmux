import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
@testable import CmuxTabsKit

/// The tab's drawer (out of its chip; the page menu beside it lists the same rows) holds about
/// half of the tab's whole list, `pageMenu(for:)` (Aziz, 2026-12-05: "keep only valuable ones and
/// cut the item count by about half"), and is that list with rows taken out and nothing else
/// changed (Aziz, 2026-12-07: "i just wanted you to do trimming, not to change the look of
/// things"). What it leaves out is still a row of the command palette, which the drawer's own
/// Command Palette… row opens.
@MainActor @Suite struct TabDrawerMenuTests {
    /// The mock `ws-cmux` (an agent, a terminal, a web page) on a Mac whose tabs this phone edits.
    func make(_ tab: String) throws -> (WorkspaceTabsSource, TabsKitTab) {
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": tab]))
        store.requestOpen(tabID: tab, in: "ws-cmux")
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: RecordingTerminalContent(),
                                         creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)))
        return (source, try #require(source.tabs.first { $0.id == tab }))
    }

    /// The drawer's groups for the tab, as the kit asks for them.
    func drawer(_ source: WorkspaceTabsSource, _ kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        source.pageMenu(for: kit, from: .tabDrawer)
    }

    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func theMenuIsAboutHalfOfTheTabsActions(_ tab: String) throws {
        let (source, kit) = try make(tab)
        let menu = drawer(source, kit).flatMap { $0 }
        let all = source.pageMenu(for: kit).flatMap { $0 }
        #expect(menu.count <= 20, "a tab's menu is at most twenty rows: \(menu.map(\.title))")
        // About half: six rows in ten at most.
        #expect(menu.count * 10 <= all.count * 6, "\(menu.count) of \(all.count) rows: \(menu.map(\.title))")
        #expect(Set(menu.map(\.id)).count == menu.count, "no row twice")
    }

    /// Trimming only: each group of the menu is a group of the whole list with rows taken out. The
    /// rows that stay are in the same order, under the same title and glyph, and no two groups
    /// are joined or reordered.
    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func theMenuIsTheWholeListWithRowsTakenOut(_ tab: String) throws {
        let (source, kit) = try make(tab)
        let all = source.pageMenu(for: kit)
        let menu = drawer(source, kit)
        func look(_ items: [TabsKitMenuItem]) -> [String] { items.map { "\($0.id)|\($0.title)|\($0.systemImage)|\($0.isDestructive)" } }
        var from = 0
        for group in menu {
            let rows = look(group)
            // The next group of the whole list that holds these rows, in this order.
            let match = all[from...].firstIndex { whole in
                var rest = look(whole)[...]
                return rows.allSatisfy { row in
                    guard let at = rest.firstIndex(of: row) else { return false }
                    rest = rest[(at + 1)...]
                    return true
                }
            }
            let index = try #require(match, "\(group.map(\.title)) is no group of the whole list after group \(from)")
            from = index + 1
        }
        #expect(menu.flatMap { $0 }.contains { $0.id == WorkspaceTabsSource.paletteItemID }, "the menu opens the palette, which lists the rest")
        #expect(menu.last?.map(\.title) == ["Close Tab"], "Close Tab stands alone at the end")
    }

    /// What left the menu is still found: the palette lists every action of the tab.
    @Test func thePaletteKeepsWhatTheMenuLeftOut() throws {
        let (source, kit) = try make("t-zsh")
        let menu = Set(drawer(source, kit).flatMap { $0 }.map(\.title))
        let palette = Set(source.paletteActions().map(\.title))
        for title in ["Copy Directory", "Copy Tab Link", "Copy Tab ID", "New Tab to the Right",
                      "Move Tab to New Workspace", "Reopen Saved Tab Group…", "Delete Saved Tab Group…", "Reveal in Workspaces List"] {
            #expect(!menu.contains(title), "\(title) left the menu")
            #expect(palette.contains(title), "\(title) is a palette row")
        }
    }

    /// The drawer's bar under its header is as it was before the cut (Aziz, 2026-12-06: "dont
    /// change the top horizontal bar"): the buttons the tab's whole list gives it by the drawer's
    /// rule, whatever the menu's rows are.
    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func theBarIsAsItWas(_ tab: String) throws {
        let (source, kit) = try make(tab)
        let all = source.pageMenu(for: kit)
        let before = TabDrawerLayout.split(all, title: \.title, id: \.id).quick.map(\.id)
        let bar = try #require(source.drawerBar(for: kit)).map(\.id)
        #expect(bar == before)
        #expect(bar.count <= TabDrawerLayout.quickCount)
        #expect(Set(bar).isSubset(of: Set(all.joined().map(\.id))))
    }

    /// An agent's bar: Agent Edits, Session Info and Copy…, after Show Terminal on half of a pair.
    @Test func anAgentsBar() throws {
        let (source, kit) = try make("t-claude")
        let bar = try #require(source.drawerBar(for: kit)).map(\.id).filter { $0 != "tab.toggleTerminalChat" }
        #expect(bar == Array(["Agent Edits", "chat.sessionInfo", "chat.copy"].prefix(bar.count)))
        #expect(bar.count >= 2)
    }

    /// The page menu beside the drawer lists the drawer's rows; with no drawer beside it (horizontal
    /// tabs off) it lists every row, as it did.
    @Test(arguments: ["t-claude", "t-zsh", "t-docs"])
    func thePageMenuBesideTheDrawerIsTheDrawers(_ tab: String) throws {
        let (source, kit) = try make(tab)
        let rows = drawer(source, kit).map { $0.map(\.id) }
        #expect(source.pageMenu(for: kit, from: .pageMenu(besideDrawer: true)).map { $0.map(\.id) } == rows)
        #expect(source.pageMenu(for: kit, from: .pageMenu(besideDrawer: false)).map { $0.map(\.id) } == source.pageMenu(for: kit).map { $0.map(\.id) })
    }

    /// One move stays: Move Tab to Workspace…, as the whole list has it. Move Tab to New Workspace
    /// is a palette row.
    @Test func oneMoveRowStays() throws {
        let (source, kit) = try make("t-zsh")
        let menu = drawer(source, kit).flatMap { $0 }
        #expect(menu.filter { $0.title.hasPrefix("Move Tab") }.map(\.title) == ["Move Tab to Workspace…"])
        try #require(menu.first { $0.title == "Move Tab to Workspace…" }).action()
        #expect(source.movingTab?.id == "t-zsh")
    }

    /// The name and group rows are the whole list's own: Clear Tab Name for a tab a person named,
    /// New Tab Group while the workspace has no group to add the tab to.
    @Test func renameAndGroupRows() throws {
        let (source, kit) = try make("t-zsh")
        #expect(!drawer(source, kit).flatMap { $0 }.contains { $0.title == "Clear Tab Name" })
        let store = source.store
        let ws = try #require(store.workspaces.firstIndex { $0.id == "ws-cmux" })
        let index = try #require(store.workspaces[ws].tabs.firstIndex { $0.id == kit.id })
        store.workspaces[ws].tabs[index].hasCustomName = true
        source.refreshTabs()
        let titles = drawer(source, kit).flatMap { $0 }.map(\.title)
        #expect(titles.contains("Rename Tab…") && titles.contains("Clear Tab Name"))
        #expect(titles.contains("New Tab Group") && !titles.contains("Add Tab to Group…"))
    }

    /// A tab this phone just named is named at once: its menu has Clear Tab Name before the Mac's
    /// list says so, and clearing shows the title it had.
    @Test func aRenamedTabCanBeClearedAtOnce() async throws {
        let (source, kit) = try make("t-zsh")
        #expect(source.workspaceTab(kit.id)?.hasCustomName != true)
        await source.rename(kit.id, to: "builds")
        #expect(source.workspaceTab(kit.id)?.title == "builds")
        #expect(source.workspaceTab(kit.id)?.hasCustomName == true)
        #expect(drawer(source, kit).flatMap { $0 }.contains { $0.title == "Clear Tab Name" })
        await source.clearName(kit.id)
        #expect(source.workspaceTab(kit.id)?.title == "zsh")
        #expect(source.workspaceTab(kit.id)?.hasCustomName == false)
    }
}
#endif
