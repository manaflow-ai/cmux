@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import AppKit
import CmuxNextActions
import Testing

/// Screen Sharing is found only in the command palette (Lawrence 2026-12-07: "hide screen sharing from new tab page
/// like context menu and plus button whatever, like make it so it is only discoverable through cmd shift p"):
/// no right-click, + or New Tab menu row, no menu bar row and no New Tab page row. The action itself stays: the
/// palette lists it, its key and the CLI run it (``ActionID/isPaletteOnly``). The menu bar keeps a hidden File item, so
/// Cmd-Shift-S still works in windows the key router does not decide keys for (the floating chat, a browser popup).
@MainActor
struct ScreenSharingPaletteOnlyTests {
    private static let screen: ActionID = "macScreen.open"

    private actor NoPageHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Every item of an `NSMenu` that runs an action, its submenus included.
    private static func actionItems(_ menu: NSMenu) -> [(id: ActionID, item: NSMenuItem)] {
        menu.items.flatMap { item -> [(id: ActionID, item: NSMenuItem)] in
            (ActionRegistry.menuRun(of: item).map { [(id: $0.id, item: item)] } ?? []) + (item.submenu.map(actionItems) ?? [])
        }
    }

    /// Every action id an `NSMenu` runs, its submenus included.
    private static func runs(_ menu: NSMenu) -> [ActionID] { actionItems(menu).map(\.id) }

    @Test func noMenuOffersScreenSharing() throws {
        _ = NSApplication.shared
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        registry.bind(Self.screen, invoke: { _ in })
        // The catalog still places it (the rule, not the data, hides it), so these menus would show it without the rule.
        let placed = try #require(registry.descriptor(for: Self.screen)).surfacePlan.contextMenus.map(\.context)
        #expect(Set(placed).isSuperset(of: [.newTab, .pane, .tab]))
        for context in ActionMenuContext.allCases {
            let ids = ContextMenuCatalog.shared.referencedIDs(registry.contextMenuEntries(for: context))
            #expect(!ids.contains(Self.screen), "\(context) offers Screen Sharing")
        }
        // The + button and the New Tab ⌄ menu, as drawn.
        let plus = registry.makePaneCreationMenu(target: ActionTargetRef(kind: .pane, id: "p1"))
        #expect(!Self.runs(plus).contains(Self.screen))
        #expect(Self.runs(plus).contains("newSurface"), "the + menu is drawn")
        // The menu bar: one hidden File item, which holds Cmd-Shift-S and shows no row.
        let bar = MainMenu.make(registry: registry)
        let screenItems = Self.actionItems(bar).filter { $0.id == Self.screen }.map(\.item)
        #expect(screenItems.count == 1)
        #expect(screenItems.allSatisfy { $0.isHidden && $0.allowsKeyEquivalentWhenHidden })
        #expect(screenItems.first?.keyEquivalent.lowercased() == "s", "Cmd-Shift-S works from the menu bar in every window")
        // AppKit validates the item before File opens and before a key equivalent runs: it stays hidden.
        for item in screenItems {
            item.menu?.update()
            #expect(item.isHidden, "validation shows Screen Sharing in File again")
        }
        #expect(Self.runs(bar).contains("remote.connect"), "File is drawn")
    }

    @Test func theNewTabPageNeitherListsNorRunsScreenSharing() async {
        #expect(!AgentPaneOmnibar.Action.pageMayRun(Self.screen.rawValue))
        let listed = [AgentPaneOmnibar.Action(id: Self.screen.rawValue, title: "Screen Sharing")]
        let model = AgentPaneModel(host: NoPageHost(), newTab: AgentPaneNewTab(kind: .agent, omnibar: AgentPaneOmnibar(actions: listed)))
        var ran: [String] = []
        model.onAppAction = { id, _ in ran.append(id) }
        #expect(await model.respond(to: .appAction(Self.screen.rawValue))["ok"] as? Bool != true)
        #expect(ran.isEmpty)
    }

    @Test func thePaletteStillOffersScreenSharingWithItsKeyAndCLI() throws {
        let open = try #require(ActionCatalog.all.first { $0.id == Self.screen })
        #expect(open.isPaletteVisible)
        #expect(open.surfacePlan.palette.isOffered)
        #expect(open.defaultShortcut != nil, "Cmd-Shift-S stays")
        #expect(!open.cliName.isEmpty)
    }
}
