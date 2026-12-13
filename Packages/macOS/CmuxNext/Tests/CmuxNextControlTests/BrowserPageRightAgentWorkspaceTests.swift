@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/74419: agent chats (the PR chats a person started) drove the
/// browser tab in the person's Home workspace beside the Chief, because `browser.page.right` (`cmux browser
/// right <verb>`) always answered the column right of the Home chat. An agent's browser work stays in its own
/// workspace: the browser in the column right of its own chat, else a new column (a split) there, never a tab
/// in Home or in the workspace the person looks at. Only the Chief (the Home chat, or no caller) keeps Home.
@Suite(.timeLimit(.minutes(1))) struct BrowserPageRightAgentWorkspaceTests {
    static let session = "sess-pr-chat"
    static let agent: JSONValue = ["agent_session": .string(session)]

    /// Home (the Chief's dock and the person's browser beside it, which they look at) plus the agent's own
    /// workspace: its chat, and with `column` a column right of it showing `columnTab`.
    static func snapshot(column: [ControlTabInfo] = []) -> ControlSnapshot {
        var snapshot = BrowserPageRightTests.homeSnapshot()
        var chat = ControlTabInfo(id: "tab_pr_chat", surface: "50", kind: "agent", title: "PR chat")
        chat.agentSessionID = session
        var chatPane = ControlPaneInfo(id: "pane_pr_chat", handle: "51", selectedTabID: chat.id, tabs: [chat])
        chatPane.column = 0
        var panes = [chatPane]
        if !column.isEmpty {
            var right = ControlPaneInfo(id: "pane_pr_right", handle: "52", selectedTabID: column.last?.id, tabs: column)
            right.column = 1
            panes.append(right)
        }
        var workspace = ControlWorkspaceInfo(id: "pr-key", handle: "53", name: "PR",
                                             screens: [ControlScreenInfo(id: "screen_pr", handle: "54", panes: panes)])
        workspace.resourceID = "ws_pr"
        snapshot.topology.workspaces.append(workspace)
        // The person looks at Home, beside the Chief: the focus the old answer followed.
        snapshot.topology.focus = ControlFocus(paneID: BrowserPageRightTests.rightPane, tabID: "tab_user")
        return snapshot
    }

    static func tabs(in workspace: String, _ topology: ControlTopology) -> [String] {
        topology.workspaces.filter { $0.publicID == workspace }.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).map(\.id)
    }

    func right(_ router: ControlRouter, _ params: [String: JSONValue]) async -> Result<JSONValue, ControlError> {
        var params = params
        params["caller"] = params["caller"] ?? Self.agent
        return await router.handle(ControlRequest(method: "browser.page.right", params: params))
    }

    @Test func anAgentWithNoBrowserOpensASplitInItsOwnWorkspaceNotHome() async throws {
        let (router, executor) = BrowserPageRightTests().install(Self.snapshot())
        let homeBefore = Self.tabs(in: "ws_home", router.snapshots.current.topology)
        let opened = try await right(router, ["agent": "PR", "url": "https://github.com/manaflow-ai/cmux/pull/1"]).get()
        #expect(opened["workspace"] == "ws_pr", "the agent's tab opened outside its own workspace")
        #expect(opened["created"] == true)
        let run = try #require(executor.last)
        #expect(run.actionID == "openBrowser")
        #expect(run.callerAgentSession == Self.session, "opened as the agent, so beside_caller places it")
        #expect(run.callerHomeChat == false)
        #expect(run.target?.id == "tab_pr_chat", "a new column right of the agent's own chat")
        #expect(run.newColumnBeside == true)
        #expect(run.focus == false)
        #expect(Self.tabs(in: "ws_home", router.snapshots.current.topology) == homeBefore, "Home changed")
        // Its own tab from then on, in its own workspace.
        let again = try await right(router, ["agent": "PR", "verb": "browser.page.click"]).get()
        #expect(again["tab"] == opened["tab"])
        #expect(again["workspace"] == "ws_pr")
        #expect(executor.count == 1)
    }

    @Test func anAgentNeverReadsOrWritesThePersonsHomeTab() async throws {
        let (router, executor) = BrowserPageRightTests().install(Self.snapshot())
        // A read with no browser of its own never reads Home's shown tab, and opens no blank tab either
        // (Leo 2026-12-10: "randomly, a white new tab in our built in browwser sometimes opens"): `no_tab`.
        let read = await right(router, ["agent": "PR", "verb": "browser.page.snapshot"])
        #expect(read.failure?.code == "no_tab")
        #expect(executor.count == 0)
        // Its navigation opens its own tab, right of its own chat, which the read then uses.
        let opened = try await right(router, ["agent": "PR", "url": "https://cmux.com/"]).get()
        #expect(executor.last?.target?.id == "tab_pr_chat")
        let again = try await right(router, ["agent": "PR", "verb": "browser.page.snapshot"]).get()
        #expect(again["tab"] == opened["tab"])
        #expect(again["tab"] != "tab_user")
        #expect(again["workspace"] == "ws_pr")
    }

    @Test func anAgentUsesTheBrowserInTheColumnRightOfItsOwnChat() async throws {
        let preview = ControlTabInfo(id: "tab_preview", surface: "55", kind: "browser", title: "Preview", url: "https://preview.example/")
        let (router, executor) = BrowserPageRightTests().install(Self.snapshot(column: [preview]))
        let read = try await right(router, ["agent": "PR", "verb": "browser.page.snapshot"]).get()
        #expect(read["tab"] == "tab_preview")
        #expect(read["pane"] == "pane_pr_right")
        #expect(read["workspace"] == "ws_pr")
        #expect(executor.count == 0)
        // A navigation opens its own tab in that column, beside the shown one, never in Home.
        let opened = try await right(router, ["agent": "PR", "url": "https://cmux.com/"]).get()
        #expect(opened["workspace"] == "ws_pr")
        #expect(opened["pane"] == "pane_pr_right")
        #expect(executor.last?.target?.id == "tab_preview")
    }

    /// A Chief subagent's chat that no tab shows is placed in the workspace its session runs in.
    @Test func anAgentWhoseChatNoTabShowsWorksInItsSessionsWorkspace() async throws {
        let (router, executor) = BrowserPageRightTests().install(Self.snapshot())
        let caller: JSONValue = ["agent_session": "sess-hidden", "workspace": "PR-KEY"]
        let opened = try await right(router, ["agent": "Sub", "url": "https://cmux.com/", "caller": caller]).get()
        #expect(opened["workspace"] == "ws_pr")
        #expect(executor.last?.callerWorkspace == "PR-KEY")
    }

    @Test func aStaleAgentIsRefusedNeverGivenHome() async {
        let (router, executor) = BrowserPageRightTests().install(Self.snapshot())
        let refused = await right(router, ["agent": "PR", "url": "https://cmux.com/", "caller": ["agent_session": "sess-gone"]])
        #expect(refused.failure?.code == "caller_unavailable")
        #expect(executor.count == 0)
    }

    /// A terminal agent (`CMUX_TUI_TERMINAL_ID`) with no column: its tab opens beside its terminal, in its workspace.
    @Test func aTerminalAgentOpensBesideItsTerminal() async throws {
        var snapshot = Self.snapshot()
        let shell = ControlTabInfo(id: "tab_pr_shell", surface: "56", kind: "terminal", title: "zsh", terminalID: "term-pr")
        snapshot.topology.workspaces[snapshot.topology.workspaces.count - 1].screens[0].panes[0].tabs.append(shell)
        let (router, executor) = BrowserPageRightTests().install(snapshot)
        let opened = try await right(router, ["agent": "Codex", "url": "https://cmux.com/", "caller": ["terminal_id": "term-pr"]]).get()
        #expect(opened["workspace"] == "ws_pr")
        #expect(executor.last?.target?.id == "tab_pr_shell")
        // Named as the caller, so the app opens it where a Cmd-click from that terminal would (a pane beside it).
        #expect(executor.last?.callerTerminal == "term-pr")
    }

    /// An agent's column holding only a terminal: its browser is placed as every agent browser is (a split
    /// below that lone pane, measured by the app), never a tab stacked into the terminal's pane.
    @Test func aColumnWithNoBrowserGetsASplitNotATabInTheTerminal() async throws {
        let shell = ControlTabInfo(id: "tab_pr_term", surface: "57", kind: "terminal", title: "zsh", terminalID: "term-col")
        var snapshot = Self.snapshot(column: [shell])
        snapshot.topology.windows.append(ControlWindowInfo(id: "win-pr", workspaceID: "pr-key", isKey: false, isVisible: true,
                                                           focusedPaneID: "pane_pr_chat"))
        let (router, executor) = BrowserPageRightTests().install(snapshot)
        let opened = try await right(router, ["agent": "PR", "url": "https://cmux.com/"]).get()
        #expect(opened["workspace"] == "ws_pr")
        let run = try #require(executor.last)
        #expect(run.target?.id != "tab_pr_term", "stacked into the terminal's pane")
        #expect(run.callerAgentSession == Self.session)
        #expect(run.besideCaller == true)
    }

    /// Agents in different workspaces share a name (the CLI's default "Claude"): each keeps its own tab in
    /// its own workspace, and one's `release` never closes the other's.
    @Test func twoAgentsOfOneNameKeepTheirOwnTabsAndReleaseOnlyTheirOwn() async throws {
        var snapshot = Self.snapshot()
        var chat = ControlTabInfo(id: "tab_b_chat", surface: "60", kind: "agent", title: "Other chat")
        chat.agentSessionID = "sess-b"
        var pane = ControlPaneInfo(id: "pane_b_chat", handle: "61", selectedTabID: chat.id, tabs: [chat])
        pane.column = 0
        var other = ControlWorkspaceInfo(id: "b-key", handle: "62", name: "Other",
                                         screens: [ControlScreenInfo(id: "screen_b", handle: "63", panes: [pane])])
        other.resourceID = "ws_b"
        snapshot.topology.workspaces.append(other)
        let (router, executor) = BrowserPageRightTests().install(snapshot)
        let callerB: JSONValue = ["agent_session": "sess-b"]
        let a = try await right(router, ["agent": "Claude", "url": "https://a.example/"]).get()
        let b = try await right(router, ["agent": "Claude", "url": "https://b.example/", "caller": callerB]).get()
        #expect(a["workspace"] == "ws_pr")
        #expect(b["workspace"] == "ws_b")
        #expect(a["tab"] != b["tab"])
        // A's own tab again, not a third one.
        let again = try await right(router, ["agent": "Claude", "url": "https://a.example/next"]).get()
        #expect(again["tab"] == a["tab"])
        #expect(again["created"] == false)
        #expect(executor.count == 2)
        // A's release closes A's tab only; B keeps its own.
        let released = try await right(router, ["agent": "Claude", "release": true]).get()
        #expect(released["closed"] == .array([a["tab"] ?? .null]))
        let kept = try await right(router, ["agent": "Claude", "verb": "browser.page.click", "caller": callerB]).get()
        #expect(kept["tab"] == b["tab"])
        #expect(kept["created"] == false)
    }

    @Test func theChiefKeepsTheColumnRightOfTheHomeChat() async throws {
        let (router, _) = BrowserPageRightTests().install(Self.snapshot())
        let read = try await right(router, ["agent": "Chief", "verb": "browser.page.snapshot",
                                            "caller": ["agent_session": "turn-1", "home_chat": true]]).get()
        #expect(read["tab"] == "tab_user")
        #expect(read["workspace"] == "ws_home")
    }
}
