import AppKit
import Foundation
import CmuxNextWorkspaceNaming
import CmuxNextAgentActivity
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Testing
@testable import CmuxNextBridge
@testable import CmuxNextAgentLanes
@testable import CmuxNextSidebar

/// Agent rows prefer a readable chat title and never manufacture a raw prompt subtitle.
@MainActor @Suite(.serialized)
struct SidebarAgentRowPresentationTests {
    private static let laneSession = "0192f4c0-7e36-7a12-9d21-2c58f40a0001"
    private static let otherSession = "0192f4c0-7e36-7a12-9d21-2c58f40a0002"

    @Test func sessionNamesTravelThroughPageChangeReconnectAndPurge() throws {
        let turns = AgentTurnStateStore()
        let host = "install:sidebar-name-feed-fixture"
        turns.localHost = host
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent-sidebar-fixture", turns: turns, lanes: AgentLaneStore())
        let ref = AgentSessionRef(host: host, session: Self.laneSession, harness: "claude")
        func handle(_ object: [String: Any]) throws {
            let message = try #require(AgentTurnStateFeed.Message(line: JSONSerialization.data(withJSONObject: object)))
            feed.handle(message)
        }
        try handle(["id": 2, "result": ["sessions": [["sessionId": Self.laneSession, "name": "demo-lane", "titleSource": "named"]]]])
        #expect(turns.sessionName(for: ref) == "demo-lane")
        turns.clearLive()
        #expect(turns.sessionName(for: ref) == "demo-lane")
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession,
            "session": ["sessionId": Self.laneSession, "name": "Renamed chat", "titleSource": "named"]]])
        #expect(turns.sessionName(for: ref) == "Renamed chat")
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession, "kind": "purged"]])
        #expect(turns.sessionName(for: ref) == nil)
        let generatedNames: [[String: Any]] = [
            ["name": "claude-2", "harness": "claude"], ["name": "codex-fork-3", "family": "codex"],
            ["name": "optchat-sub-demo"], ["lastPrompt": "Implement the adapter"]
        ]
        for summary in generatedNames { #expect(AgentTurnStates.sessionName(summary) == nil) }
    }

    @Test func aUserPromptIsNotAConversationSubtitleButAnAgentReplyIs() throws {
        let turns = AgentTurnStateStore()
        let host = "install:sidebar-round4"
        turns.localHost = host
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent-sidebar-round4", turns: turns, lanes: AgentLaneStore())
        func handle(_ object: [String: Any]) throws {
            let message = try #require(AgentTurnStateFeed.Message(line: JSONSerialization.data(withJSONObject: object)))
            feed.handle(message)
        }
        let userSummary: [String: Any] = ["sessionId": Self.laneSession, "name": "demo-lane",
            "lastMessage": ["role": "user", "text": "Implement the adapter and report the result."]]
        try handle(["id": 2, "result": ["sessions": [userSummary]]])
        let ref = AgentSessionRef(host: host, session: Self.laneSession, harness: "claude")
        #expect(turns.lastMessage(for: ref) == nil)
        let workspace = try fixture(name: "workspace-7", nameSource: .auto, freeFormPrompt: true)
        var options = SidebarLayoutOptions()
        options.expanded = true
        for enabled in [false, true] {
            var mapped = row(workspace, machine: .local, autoNamesWorkspaces: enabled)
            mapped.lastMessage = turns.lastMessage(for: ref)
            mapped.status = "Tests running"
            #expect(options.rowContent(mapped, machine: nil).detail == "Tests running")
        }
        let agentSummary: [String: Any] = ["sessionId": Self.laneSession, "name": "demo-lane",
            "lastMessage": ["role": "agent", "text": "I finished the adapter."]]
        try handle(["id": 2, "result": ["sessions": [agentSummary]]])
        #expect(turns.lastMessage(for: ref) == "I finished the adapter.")
        var mapped = row(workspace, machine: .local, autoNamesWorkspaces: true)
        mapped.lastMessage = turns.lastMessage(for: ref)
        mapped.status = "Tests running"
        #expect(options.rowContent(mapped, machine: nil).detail == "I finished the adapter.")
        // A new user prompt must also clear a previous reply on the incremental watch path.
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession, "session": userSummary]])
        #expect(turns.lastMessage(for: ref) == nil)
    }

    @Test func aPromptDerivedLaneStepUsesActivity() throws {
        let prompt = String(repeating: "Implement the adapter and report the result.\n", count: 8)
        let foldedPrompt = prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let summary: [String: Any] = ["sessionId": Self.laneSession, "name": "demo-lane",
            "lane": ["state": "working", "step": String(foldedPrompt.prefix(240)) + "…"],
            "turn": ["prompt": prompt, "activity": "Running tests"]]
        let lane = try #require(AgentActivityLane.of(summary: summary))
        #expect(lane.turnPrompt == prompt)
        #expect(SidebarLaneStatus.step([lane]) == "Running tests")
        let folded = summary.merging(["turn": ["prompt": prompt]]) { _, new in new }
        let foldedLane = try #require(AgentActivityLane.of(summary: folded))
        #expect(SidebarLaneStatus.step([foldedLane]) == nil)
        let exact: [String: Any] = ["sessionId": Self.laneSession, "name": "demo-lane",
            "lane": ["state": "working", "step": prompt], "turn": ["prompt": prompt]]
        let exactLane = try #require(AgentActivityLane.of(summary: exact))
        #expect(SidebarLaneStatus.step([exactLane]) == nil)
        let replyOnly: [String: Any] = ["sessionId": Self.laneSession, "name": "demo-lane",
            "lane": ["state": "working", "step": "Running tests"]]
        let replyLane = try #require(AgentActivityLane.of(summary: replyOnly))
        #expect(SidebarLaneStatus.step([replyLane]) == "Running tests")
    }

    @Test func peerSessionNamesMatchFullAndShortWorkspaceNames() {
        #expect(SidebarMapping.shortSessionName("peer/demo-lane") == "demo-lane")
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: "demo-lane", workspaceName: "demo-lane",
            workspaceNameSource: .user, sessionName: "peer/demo-lane", chatTitle: "Review the release", taskSummary: nil) == "Review the release")
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: "peer/demo-lane", workspaceName: "peer/demo-lane",
            workspaceNameSource: .user, sessionName: "peer/demo-lane", chatTitle: "Review the release", taskSummary: nil) == "Review the release")
    }

    /// #56422: `agents chat new --name` names the workspace and the chat alike; the daemon pins the
    /// workspace's (user, revision 1), so the chat's first-prompt title never replaces it.
    @Test func anExplicitlyNamedChatWorkspaceKeepsItsName() {
        let name = "56151: Plan bar icon alignment"
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: name, workspaceName: name, workspaceNameSource: .user, workspaceNameRevision: 1,
                                             sessionName: name, chatTitle: "Fix GitHub issue https://github.com/manaflow-ai/cmux/issues/56151",
                                             taskSummary: nil) == name)
        // The same name as a starting name (auto) still follows the chat.
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: name, workspaceName: name, workspaceNameSource: .auto,
                                             sessionName: name, chatTitle: "Fix the plan bar", taskSummary: nil) == "Fix the plan bar")
    }

    @Test func peerNamesUseTheSameResolverAndKeepRenames() throws {
        for name in ["peer/demo-lane", "demo-lane", "workspace-7"] {
            let workspace = try fixture(name: name, nameSource: name == "workspace-7" ? .auto : .user,
                                        freeFormPrompt: true)
            let turns = turnStore(title: "peer/demo-lane", generatedTitle: nil, sessionName: "peer/demo-lane")
            #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "demo-lane")
            let titled = turnStore(title: "peer/demo-lane", generatedTitle: "Review the release", sessionName: "peer/demo-lane")
            #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: titled).title == "Review the release")
        }
        let renamed = try fixture(name: "demo-lane", nameSource: .user, nameRevision: 1)
        let turns = turnStore(title: "peer/demo-lane", generatedTitle: "Review the release", sessionName: "peer/demo-lane")
        #expect(row(renamed, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "demo-lane")
    }

    /// Leo, 2026-11-22: "BUT WHO IS MANGO? I DON'T KNOW WHO'S BEEN RENAMED TO WHAT THE PROPAGATION OF
    /// RENAMES ARE INCOMPLETE AND I DONT SEE MANGO." A chat renamed "mango" (acpmux `rename`: its title
    /// becomes the name in words, its old name a former name) reads as Mango in its sidebar row, the
    /// window title and its tab, through the same watch feed, row hold and resolvers the app uses.
    @Test func aRenamedChatShowsItsNewNameInTheSidebarRowAndItsTab() throws {
        let turns = AgentTurnStateStore()
        turns.localHost = "install:sidebar-title-fixture"
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent-sidebar-rename", turns: turns, lanes: AgentLaneStore())
        func handle(_ object: [String: Any]) throws {
            let message = try #require(AgentTurnStateFeed.Message(line: JSONSerialization.data(withJSONObject: object)))
            feed.handle(message)
        }
        let titled: [String: Any] = ["sessionId": Self.laneSession, "name": "codex-2", "harness": "codex",
                                     "title": "Fix the flaky upload", "titleSource": "harness"]
        try handle(["id": 2, "result": ["sessions": [titled]]])
        let workspace = try fixture(name: "workspace-7", nameSource: .auto, freeFormPrompt: true)
        let names = WorkspaceAutoNameReader(enabled: { true }, isNewTabPage: { _ in false }, livePage: { _ in nil },
            incognitoTitle: { _ in nil },
            terminal: { .init(kind: .terminal, userName: $0.name, title: $0.titleText, pageTitle: nil, url: nil, cwd: $0.cwd) },
            bridge: .live(turns: turns), hold: WorkspaceAutoNameHold())
        func sidebarTitle() -> String {
            SidebarMapping.shared.row(workspace, machine: .local, selectedTab: { _ in nil }, newTabPages: [],
                pageFace: { workspace, tab, work in .init(title: names.label(workspace, front: tab, work: work)) }).title
        }
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first { $0.agentSession != nil })
        var tabs = TabTitleResolver()
        tabs.chatTitle = { AgentChatTabTitle.untitled($0.agentSession, turns: turns) }
        #expect(sidebarTitle() == "Fix the flaky upload")

        var renamed = titled
        renamed["name"] = "mango"
        renamed["title"] = "Mango"
        renamed["titleSource"] = "named"
        renamed["nameGiven"] = true
        renamed["formerNames"] = ["codex-2"]
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession, "session": renamed]])
        #expect(AgentTurnStates.isRenamed(renamed))
        #expect(sidebarTitle() == "Mango", "the sidebar row kept the chat's old title after its rename")
        #expect(names.titlebarName(workspace, selectedTab: { _ in nil }) == "Mango")
        #expect(tabs.title(tab).lowercased() == "mango", "the tab kept the chat's old name: \(tabs.title(tab))")
        // A chat only started under a name (no former names) still reads as its real title.
        var launched = titled
        launched["name"] = "demo-lane"
        launched["titleSource"] = "named"
        #expect(!AgentTurnStates.isRenamed(launched))
        #expect(AgentTurnStates.title(launched, includingPrompt: false) == nil)
    }

    /// The readback of c6ff1246: `agents chat new --name "readback attach idle 3"` pinned the workspace to the chat's
    /// name (user, revision 1); `rename mango` reached the tab and left the sidebar row, window title and workspace
    /// list on the old name (Leo, 2026-11-22: "RENAMES NEED TO BE PROPAGATED TO THE VISIBLE AREAS AND IT SHOULD
    /// ALL BE REFLECTED"). Every surface follows the rename; the same pin still holds before any rename.
    @Test func aRenamedChatRenamesTheWorkspaceItsNamePinned() throws {
        let turns = AgentTurnStateStore()
        turns.localHost = "install:sidebar-title-fixture"
        let feed = AgentTurnStateFeed(socketPath: "/nonexistent-sidebar-pinned-rename", turns: turns, lanes: AgentLaneStore())
        func handle(_ object: [String: Any]) throws {
            let message = try #require(AgentTurnStateFeed.Message(line: JSONSerialization.data(withJSONObject: object)))
            feed.handle(message)
        }
        let launched: [String: Any] = ["sessionId": Self.laneSession, "name": "readback attach idle 3", "harness": "claude",
                                       "title": "Identifying contents of an image", "titleSource": "generated"]
        try handle(["id": 2, "result": ["sessions": [launched]]])
        let workspace = try fixture(name: "readback attach idle 3", nameSource: .user, nameRevision: 1, freeFormPrompt: true)
        let names = WorkspaceAutoNameReader(enabled: { true }, isNewTabPage: { _ in false }, livePage: { _ in nil },
            incognitoTitle: { _ in nil },
            terminal: { .init(kind: .terminal, userName: $0.name, title: $0.titleText, pageTitle: nil, url: nil, cwd: $0.cwd) },
            bridge: .live(turns: turns), hold: WorkspaceAutoNameHold())
        func sidebarTitle() -> String {
            SidebarMapping.shared.row(workspace, machine: .local, selectedTab: { _ in nil }, newTabPages: [],
                pageFace: { workspace, tab, work in .init(title: names.label(workspace, front: tab, work: work)) }).title
        }
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first { $0.agentSession != nil })
        var tabs = TabTitleResolver()
        tabs.chatTitle = { AgentChatTabTitle.untitled($0.agentSession, turns: turns) }
        #expect(sidebarTitle() == "readback attach idle 3", "the pinned name never yields to the chat's first title")

        var renamed = launched
        renamed["name"] = "mango"
        renamed["title"] = "Mango"
        renamed["titleSource"] = "named"
        renamed["formerNames"] = ["readback attach idle 3"]
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession, "session": renamed]])
        #expect(tabs.title(tab).lowercased() == "mango", "tab: \(tabs.title(tab))")
        #expect(sidebarTitle() == "Mango", "the sidebar row kept the chat's old name after its rename")
        #expect(names.titlebarName(workspace, selectedTab: { _ in nil }) == "Mango", "the window title kept the old name")

        // acpmux keeps few former names: once it drops this one, the row still follows the chat.
        renamed["formerNames"] = ["older-1", "older-2"]
        try handle(["method": "_acpmux/session_changed", "params": ["sessionId": Self.laneSession, "session": renamed]])
        #expect(sidebarTitle() == "Mango")
    }

    @Test func aNamedChatTitleWinsOverItsSessionName() {
        let named: [String: Any] = ["sessionId": Self.laneSession, "name": "lane-1", "title": "Review the release", "titleSource": "generated"]
        #expect(AgentTurnStates.title(named, includingPrompt: false) == "Review the release")
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: "lane-1", sessionName: "lane-1", chatTitle: "Review the release", taskSummary: nil) == "Review the release")
    }

    @Test func aPromptWithoutAReadableTitleIsNotAStableTitle() {
        let promptOnly: [String: Any] = ["sessionId": Self.laneSession, "name": "lane-1", "lastPrompt": "Implement the adapter"]
        #expect(AgentTurnStates.title(promptOnly, includingPrompt: false) == nil)
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: "lane-1", sessionName: "lane-1", chatTitle: nil, taskSummary: "Implement the adapter") == "Implement the adapter")
    }

    @Test func aLauncherNamedWorkspaceUsesItsSessionNameBeforeItsDefault() throws {
        let workspace = try fixture(name: "workspace-7", nameSource: .auto, freeFormPrompt: true)
        let turns = turnStore(title: "demo-lane", generatedTitle: nil, sessionName: "demo-lane")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "demo-lane")
    }

    @Test func aLauncherNamedLaneUsesItsHeaderWithAUUIDSessionID() throws {
        let workspace = try fixture(name: "demo-lane", nameSource: .user, nameRevision: 0)
        let turns = turnStore(title: "demo-lane", generatedTitle: nil)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns,
                    allowsLegacyDefaults: false).title == "Review the release")
    }

    @Test func aRenamedLauncherNameWithRevisionKeepsItsName() throws {
        let workspace = try fixture(name: "demo-lane", nameSource: .user, nameRevision: 1)
        let turns = turnStore(title: "Title: Readable task", generatedTitle: nil, sessionName: "demo-lane")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "demo-lane")
    }

    @Test func aRestoredLegacyWorkspaceUsesItsSessionIdentity() throws {
        var restored = try JSONDecoder().decode(WorkspaceSnapshot.self,
            from: Data(#"{"id":1,"name":"demo-lane"}"#.utf8))
        #expect(restored.nameSource == .user)
        #expect(restored.nameRevision == 0)
        restored.screens = [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chatSnapshot()])])]
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [restored]))
        let workspace = try #require(store.workspaces.first)
        let turns = turnStore(title: "demo-lane", generatedTitle: "Review the release")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "Review the release")
    }

    @Test func aRenamedAgentWorkspaceKeepsTheUserName() {
        #expect(SidebarMapping.agentRowTitle(workspaceTitle: "My review", sessionName: "lane-1",
                                             chatTitle: "Review the release", taskSummary: "Implement the adapter") == "My review")
    }

    @MainActor
    @Test func anExplicitWorkspaceTitleAlwaysWins() throws {
        let workspace = try fixture(nameSource: .auto, title: "  My review  ")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == "  My review  ")
    }

    @MainActor
    @Test func aNamedChatTitleAlwaysWins() throws {
        let workspace = try fixture(nameSource: .auto)
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
        for name in ["  My chat  ", "demo-lane\ncontinued", String(repeating: "x", count: 120)] {
            tab.name = name
            #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == NewWorkspaceName.clean(name)!)
        }
    }

    @MainActor
    @Test func legacyDefaultLookingUserNamesRespectDaemonCompatibility() throws {
        for name in ["workspace-7", "~"] {
            for legacy in [false, true] {
                let workspace = try fixture(name: name, nameSource: .user, nameRevision: 0)
                let turns = turnStore(title: nil, generatedTitle: nil)
                // #26719 heals never-renamed numbered defaults regardless of daemon capability.
                // Other legacy defaults still follow the capability's naming provenance.
                let expected = name == "workspace-7" || legacy ? "Review the release" : name
                #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns,
                            allowsLegacyDefaults: legacy).title == expected)
            }
        }
    }

    @MainActor
    @Test func aRenameToADefaultLookingNameStillWins() throws {
        let workspace = try fixture(name: "workspace-7", nameSource: .user, nameRevision: 2)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == "workspace-7")
    }

    @MainActor
    @Test func disabledAutomaticNamingKeepsTheDefault() throws {
        let workspace = try fixture(name: "workspace-7", nameSource: .auto)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: false).title == "workspace-7")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == "Review the release")
    }

    @MainActor
    @Test func aFreeFormPromptDoesNotBecomeTheRowTitle() throws {
        let workspace = try fixture(nameSource: .auto, freeFormPrompt: true)
        let turns = turnStore(title: "Implement the adapter and report the result.", generatedTitle: nil)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title == "demo-lane")
    }

    /// An unnamed chat whose title was never generated reads as its tab does, not as the daemon's default
    /// (Leo, 2026-11-05: "this workspace didn't inherit the agent chat name. Like it's still just called
    /// Workspace whatever."). Its generated title replaces that once it arrives; a rename still wins.
    @MainActor
    @Test func anUnnamedChatWithoutAGeneratedTitleNamesItsRowAsItsTab() throws {
        let workspace = try fixture(name: "workspace-347", nameSource: .auto, freeFormPrompt: true)
        let placeholder = turnStore(title: "can u try doing the workflow here", generatedTitle: nil, sessionName: nil)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: placeholder).title
            == "can u try doing the workflow here")
        let titled = turnStore(title: "Run the workflow", generatedTitle: "Run the workflow", sessionName: nil)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: titled).title == "Run the workflow")
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: false, turns: placeholder).title == "workspace-347")
        let renamed = try fixture(name: "workspace-347", nameSource: .user, nameRevision: 1, freeFormPrompt: true)
        #expect(row(renamed, machine: .local, autoNamesWorkspaces: true, turns: placeholder).title == "workspace-347")
    }

    @MainActor
    @Test func aRunningTerminalFrontDoesNotUseABackgroundChatTitle() throws {
        let workspace = try fixture(nameSource: .auto, terminalFront: true)
        let tabs = try #require(workspace.screens.first?.panes.first?.tabs)
        let terminal = try #require(tabs.first(where: { $0.agentSession == nil }))
        #expect(row(workspace, machine: .local, selectedTab: { _ in terminal.id },
                                         autoNamesWorkspaces: true).title == "npm run dev")
    }

    @MainActor
    @Test func theFrontChatUsesItsOwnTask() throws {
        let workspace = try fixture(nameSource: .auto, secondAgent: true)
        let tabs = try #require(workspace.screens.first?.panes.first?.tabs)
        // The face rules name the second chat the row's agent tab.
        let batch = SidebarFaceBatch()
        batch.reset(showsUnread: true, newTabTitled: false)
        batch.append(workspace, local: true, status: nil, selectedTab: { _ in nil }, newTabPages: [], listTitle: \.displayTitle,
                     branded: { $0.agentBrand != nil })
        #expect(try #require(batch.run()).face(0, tabCount: tabs.count).agent == 1)
        #expect(row(workspace, machine: .local, selectedTab: { _ in tabs[0].id },
                                         autoNamesWorkspaces: true).title == "Review the release")
        #expect(row(workspace, machine: .local, selectedTab: { _ in tabs[1].id },
                                         autoNamesWorkspaces: true).title == "Fix the other task")
    }

    @MainActor
    @Test func anUnbrandedHarnessStillGetsAReadableTaskTitle() throws {
        let workspace = try fixture()
        let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
        #expect(tab.agentBrand == nil)
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == "Review the release")
    }

    @Test func onlyLeadingTaskHeadersCanNameTheRow() throws {
        for (prompt, expected) in [
            ("<chat>\nTitle: Context only\n</chat>\nYour task:\nGroup: Release\nTitle: Review the release", "Review the release"),
            ("<chat>\nTitle: Context only\n</chat>\nImplement the adapter", "demo-lane"),
            ("Implement the adapter\nTitle: Pasted YAML value", "demo-lane"),
            ("<chat>\nTitle: Unclosed context", "demo-lane"),
            ("Your task:\nTitle: " + String(repeating: "x", count: 120), String(repeating: "x", count: NewWorkspaceName.maxLength)),
        ] {
            let workspace = try fixture(nameSource: .auto)
            let tab = try #require(workspace.screens.first?.panes.first?.tabs.first)
            tab.agent = AgentStatus(surface: 1, state: .idle, agent: "custom-fixture-harness", lastPrompt: prompt)
            #expect(row(workspace, machine: .local, autoNamesWorkspaces: true).title == expected)
        }
    }

    @Test func aBrowserUsesItsWorkChatOnlyWhenItIsBesideIt() throws {
        for separatePane in [false, true] {
            let browser = TabSnapshot(surface: 2, kind: .browser, title: "Project docs", url: "https://example.test/docs")
            let panes = separatePane
                ? [PaneSnapshot(id: 1, focusedAt: 1, tabs: [chatSnapshot()]), PaneSnapshot(id: 2, focusedAt: 2, tabs: [browser])]
                : [PaneSnapshot(id: 1, tabs: [browser, chatSnapshot()])]
            let layout: LayoutNode = separatePane
                ? .split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(1), b: .leaf(2)) : .leaf(1)
            let store = DaemonStore()
            store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "workspace-7", nameSource: .auto,
                screens: [ScreenSnapshot(id: 1, layout: layout, panes: panes)])]))
            let workspace = try #require(store.workspaces.first)
            let turns = turnStore(title: "demo-lane", generatedTitle: "Review the release")
            #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, turns: turns).title ==
                    (separatePane ? "Review the release" : "Project docs"))
        }
    }

    @Test func aNewTabPageDoesNotTakeTheIdleShellsName() throws {
        let workspace = try fixture(name: "workspace-7", nameSource: .auto, terminalFront: true)
        let tabs = try #require(workspace.screens.first?.panes.first?.tabs)
        let terminal = try #require(tabs.first(where: { $0.kind == .pty }))
        terminal.applyState(nil, progress: nil)
        // An empty terminal title is idle; its cwd still supplies the name.
        terminal.titleText = "zsh"
        terminal.titleText = "zsh"
        let chat = try #require(tabs.first(where: { $0.agentSession != nil }))
        #expect(row(workspace, machine: .local, autoNamesWorkspaces: true, newTabPages: [chat.id]).title == "tmp")
    }

    @Test func autoNameOffPreservesTheNowLineAndIgnoresRawPromptSubtitles() throws {
        let workspace = try fixture(name: "workspace-7", nameSource: .auto, freeFormPrompt: true)
        let lane = try #require(AgentActivityLane.of(summary: ["sessionId": Self.laneSession, "name": "demo-lane",
            "lane": ["state": "working", "step": "Implement the adapter"],
            "turn": ["prompt": "Implement the adapter", "activity": "Running tests"]]))
        #expect(SidebarLaneStatus.step([lane]) == "Running tests")
        for enabled in [false, true] {
            var mapped = row(workspace, machine: .local, autoNamesWorkspaces: enabled)
            mapped.detail.task = "Implement the adapter and report the result."
            mapped.lastMessage = "Earlier reply"
            var options = SidebarLayoutOptions()
            options.expanded = true
            let beforeStep = options.rowContent(mapped, machine: nil)
            #expect(beforeStep.detail == "Earlier reply")
            #expect(beforeStep.now == nil)
            mapped.agentStep = SidebarLaneStatus.step([lane])
            let content = options.rowContent(mapped, machine: nil)
            #expect(content.now == "Running tests")
            #expect(content.detail == "Running tests")
            #expect(mapped.title == (enabled ? "demo-lane" : "workspace-7"))
        }
    }

    @Test func shownWorkspaceNameUsesTheSameSafeLabelAsTheTitlebarAndSidebar() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.machines.local.store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: "demo-lane", nameSource: .auto,
                screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chatSnapshot()])])])
        ]))
        let workspace = try #require(services.machines.local.store.workspaces.first)
        let chat = try #require(workspace.screens.first?.panes.first?.tabs.first)
        for (prompt, expected) in [("Implement the adapter and report the result.", "demo-lane"),
                                   ("Title: Review the release", "Review the release"),
                                   ("Implement the adapter and report the result.", "Review the release")] {
            // Once safe metadata is held, a prompt-only update must preserve that label everywhere.
            chat.agent = AgentStatus(surface: 1, state: .idle, agent: "custom-fixture-harness", lastPrompt: prompt)
            let mapped = SidebarMapping.shared.row(workspace, machine: .local, pageFace: services.sidebarPageFace)
            let names = WorkspaceAutoNameWiring(services: services).reader
            #expect(mapped.title == expected)
            #expect(names.titlebarName(workspace, selectedTab: { _ in nil }) == expected)
            #expect(services.shownWorkspaceName(workspace) == expected)
        }
    }

    private func turnStore(title: String?, generatedTitle: String?, sessionName: String? = "demo-lane") -> AgentTurnStateStore {
        let turns = AgentTurnStateStore()
        turns.localHost = "install:sidebar-title-fixture"
        turns.apply(session: Self.laneSession, sessionName: sessionName, state: nil, lastMessage: nil, muted: false,
                    title: title, generatedTitle: generatedTitle, detail: nil)
        return turns
    }

    private func chatSnapshot() -> TabSnapshot {
        var chat = TabSnapshot(surface: 1, kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(
            host: "install:sidebar-title-fixture", session: Self.laneSession, harness: "custom-fixture-harness"))
        return chat
    }

    /// Exercise the same page-face reader as AppServices, including safe title hold and the
    /// identical face/New Tab selection used by the titlebar and palette.
    private func row(_ workspace: WorkspaceModel, machine: MachineID,
                     selectedTab: @escaping (PaneModel) -> String? = { _ in nil }, autoNamesWorkspaces: Bool,
                     turns: AgentTurnStateStore? = nil, newTabPages: Set<String> = [],
                     allowsLegacyDefaults: Bool = true) -> SidebarWorkspace {
        let names = WorkspaceAutoNameReader(enabled: { autoNamesWorkspaces }, isNewTabPage: { newTabPages.contains($0.id) },
            livePage: { _ in nil }, incognitoTitle: { _ in nil },
            terminal: { .init(kind: .terminal, userName: $0.name, title: $0.titleText, pageTitle: nil, url: nil, cwd: $0.cwd) },
            bridge: .live(turns: turns ?? turnStore(title: "demo-lane", generatedTitle: nil)), hold: WorkspaceAutoNameHold(),
            allowsLegacyDefaults: { _ in allowsLegacyDefaults })
        let mapped = SidebarMapping.shared.row(workspace, machine: machine, selectedTab: selectedTab, newTabPages: newTabPages,
            pageFace: { workspace, tab, work in .init(title: names.label(workspace, front: tab, work: work)) })
        #expect(mapped.title == names.titlebarName(workspace, selectedTab: selectedTab))
        return mapped
    }

    @MainActor
    private func fixture(name: String = "demo-lane", nameSource: WorkspaceNameSource = .user,
                         nameRevision: UInt64 = 0, title: String? = nil, secondAgent: Bool = false,
                         terminalFront: Bool = false, freeFormPrompt: Bool = false) throws -> WorkspaceModel {
        var chat = TabSnapshot(surface: 1, kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(
            host: "install:sidebar-title-fixture", session: Self.laneSession, harness: "custom-fixture-harness"))
        var chats = [chat]
        if terminalFront {
            var terminal = TabSnapshot(surface: 99, kind: .pty, cwd: "/tmp")
            terminal.title = "npm run dev"
            chats.insert(terminal, at: 0)
        }
        if secondAgent {
            var other = TabSnapshot(surface: 2, kind: .conversation, cwd: nil)
            other.conversation = ConversationTabRef(agentSession: AgentSessionRef(
                host: "install:sidebar-title-fixture", session: Self.otherSession, harness: "claude"))
            chats.append(other)
        }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: chats)])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [
            WorkspaceSnapshot(id: 1, key: nil, name: name, nameSource: nameSource, nameRevision: nameRevision,
                              screens: [screen], title: title)
        ]))
        let workspace = try #require(store.workspaces.first)
        let tabs = try #require(workspace.screens.first?.panes.first?.tabs)
        if terminalFront, let terminal = tabs.first(where: { $0.agentSession == nil }) {
            terminal.applyState(nil, progress: nil, commandSinceMs: 1)
        }
        let firstChat = try #require(tabs.first(where: { $0.agentSession != nil }))
        firstChat.agent = AgentStatus(surface: 1, state: .idle, agent: "custom-fixture-harness",
                                   lastPrompt: freeFormPrompt ? "Implement the adapter and report the result." : "Your task:\nTitle: Review the release\nCheck the build and report failures with enough detail to validate the sidebar presentation and repository facts.")
        if secondAgent {
            let secondChat = try #require(tabs.last(where: { $0.agentSession != nil }))
            secondChat.agent = AgentStatus(surface: 2, state: .working, agent: "claude",
                                       lastPrompt: "Your task:\nTitle: Fix the other task\nCheck a separate project.")
        }
        return workspace
    }

}
