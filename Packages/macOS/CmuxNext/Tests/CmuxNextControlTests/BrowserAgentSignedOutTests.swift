@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// `browser.agents.openSignedOut` on every control door an agent has into the cmux browser. The report: with it
/// on, Claude Code in a cmux terminal ran `open "https://mail.google.com/mail/?view=cm&..."`; the tab opened in the
/// Space's signed-in profile, routed like the person's click, and Gmail saved a draft in the person's account.
/// Now a run that says it is an agent's (its caller, the agent its CLI runs under, MCP, or the terminal an agent
/// runs in) opens in the Agents profile, and never opens, reads or drives a tab of the person's profile.
@Suite(.timeLimit(.minutes(1))) struct BrowserAgentSignedOutTests {
    struct PageEngine: BrowserPageEngine {
        func run(_ operation: BrowserPageOperation, tabID: String, url: String?) async throws -> JSONValue { ["value": "ran"] }
    }

    static let personTab = "tab_person0001"
    static let agentTab = "tab_agent00001"

    static func action(_ id: String, category: String = "tab", requires: [String] = [], _ arguments: [String] = []) -> ControlActionInfo {
        ControlActionInfo(id: id, title: id, category: category, categoryTitle: category, cliName: "x " + id, symbol: "globe", keywords: [],
                          shortcut: nil, shortcutConfig: nil,
                          arguments: arguments.map { ControlArgumentInfo(name: $0, title: $0, kind: .string, isRequired: false) },
                          targets: ["tab"], requiresMask: 0, requires: requires, isBound: true, isDebugOnly: false, mainMenu: nil)
    }

    /// ws-1: pane-1 holds a plain terminal (`term-plain`), a terminal Claude Code runs in (`term-claude`, its
    /// hooks report it), a browser tab of the person's profile on Gmail and one of the Agents profile.
    static func snapshot(on: Bool) -> ControlSnapshot {
        var snapshot = ControlSnapshot()
        snapshot.catalog = ControlCatalog(actions: [
            action("openBrowser", ["url", "profile"]), action("tab.focus"),
            action("browser.reload", category: "browser", requires: ["browserFocused"]),
            action("browser.link.openInNewTab", category: "browser", ["url"]),
            action("browserProfile.moveTab", category: "browser", ["browserProfile"]),
            action("browserProfile.newTab", category: "browser", ["browserProfile", "url"]),
        ], targetKinds: ["tab", "pane", "workspace"], debugActionsAvailable: false)
        var topology = ControlTopology()
        topology.isLoaded = true
        topology.daemonState = "connected"
        let plain = ControlTabInfo(id: "tab-plain", surface: "11", kind: "terminal", title: "zsh", terminalID: "term-plain")
        var claude = ControlTabInfo(id: "tab-claude", surface: "12", kind: "terminal", title: "claude", terminalID: "term-claude")
        claude.agent = "claude"
        var person = ControlTabInfo(id: personTab, surface: "13", kind: "browser", title: "Gmail", url: "https://mail.google.com/")
        person.browserProfileID = "default"
        var own = ControlTabInfo(id: agentTab, surface: "14", kind: "browser", title: "Example", url: "https://example.com/")
        own.browserProfileID = BrowserPageService.agentBrowserProfileID
        let pane = ControlPaneInfo(id: "pane-1", handle: "5", selectedTabID: "tab-plain", tabs: [plain, claude, person, own])
        topology.workspaces = [ControlWorkspaceInfo(id: "ws-1", handle: "1", name: "Main",
                                                    screens: [ControlScreenInfo(id: "screen-1", handle: "2", panes: [pane])])]
        topology.windows = [ControlWindowInfo(id: "win-1", workspaceID: "ws-1", isKey: true, isVisible: true, focusedPaneID: "pane-1")]
        topology.focus = ControlFocus(windowID: "win-1", workspaceID: "ws-1", paneID: "pane-1", tabID: "tab-plain")
        snapshot.topology = topology
        snapshot.settings = ["browser": ["agents": ["openSignedOut": .bool(on)]]]
        return snapshot
    }

    func install(on: Bool = true) -> (ControlRouter, OpenBrowserExecutor) {
        let executor = OpenBrowserExecutor()
        let router = ControlRouter(identity: testIdentity(), executor: executor, configuration: .loadTolerant)
        BrowserPageService(engine: PageEngine()).install(on: router)
        router.snapshots.publish { $0 = Self.snapshot(on: on) }
        executor.router.withLock { $0 = router }
        return (router, executor)
    }

    func call(_ router: ControlRouter, _ method: String, _ params: [String: JSONValue]) async -> Result<JSONValue, ControlError> {
        await router.handle(ControlRequest(id: "1", method: method, params: params))
    }

    func openBrowser(_ caller: JSONValue?, origin: String = "script", args: [String: JSONValue] = [:]) -> [String: JSONValue] {
        var params: [String: JSONValue] = ["action": "openBrowser", "args": .object(["url": "https://mail.google.com/mail/?view=cm"].merging(args) { $1 }),
                                           "target": .string("tab:tab-plain"), "origin": .string(origin), "wait": false]
        params["caller"] = caller
        return params
    }

    func profile(_ executor: OpenBrowserExecutor) -> ControlValue? { executor.all.last?.arguments["profile"] }

    /// The report's path from the CLI: `cmux open --link`, `cmux browser open`, `cmux tab new-browser`, each as an
    /// `openBrowser` run whose caller says Claude Code sent it (`CLAUDECODE` in its environment).
    @Test func anAgentsBrowserOpensInTheAgentsProfile() async throws {
        let (router, executor) = install()
        _ = try await call(router, "action.run", openBrowser(["terminal_id": "term-plain", "agent": "claude"])).get()
        #expect(profile(executor) == .string("agent"))
    }

    /// The same run with nothing in the CLI's environment, from the terminal Claude Code runs in, from an agent
    /// session, from a Chief turn, or over MCP.
    @Test func everyAgentSignalCounts() async throws {
        for (caller, origin) in [(JSONValue.object(["terminal_id": "term-claude"]), "script"), (["agent_session": "s1"], "script"),
                                 (["home_chat": true], "script"), (nil, "mcp")] as [(JSONValue?, String)] {
            let (router, executor) = install()
            // The run names its tab, so it is not aimed beside a chat this topology does not show.
            _ = try await call(router, "action.run", openBrowser(caller, origin: origin)).get()
            #expect(profile(executor) == .string("agent"), "\(String(describing: caller)) \(origin)")
        }
    }

    /// The person (their own terminal, their script) and every run while the setting is off keep the
    /// workspace's profile, as before.
    @Test func thePersonAndTheSettingOffAreUnchanged() async throws {
        let (person, personRuns) = install()
        _ = try await call(person, "action.run", openBrowser(["terminal_id": "term-plain"])).get()
        #expect(profile(personRuns) == nil)
        let (off, offRuns) = install(on: false)
        _ = try await call(off, "action.run", openBrowser(["terminal_id": "term-claude", "agent": "claude"])).get()
        #expect(profile(offRuns) == nil)
    }

    /// An agent never names a person's profile for its tab.
    @Test func anAgentNamingThePersonsProfileIsRefused() async throws {
        let (router, executor) = install()
        let refused = await call(router, "action.run", openBrowser(["terminal_id": "term-plain", "agent": "claude"], args: ["profile": "default"]))
        #expect(refused.failure?.code == "agent_signed_out")
        #expect(executor.all.isEmpty)
        _ = try await call(router, "action.run", openBrowser(["terminal_id": "term-plain", "agent": "claude"], args: ["profile": "agent"])).get()
        #expect(profile(executor) == .string("agent"))
    }

    /// `cmux open <url>` from an agent's shell (`browser.open_split`): its forwarded run names no agent, so the
    /// open itself picks the profile.
    @Test func openSplitFromAnAgentsShellOpensSignedOut() async throws {
        let (router, executor) = install()
        _ = try await call(router, "browser.open_split", ["url": "https://mail.google.com/mail/?view=cm", "terminal_id": "term-claude"]).get()
        #expect(executor.all.first?.actionID == "openBrowser")
        #expect(executor.all.first?.arguments["profile"] == .string("agent"))
        let (person, personRuns) = install()
        _ = try await call(person, "browser.open_split", ["url": "https://example.com/", "terminal_id": "term-plain"]).get()
        #expect(personRuns.all.first?.arguments["profile"] == nil)
    }

    /// `cmux browser new-tab` from an agent: the Agents profile.
    @Test func anAgentsNewTabOpensSignedOut() async throws {
        let (router, executor) = install()
        _ = try await call(router, "browser.page.new_tab", ["tab": .string(Self.agentTab), "url": "https://example.com/", "wait": false,
                                                            "caller": ["terminal_id": "term-plain", "agent": "codex"]]).get()
        #expect(profile(executor) == .string("agent"))
    }

    /// An agent's page call never reads or drives a tab of the person's profile; its own tab works, and the
    /// person's own call on their tab works.
    @Test func pageCallsStayOutOfThePersonsProfile() async throws {
        let (router, _) = install()
        let agent: JSONValue = ["terminal_id": "term-plain", "agent": "claude"]
        for method in ["browser.page.eval", "browser.page.snapshot", "browser.page.navigate", "browser.page.click"] {
            let refused = await call(router, method, ["tab": .string(Self.personTab), "caller": agent, "script": "1", "selector": "a",
                                                      "url": "https://evil.example/"])
            #expect(refused.failure?.code == "agent_signed_out", "\(method)")
            #expect(refused.failure?.data?["tab"] == .string(Self.personTab), "\(method)")
        }
        _ = try await call(router, "browser.page.eval", ["tab": .string(Self.agentTab), "caller": agent, "script": "1"]).get()
        _ = try await call(router, "browser.page.eval", ["tab": .string(Self.personTab), "caller": ["terminal_id": "term-plain"], "script": "1"]).get()
        // Listing tabs and reading one's address stay allowed.
        _ = try await call(router, "browser.page.state", ["tab": .string(Self.personTab), "caller": agent]).get()
    }

    /// The actions that would open a tab of the person's profile, or act on one, are refused for an agent.
    @Test func actionsOnThePersonsBrowserAreRefused() async throws {
        let (router, executor) = install()
        let opens = await call(router, "action.run", ["action": "browser.link.openInNewTab", "args": ["url": "https://mail.google.com/"],
                                                      "target": .string("tab:" + Self.personTab), "origin": "mcp", "wait": false])
        #expect(opens.failure?.code == "agent_signed_out")
        let acts = await call(router, "action.run", ["action": "browser.reload", "target": .string("tab:" + Self.personTab),
                                                     "caller": ["terminal_id": "term-claude"], "wait": false])
        #expect(acts.failure?.code == "agent_signed_out")
        #expect(executor.all.isEmpty)
        _ = try await call(router, "action.run", ["action": "browser.reload", "target": .string("tab:" + Self.agentTab),
                                                  "caller": ["terminal_id": "term-claude"], "wait": false]).get()
        #expect(executor.all.map(\.actionID) == ["browser.reload"])
    }

    /// A profile verb moves the agent's own tab into the person's signed-in profile only by refusal; naming the
    /// Agents profile passes. An agent's action with no target acts on the focused tab, which is checked too.
    @Test func profileMovesAndUntargetedActionsStayOutOfThePersonsProfile() async throws {
        let (router, executor) = install()
        let move = await call(router, "action.run", ["action": "browserProfile.moveTab", "args": ["browserProfile": "default"],
                                                     "target": .string("tab:" + Self.agentTab), "origin": "mcp", "wait": false])
        #expect(move.failure?.code == "agent_signed_out")
        _ = try await call(router, "action.run", ["action": "browserProfile.newTab", "args": ["browserProfile": "agent", "url": "https://example.com/"],
                                                  "origin": "mcp", "wait": false]).get()
        #expect(executor.all.map(\.actionID) == ["browserProfile.newTab"])
        router.snapshots.publish { $0.topology.focus.tabID = Self.personTab }
        let untargeted = await call(router, "action.run", ["action": "browser.reload", "origin": "mcp", "wait": false])
        #expect(untargeted.failure?.code == "agent_signed_out", "the focused tab is the person's")
        #expect(executor.all.count == 1)
    }

    /// An agent-only caller (`caller: {agent}`, with no terminal or session — e.g. from tmux or a
    /// cross-session `cmux tab create browser --session X`) still opens signed out and never triggers
    /// `caller_unavailable` on placement.
    @Test func anAgentOnlyCallerOpensSignedOutAndStillResolvesTabs() async throws {
        let (router, executor) = install()
        let agentOnly: JSONValue = ["agent": "claude"]
        _ = try await call(router, "action.run", openBrowser(agentOnly)).get()
        #expect(profile(executor) == .string("agent"))
        _ = try await call(router, "browser.open_split", ["url": "https://mail.google.com/", "caller": agentOnly]).get()
        #expect(profile(executor) == .string("agent"))
        let refused = await call(router, "browser.page.eval", ["tab": .string(Self.personTab), "caller": agentOnly, "script": "1"])
        #expect(refused.failure?.code == "agent_signed_out")
        _ = try await call(router, "browser.page.eval", ["tab": .string(Self.agentTab), "caller": agentOnly, "script": "1"]).get()
    }

    /// `browser.page.right` never lets an agent take or read the page of a person's signed-in tab in the
    /// right column; tab-only state reads remain allowed.
    @Test func browserPageRightStaysOutOfThePersonsProfile() async throws {
        let (router, _) = install()
        router.snapshots.publish { snapshot in
            var claude = ControlTabInfo(id: "tab-claude", surface: "12", kind: "terminal", title: "claude", terminalID: "term-claude")
            claude.agent = "claude"
            var person = ControlTabInfo(id: Self.personTab, surface: "13", kind: "browser", title: "Gmail", url: "https://mail.google.com/")
            person.browserProfileID = "default"
            var left = ControlPaneInfo(id: "pane-left", handle: "5", selectedTabID: "tab-claude", tabs: [claude])
            left.column = 0
            var right = ControlPaneInfo(id: "pane-right", handle: "6", selectedTabID: Self.personTab, tabs: [person])
            right.column = 1
            snapshot.topology.workspaces = [ControlWorkspaceInfo(id: "ws-1", handle: "1", name: "Main",
                                                                 screens: [ControlScreenInfo(id: "screen-1", handle: "2", panes: [left, right])])]
            snapshot.topology.windows = [ControlWindowInfo(id: "win-1", workspaceID: "ws-1", isKey: true, isVisible: true, focusedPaneID: "pane-left")]
            snapshot.topology.focus = ControlFocus(windowID: "win-1", workspaceID: "ws-1", paneID: "pane-left", tabID: "tab-claude")
        }
        let caller: JSONValue = ["terminal_id": "term-claude", "agent": "claude"]
        let take = await call(router, "browser.page.right", ["caller": caller, "agent": "claude", "take": true])
        #expect(take.failure?.code == "agent_signed_out")
        let snap = await call(router, "browser.page.right", ["caller": caller, "agent": "claude", "verb": "browser.page.snapshot"])
        #expect(snap.failure?.code == "agent_signed_out")
        let state = try await call(router, "browser.page.right", ["caller": caller, "agent": "claude", "verb": "browser.page.state"]).get()
        #expect(state["tab"] == .string(Self.personTab))
        #expect(state["shared"] == .bool(true))
    }
}
