import AppKit
@testable import CmuxNextActions
import Testing

/// u5402 (Oct 20): "Make sure we can send messages in the iMessage UI via right clicking." The
/// right-click on a workspace, a tab and an agent chat offers Send Message… (the Chief's chat,
/// about it); selected text in a terminal or a page offers Send To… (Send to Chief is gone,
/// Lawrence 2026-12-01: Send To… reaches Chief too); the palette and `cmux chat send` (and so
/// MCP) offer Send Message To…. Each row runs its catalog
/// action through the registry, with the right-clicked object as its target.
@MainActor
struct HomeSendMessageMenuTests {
    typealias Run = (id: ActionID, target: ActionTargetRef?, arguments: [String: ActionValue])

    private func allActions(_ menu: NSMenu) -> [Run] {
        menu.items.flatMap { item in
            (ActionRegistry.menuRun(of: item).map { [$0] } ?? []) + (item.submenu.map(allActions) ?? [])
        }
    }

    private func menu(_ context: ActionMenuContext, _ target: ActionTargetRef?, arguments: [String: ActionValue] = [:]) -> NSMenu {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["home.messageAbout", "home.sendSelectionTo"] { registry.bind(id, invoke: { _ in }) }
        registry.context = ActionContext(rawValue: .max)
        return registry.makeContextMenu(for: context, target: target, entries: ContextMenuCatalog.shared.entries(for: context),
                                        implied: [], arguments: arguments)
    }

    @Test func anAgentChatMenuOffersSendMessage() throws {
        let target = ActionTargetRef(kind: .tab, id: "tab_agent")
        let run = try #require(allActions(menu(.agentChat, target)).first { $0.id == "home.messageAbout" }, "agentChat has no Send Message…")
        #expect(run.target == target)
    }

    /// Workspace and tab right-click menus omit Send Message… after the Menu Redesign; it stays in the
    /// agent chat menu, palette, and CLI.
    @Test func workspaceAndTabMenusOmitSendMessage() {
        let ws = allActions(menu(.workspaceRow, ActionTargetRef(kind: .workspace, id: "ws_1"))).map(\.id)
        let tab = allActions(menu(.tab, ActionTargetRef(kind: .tab, id: "tab_1"))).map(\.id)
        #expect(!ws.contains("home.messageAbout"))
        #expect(!tab.contains("home.messageAbout"))
    }

    @Test(arguments: [ActionMenuContext.terminalSelection, .browserSelection])
    func selectedTextOffersSendTo(context: ActionMenuContext) {
        let arguments: [String: ActionValue] = context == .browserSelection ? ["text": .string("hello")] : [:]
        let runs = allActions(menu(context, ActionTargetRef(kind: .tab, id: "tab_1"), arguments: arguments))
        #expect(runs.map(\.id).contains("home.sendSelectionTo"))
        if context == .browserSelection {
            #expect(runs.first { $0.id == "home.sendSelectionTo" }?.arguments["text"] == .string("hello"))
        }
    }

    /// Cmd+Shift+P lists Send Message To…; the CLI verb is `cmux chat send` (MCP follows the CLI).
    @Test func thePaletteAndTheCLIOfferSendMessageTo() throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == "home.messageTo" })
        #expect(descriptor.surfacePlan.palette.isOffered)
        #expect(descriptor.surfacePlan.cli?.isOffered == true)
        #expect(descriptor.surfacePlan.mcp?.isOffered == true)
        #expect(descriptor.cliName == "chat send")
        #expect(descriptor.arguments.map(\.name) == ["to", "text"])
        #expect(descriptor.arguments.first { $0.name == "to" }?.suggestions?.source == ActionSuggestions.homeRecipients)
    }
}
