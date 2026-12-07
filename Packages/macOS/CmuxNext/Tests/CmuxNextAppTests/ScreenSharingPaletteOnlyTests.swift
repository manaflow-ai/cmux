@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import AppKit
import CmuxNextActions
import Testing

/// Screen Sharing is found only in the command palette (Lawrence 2026-12-07: "hide screen sharing from new tab page
/// like context menu and plus button whatever, like make it so it is only discoverable through cmd shift p"):
/// no right-click, + or New Tab menu row, no menu bar row and no New Tab page row. The action itself stays: the
/// palette lists it, its key and the CLI run it (``PaletteOnlyActions``).
@MainActor
struct ScreenSharingPaletteOnlyTests {
    private static let screen: ActionID = "macScreen.open"

    private actor NoPageHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Every action id an `NSMenu` runs, its submenus included.
    private static func runs(_ menu: NSMenu) -> [ActionID] {
        menu.items.flatMap { item -> [ActionID] in
            (ActionRegistry.menuRun(of: item).map { [$0.id] } ?? []) + (item.submenu.map(runs) ?? [])
        }
    }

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
        // The menu bar.
        let bar = MainMenu.make(registry: registry)
        #expect(!Self.runs(bar).contains(Self.screen))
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
