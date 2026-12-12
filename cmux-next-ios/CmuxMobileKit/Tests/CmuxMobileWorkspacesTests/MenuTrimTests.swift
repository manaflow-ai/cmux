import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

// WorkspaceTabsSource is iOS-only, and `ws-cmux` is DEBUG mock data: these run in the iOS
// simulator test pass.
#if os(iOS) && DEBUG
import CmuxTabsKit

/// Aziz, 2026-12-06, on the tab menus: "let's remove the Panes and Screens action since their
/// screens look ugly", and Send Message… says that it opens Chief with the tab referenced there.
/// Every tab menu (the page menu, the drawer out of the chip and the palette build on
/// `pageMenu`; the card's long press on `cardMenu`) has neither row, and the Chief row reads
/// Mention in Chief…, on a workspace whose Mac lists two panes and two screens.
@MainActor @Suite(.serialized) struct MenuTrimTests {
    @Test func tabMenusHaveNoPanesOrScreensAndTheChiefRowSaysChief() throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux",
                                         creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)))
        let ids = try #require(store.workspace(id: "ws-cmux")?.tabs.map(\.id))
        let last = try #require(ids.last)
        // What the old page menu showed as Panes (2) and Screens (2).
        store.updateWorkspace("ws-cmux") {
            $0.layout = WorkspaceLayout(screens: [WorkspaceLayout.Screen(id: 1, isActive: true, panes: [
                WorkspaceLayout.Pane(id: 1, tabIDs: Array(ids.dropLast()), activeTabID: ids[0], isFocused: true),
                WorkspaceLayout.Pane(id: 2, tabIDs: [last], activeTabID: last),
            ], root: .split(id: 9, axis: .horizontal, ratio: 0.5, first: .pane(1), second: .pane(2)))])
            $0.screens = [MacScreen(id: 1, isActive: true, activePane: 1, panes: [1], tabIDs: Array(ids.dropLast())),
                          MacScreen(id: 2, name: "logs", activePane: 2, panes: [2], tabIDs: [last])]
        }
        #expect(source.layout?.panes.count == 2 && source.workspace?.screens.count == 2)
        // A signed-in shell's Chief (the shell sets it; nothing else in this suite does).
        let compose = ChiefMessenger.shared.compose
        var mentioned: [ChiefMessageAbout] = []
        ChiefMessenger.shared.compose = { mentioned.append($0) }
        defer { ChiefMessenger.shared.compose = compose }
        let kinds: [(id: String, kind: WorkspaceTab.Kind)] = [("t-zsh", .terminal), ("t-docs", .browser), ("t-claude", .agent)]
        for (id, kind) in kinds {
            #expect(source.workspaceTab(id)?.kind == kind)
            let kit = try #require(source.tabs.first { $0.id == id })
            let page = source.pageMenu(for: kit).flatMap { $0 }
            for (menu, rows) in [("page", page), ("card", source.cardMenu(for: kit).flatMap { $0 })] {
                #expect(!rows.contains { ["panes", "screens"].contains($0.id) || $0.title.hasPrefix("Panes") || $0.title.hasPrefix("Screens") },
                        "\(id) \(menu) menu: \(rows.map(\.title))")
                #expect(!rows.contains { $0.title.hasPrefix("Send Message") }, "\(id) \(menu) menu: \(rows.map(\.title))")
            }
            let chief = try #require(page.first { $0.id == "tab.messageAbout" }, "\(id): no Chief row in \(page.map(\.title))")
            #expect(chief.title == "Mention in Chief…" && ChiefMessageAbout.menuTitle == "Mention in Chief…")
            chief.action()
            // Chief opens with a link to this tab in its message box.
            let tabLink = try #require(source.workspaceTab(id)?.linkIDs?.tab)
            #expect(mentioned.last?.link == "cmux://tab/\(tabLink)", "\(id)")
        }
        #expect(mentioned.count == kinds.count)
        // The palette lists the active tab's page menu rows: Mention in Chief…, no Panes or Screens.
        #expect(source.activeTabID != nil)
        let palette = source.paletteActions().map(\.title)
        #expect(palette.contains("Mention in Chief…"))
        #expect(!palette.contains { $0.hasPrefix("Panes") || $0.hasPrefix("Screens") || $0.hasPrefix("Send Message") }, "\(palette)")
    }
}
#endif
