import Foundation
import Testing
@testable import CmuxMobileLive

/// A workspace row on the phone shows exactly what the Mac's sidebar row shows (Aziz, 2026-12-18: "workspace titles
/// on iOS should show exactly what the sidebar workspace title shows, even in cases of auto-renaming"). The Mac
/// publishes the row's name as the workspace's `label` (`workspace-label-v1`); every phone surface that names a
/// workspace (the list, the tabs screen's bar and its workspace subtitle, the switcher, the overview) reads
/// `Workspace.title`, which is that label.
@Suite struct SidebarLabelWorkspaceTitleTests {
    /// One workspace row as `list-workspaces` lists it, its front tab `tab`.
    static func row(_ id: Int, name: String, nameSource: String? = nil, title: String? = nil, label: String? = nil,
                    tabs: [String], active: Int = 0) -> String {
        var fields = [#""id":\#(id)"#, #""key":"ws-\#(id)""#, #""name":"\#(name)""#]
        if let nameSource { fields.append(#""name_source":"\#(nameSource)""#) }
        if let title { fields.append(#""title":"\#(title)""#) }
        if let label { fields.append(#""label":"\#(label)""#) }
        let pane = #"{"id":\#(id),"active_tab":\#(active),"tabs":[\#(tabs.joined(separator: ","))]}"#
        fields.append(#""screens":[{"id":\#(id),"active":true,"active_pane":\#(id),"panes":[\#(pane)]}]"#)
        return "{" + fields.joined(separator: ",") + "}"
    }

    static func terminal(_ surface: Int, title: String, cwd: String = "/Users/me/cmux") -> String {
        #"{"surface":\#(surface),"kind":"pty","title":"\#(title)","cwd":"\#(cwd)"}"#
    }

    static func chat(_ surface: Int, session: String) -> String {
        #"{"surface":\#(surface),"kind":"conversation","title":"","conversation":{"agent_session":{"session":"\#(session)","harness":"claude"}}}"#
    }

    static func reply(_ rows: [String]) -> Data {
        Data(#"{"ok":true,"data":{"workspace_revision":7,"workspaces":[\#(rows.joined(separator: ","))]}}"#.utf8)
    }

    static func titles(_ rows: [String], agents: AgentStates = AgentStates()) throws -> [String: String] {
        let tree = try DaemonTree(reply: reply(rows), macID: "mac", agents: agents)
        return Dictionary(uniqueKeysWithValues: tree.workspaces.map { ($0.id, $0.title) })
    }

    /// The reported case: no title, the daemon's `workspace-83`, the sidebar named after the terminal.
    @Test func anAutoNamedTerminalWorkspaceShowsTheSidebarsName() throws {
        let titles = try Self.titles([Self.row(83, name: "workspace-83", label: "npm test", tabs: [Self.terminal(1, title: "npm test")])])
        #expect(titles["ws-83"] == "npm test")
    }

    /// A CLI agent (Claude Code, Codex in a terminal) titles its terminal with its task; the sidebar shows it.
    @Test func aCLIAgentWorkspaceShowsItsTask() throws {
        let titles = try Self.titles([Self.row(9, name: "workspace-9", label: "Fix the login bug",
                                               tabs: [Self.terminal(1, title: "Fix the login bug")])])
        #expect(titles["ws-9"] == "Fix the login bug")
    }

    /// An agent chat: the Mac's name wins over the phone's own reading of the chat (one rule, the Mac's).
    @Test func anAgentChatWorkspaceShowsTheSidebarsName() throws {
        var agents = AgentStates()
        agents.chatTitles = ["sess-a": "the phone's older copy"]
        let titles = try Self.titles([Self.row(4, name: "workspace-4", label: "Checkmark next to agent status",
                                               tabs: [Self.chat(1, session: "sess-a")])], agents: agents)
        #expect(titles["ws-4"] == "Checkmark next to agent status")
    }

    /// Aziz's report (2026-12-18): the phone listed `workspace-63` ("Done · Agent: New chat") while the Mac's sidebar
    /// showed it auto-renamed "Diagnostics Onboarding". The phone had no title for the chat; the Mac's row name wins.
    @Test func theReportedWorkspace63ShowsDiagnosticsOnboarding() throws {
        let before = try Self.titles([Self.row(63, name: "workspace-63", tabs: [Self.chat(1, session: "sess-63")])])
        #expect(before["ws-63"] == "workspace-63")
        let after = try Self.titles([Self.row(63, name: "workspace-63", label: "Diagnostics Onboarding",
                                              tabs: [Self.chat(1, session: "sess-63")])])
        #expect(after["ws-63"] == "Diagnostics Onboarding")
    }

    /// An explicit title and a name the person gave: the sidebar shows them, so the label is them.
    @Test func anExplicitTitleOrNameIsShown() throws {
        let titles = try Self.titles([
            Self.row(1, name: "workspace-1", title: "Release train", label: "Release train", tabs: [Self.terminal(1, title: "npm test")]),
            Self.row(2, name: "Billing", label: "Billing", tabs: [Self.terminal(2, title: "npm test")]),
        ])
        #expect(titles["ws-1"] == "Release train")
        #expect(titles["ws-2"] == "Billing")
    }

    /// Before a Mac publishes (an older Mac, or a label a rename made stale, which the daemon leaves out):
    /// the title, then a front chat's title for a default name, then the name, as before.
    @Test func withoutALabelTheRowFallsBackAsBefore() throws {
        var agents = AgentStates()
        agents.chatTitles = ["sess-a": "Fix the build"]
        let titles = try Self.titles([
            Self.row(1, name: "workspace-1", title: "Release train", tabs: [Self.terminal(1, title: "npm test")]),
            Self.row(2, name: "workspace-2", tabs: [Self.chat(2, session: "sess-a")]),
            Self.row(3, name: "Billing", tabs: [Self.terminal(3, title: "npm test")]),
            Self.row(4, name: "workspace-4", label: "", tabs: [Self.terminal(4, title: "npm test")]),
        ], agents: agents)
        #expect(titles["ws-1"] == "Release train")
        #expect(titles["ws-2"] == "Fix the build")
        #expect(titles["ws-3"] == "Billing")
        #expect(titles["ws-4"] == "workspace-4")
    }

    /// The Mac switches the active tab (or a rename lands): its new label reaches the row live. A label change is a
    /// `workspace-presentation-changed` to a client that asked for those, else `tree-changed`; the phone lists the
    /// workspaces again and the projection republishes the row.
    @Test func aNewLabelRenamesTheRowLive() async throws {
        let tabs = [Self.terminal(1, title: "vim main.rs"), Self.terminal(2, title: "cargo test")]
        let projection = WorkspaceProjection()
        let first = try await projection.reset(snapshot: Self.reply([Self.row(5, name: "workspace-5", label: "vim main.rs", tabs: tabs)]),
                                               macID: "mac")
        #expect(first.workspaces.first?.title == "vim main.rs")
        #expect(DaemonEvent.parse(Data(#"{"event":"workspace-presentation-changed","workspace":5}"#.utf8)) == .treeChanged)
        #expect(DaemonEvent.parse(Data(#"{"event":"tree-changed"}"#.utf8)) == .treeChanged)
        let switched = try await projection.reset(
            snapshot: Self.reply([Self.row(5, name: "workspace-5", label: "cargo test", tabs: tabs, active: 1)]), macID: "mac",
            previous: first.workspaces)
        #expect(switched.workspaces.first?.title == "cargo test")
        let renamed = try await projection.reset(
            snapshot: Self.reply([Self.row(5, name: "Billing", label: "Billing", tabs: tabs, active: 1)]), macID: "mac",
            previous: switched.workspaces)
        #expect(renamed.workspaces.first?.title == "Billing")
    }
    /// 2026-12-26: a chat workspace named after its folder ("cmuxterm-hq", automatic) whose tab the person renamed
    /// "ollama harness". The Mac's row and its label show the tab's name; the Mac then writes it as the workspace's
    /// automatic name, the daemon drops the label that rename made stale, and the phone reads the new name until the
    /// Mac publishes again: never the folder, and never the phone's older copy of the chat's first prompt.
    @Test func aWorkspaceTheMacAutoRenamedShowsItsNewNameOnThePhone() async throws {
        var agents = AgentStates()
        agents.chatTitles = ["sess-o": "can we check on the pr that i made regarding ollama harness?"]
        let tabs = [Self.chat(1, session: "sess-o")]
        let projection = WorkspaceProjection()
        let labelled = try await projection.reset(
            snapshot: Self.reply([Self.row(6, name: "cmuxterm-hq", nameSource: "auto", label: "ollama harness", tabs: tabs)]),
            macID: "mac", agents: agents)
        #expect(labelled.workspaces.first?.title == "ollama harness")
        let renamed = try await projection.reset(
            snapshot: Self.reply([Self.row(6, name: "ollama harness", nameSource: "auto", tabs: tabs)]), macID: "mac",
            previous: labelled.workspaces, agents: agents)
        #expect(renamed.workspaces.first?.title == "ollama harness")
        let republished = try await projection.reset(
            snapshot: Self.reply([Self.row(6, name: "ollama harness", nameSource: "auto", label: "ollama harness", tabs: tabs)]),
            macID: "mac", previous: renamed.workspaces, agents: agents)
        #expect(republished.workspaces.first?.title == "ollama harness")
    }
}
