import CmuxNextWindowRules
import Testing

/// The chat placement and column rules answer through the app FFI (cmux-window-rules `chat`, whose own tests hold
/// the cases): these check the round trip, the facts the app sends and the answers it reads back.
@Suite struct WindowRulesChatTests {
    private static let chatDock = WindowRules.ChatDock(role: "agentChat", pinned: false, allowsTabs: false)

    /// Leo 2026-10-30: "IF I'M FOCUSED ON THE MAIN PANE OPEN IT THERE": Cmd-T in the chat dock keeps its page; a
    /// tool from it goes to the strip. Which tools the dock takes is the Rust rule's (`chat::Dock::takes_only_chats`).
    @Test func theChatDocksNewTabsGoToTheStrip() throws {
        let columns = [WindowRules.ChatColumn(panes: ["chat"], dock: Self.chatDock), WindowRules.ChatColumn(panes: ["page"], dock: nil)]
        let read = try #require(WindowRules().chatColumn(pane: "chat", columns: columns, moving: .init(samePane: false, chat: false)),
                                "the FFI did not answer")
        #expect(read.placement == .tab("page"))
        #expect(read.newChat == .dock("chat"))
        #expect(read.keepsNewTabPage && read.chatDock && read.splitsDown)
        #expect(read.pagePick == "page")
    }

    /// Home's pinned dock closed to tabs refuses a tool moved into it, and the app reads that refusal back.
    @Test func homesDockClosedToTabsRefusesATool() throws {
        let home = WindowRules.ChatDock(role: "agentChat", pinned: true, allowsTabs: false)
        let columns = [WindowRules.ChatColumn(panes: ["home"], dock: home), WindowRules.ChatColumn(panes: ["page"], dock: nil)]
        let read = try #require(WindowRules().chatColumn(pane: "home", columns: columns, moving: .init(samePane: false, chat: false)),
                                "the FFI did not answer")
        #expect(read.chatDock && read.takesOnlyChats && read.refusesMove)
    }

    /// https://github.com/manaflow-ai/cmux/issues/78918: a chat tab dragged to the bottom of the docked chat (a fork in
    /// the dock's pane) was refused ("The agent chat can't be split."). The facts a drop sends come from the pane's read.
    @Test func aDropUnderTheDockedChatGrowsTheDockAndBesideItOpensAColumn() throws {
        let columns = [WindowRules.ChatColumn(panes: ["chat", "below"], dock: Self.chatDock), WindowRules.ChatColumn(panes: ["page"], dock: nil)]
        let chat = try #require(WindowRules().chatColumn(pane: "chat", columns: columns), "the FFI did not answer")
        let below = try #require(WindowRules().chatColumn(pane: "below", columns: columns), "the FFI did not answer")
        #expect(!chat.belowChat && below.belowChat && chat.splitsDown)
        let rules = WindowRules()
        #expect(rules.dropSplit(roomDecided: true, intoChatDock: chat.chatDock, dockOpen: chat.splitsDown, belowChatEdge: true, dropGrowsDock: true) == .split)
        #expect(rules.dropSplit(roomDecided: false, intoChatDock: chat.chatDock, dockOpen: chat.splitsDown, belowChatEdge: true, dropGrowsDock: true) == .measureInDock)
        #expect(rules.dropSplit(roomDecided: true, intoChatDock: chat.chatDock, dockOpen: chat.splitsDown, belowChatEdge: false, dropGrowsDock: true) == .columnAfterDock)
        // A daemon without dock-column-drop-split-v1: beside the dock, never a refusal.
        #expect(rules.dropSplit(roomDecided: true, intoChatDock: true, dockOpen: true, belowChatEdge: true, dropGrowsDock: false) == .columnAfterDock)
        // Home's pinned dock still refuses.
        #expect(rules.dropSplit(roomDecided: true, intoChatDock: true, dockOpen: false, belowChatEdge: true, dropGrowsDock: true) == .refusedChatDock)
        #expect(rules.dropSplit(roomDecided: true, intoChatDock: false, dockOpen: false, belowChatEdge: false, dropGrowsDock: false) == .split)
    }

    /// A chat alone on its screen docks when the first tool opens; Cmd-I there focuses it.
    @Test func aLoneChatDocksAndCmdIFocusesIt() throws {
        let columns = [WindowRules.ChatColumn(panes: ["c"], dock: nil, loneChat: true)]
        let read = try #require(WindowRules().chatColumn(pane: "c", columns: columns), "the FFI did not answer")
        #expect(read.placement == .dockChat)
        let open = WindowRules.DockedOpen(user: true, targeted: false, hasArguments: false, canHost: true, dockRoles: true, pane: "c",
                                          read: read, pendingDock: false)
        #expect(WindowRules().dockedOpen(open) == .focus("c"))
    }

    @Test func aScriptedChatOpensAtTheWindowsRememberedPane() throws {
        let workspace = WindowRules.ChatWorkspace(id: "a", resourceId: "ws_a", key: "k", panes: [
            .init(id: "a1", resourceId: nil, focusedAt: 1), .init(id: "a2", resourceId: nil, focusedAt: 4),
        ])
        let window = WindowRules.ChatWindow(workspace: "a", recency: [], focusWorkspace: nil, focusedPane: nil, remembered: ["a": "a1"])
        let found = try #require(WindowRules().chatDestination(windows: [window], workspaces: [workspace]))
        #expect(found.workspace == 0 && found.pane == "a1")
        #expect(WindowRules().latestChatPane([workspace])?.pane == "a2")
        #expect(WindowRules().chatTarget(kind: "workspace", id: "ws_a", workspaces: [workspace])?.pane == "a2")
        #expect(WindowRules().chatCwd(given: nil, agentFolder: nil, tabs: ["/x", "/y"], selected: 1) == "/y")
    }

    @Test func columnActionsPlanOverTheColumnFound() throws {
        let rules = WindowRules()
        let actions = try #require(rules.columnActions())
        #expect(actions.planned.contains("column.cycleWidth"))
        #expect(actions.canvas.contains { $0.id == "canvasTidy" && $0.arrangement == "tidy" })
        let column = WindowRules.ActionColumn(width: 0.5, panes: ["p"], implicit: true, docked: false)
        let facts = WindowRules.ColumnFacts(column: column, left: nil, right: ["r"], recent: [], focused: nil, columnMove: false, handle: true)
        #expect(rules.columnPlan("column.moveRight", facts) == .swapPane(right: true, pane: "p"))
        #expect(rules.columnPlan("column.widthHalf", facts) == .refuse(.alreadyHasWidth, quiet: true))
        #expect(rules.columnAvailability("column.widthHalf", column: column) == .addSecondColumn)
        #expect(rules.dockNeeds(band: true, dockColumns: true, edgeDocks: false) == "edge-docks-v1")
    }
}
