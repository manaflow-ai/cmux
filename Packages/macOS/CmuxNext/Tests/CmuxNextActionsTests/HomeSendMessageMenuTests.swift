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

    /// The Menu Redesign (#76346, a6787f360cb) trims Send Message… from the agent chat menu too
    /// (cmux-action-catalog menu_redesign_guardrail.rs lists it gone from agentChat).
    @Test func anAgentChatMenuOmitsSendMessage() {
        let target = ActionTargetRef(kind: .tab, id: "tab_agent")
        #expect(!allActions(menu(.agentChat, target)).map(\.id).contains("home.messageAbout"))
    }

    /// Workspace and tab right-click menus omit Send Message… after the Menu Redesign; the palette
    /// and CLI offer Send Message To….
    @Test func workspaceAndTabMenusOmitSendMessage() {
        let ws = allActions(menu(.workspaceRow, ActionTargetRef(kind: .workspace, id: "ws_1"))).map(\.id)
        let tab = allActions(menu(.tab, ActionTargetRef(kind: .tab, id: "tab_1"))).map(\.id)
        #expect(!ws.contains("home.messageAbout"))
        #expect(!tab.contains("home.messageAbout"))
    }

    @Test func selectedPageTextOffersSendTo() {
        let runs = allActions(menu(.browserSelection, ActionTargetRef(kind: .tab, id: "tab_1"), arguments: ["text": .string("hello")]))
        #expect(runs.first { $0.id == "home.sendSelectionTo" }?.arguments["text"] == .string("hello"))
    }

    /// #76346 (a6787f360cb) moved Send To… off the terminal selection menu: its placement there is
    /// gone, and the terminal's own Send Selection to Chat stays.
    @Test func selectedTerminalTextOffersSendToChatNotSendTo() {
        let ids = allActions(menu(.terminalSelection, ActionTargetRef(kind: .tab, id: "tab_1"))).map(\.id)
        #expect(!ids.contains("home.sendSelectionTo"))
        #expect(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .terminalSelection)).contains("terminal.sendSelectionToChat"))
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
