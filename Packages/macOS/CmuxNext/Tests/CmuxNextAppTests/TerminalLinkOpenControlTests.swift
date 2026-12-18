import AppKit
@testable import CmuxNextApp
@testable import CmuxNextControl
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// `browser.open_link` with a `terminal_id` (#29224): a named terminal that no tab shows refuses
/// a cmux target and opens nothing, so the link never lands in whichever pane has focus; with no
/// `terminal_id` the link still opens from the focused pane.
@MainActor @Suite(.serialized) struct TerminalLinkOpenControlTests {
    private func router(_ services: AppServices, executor: (any ControlActionExecutor)? = nil) -> ControlRouter {
        _ = NSApplication.shared
        let router = ControlRouter(identity: ControlIdentity(version: "1.0", build: "1", bundleID: "com.cmuxterm.app.debug.test", tag: "test",
                                                             processID: getpid()),
                                   executor: executor ?? RegistryControlBridge(registry: services.registry), settings: nil,
                                   configuration: ControlRouter.Configuration(requestDeadline: .seconds(30)))
        router.register(TerminalLinkOpenControl.methods(services: services, router: router))
        return router
    }

    /// Runs `body` with the shared router's cmux opener recording each open (url, source) instead.
    /// The services come first: making them routes `LinkRouter.shared` to them, which the
    /// recorder then replaces; every closure is put back after.
    private func recordingOpens(executor: (any ControlActionExecutor)? = nil, routing: LinkRouting = .fallback,
                                _ body: (ControlRouter) async throws -> Void) async throws -> [(URL, String?)] {
        let links = LinkRouter.shared
        let saved = (links.routing, links.openInCmux, links.appLink, links.sourceTab, links.textEditor)
        defer { (links.routing, links.openInCmux, links.appLink, links.sourceTab, links.textEditor) = saved }
        let services = AppServices(environment: AppEnvironment.current([:]))
        var opened: [(URL, String?)] = []
        links.routing = { routing }
        links.appLink = { _, _ in false }
        links.openInCmux = { url, _, source in opened.append((url, source)) }
        try await body(router(services, executor: executor))
        return opened
    }

    private func openLink(_ router: ControlRouter, _ params: [String: JSONValue]) async -> Result<JSONValue, ControlError> {
        await router.handle(ControlRequest(id: "1", method: "browser.open_link", params: params))
    }

    @Test func aTerminalNoTabShowsIsRefusedAndOpensNothing() async throws {
        let opened = try await recordingOpens { router in
            for target: JSONValue? in [nil, "cmux"] {
                var params: [String: JSONValue] = ["url": "https://login.example.test/device", "terminal_id": "term_gone"]
                params["target"] = target
                let result = await openLink(router, params)
                guard case .failure(let error) = result else {
                    Issue.record("expected not_found, got \(result)")
                    continue
                }
                #expect(error.code == "not_found", "\(error)")
                #expect(!error.message.contains("example.test"), "the URL never goes in an error")
            }
        }
        #expect(opened.isEmpty)
    }

    @Test func aTerminalIDThatIsNotAStringIsInvalid() async throws {
        let opened = try await recordingOpens { router in
            let result = await openLink(router, ["url": "https://login.example.test/", "terminal_id": .number(7), "target": "cmux"])
            guard case .failure(let error) = result else {
                Issue.record("expected invalid_params, got \(result)")
                return
            }
            #expect(error.code == "invalid_params", "\(error)")
        }
        #expect(opened.isEmpty)
    }

    @Test func noTerminalIDStillOpensFromTheFocusedPane() async throws {
        let opened = try await recordingOpens { router in
            let reply = try await openLink(router, ["url": "https://login.example.test/", "target": "cmux"]).get()
            #expect(reply["opened_in"]?.stringValue == "cmux", "\(reply)")
        }
        #expect(opened.count == 1)
        #expect(opened.first?.0.absoluteString == "https://login.example.test/")
        #expect(opened.first?.1 == nil)
    }

    /// The agent's chat (`agent-a`) in its own workspace, while the person looks at Home.
    private func agentTopology() -> ControlSnapshot {
        var snapshot = ControlSnapshot()
        var topology = ControlTopology()
        topology.isLoaded = true
        topology.daemonState = "connected"
        let right = ControlPaneInfo(id: "pane-right", handle: "9", selectedTabID: "tab-right",
                                    tabs: [ControlTabInfo(id: "tab-right", surface: "32", kind: "browser", title: "Docs")])
        var home = ControlWorkspaceInfo(id: "home-key", handle: "10", name: "Home", screens: [ControlScreenInfo(id: "screen-home", handle: "11", panes: [right])])
        home.kind = "home"
        var chat = ControlTabInfo(id: "tab-chat", surface: "41", kind: "conversation", title: "Agent")
        chat.agentSessionID = "agent-a"
        let pane = ControlPaneInfo(id: "pane-agent", handle: "12", selectedTabID: "tab-chat", tabs: [chat])
        let agent = ControlWorkspaceInfo(id: "2487aed7-ede0-435b-85be-ea666881e9ad", handle: "14", name: "Agent work",
                                         screens: [ControlScreenInfo(id: "screen-agent", handle: "13", panes: [pane])])
        topology.workspaces = [home, agent]
        topology.focus = ControlFocus(windowID: "win-1", workspaceID: "home-key", paneID: "pane-right", tabID: "tab-right")
        snapshot.topology = topology
        return snapshot
    }

    /// An agent's `BROWSER` / `open https://…` (no terminal: it runs in an agent chat) opens beside
    /// its own chat, never beside the focused pane in Home (user, 2026-11-18).
    @Test func anAgentsLinkOpensBesideItsOwnChatNotTheFocusedPane() async throws {
        let snapshot = agentTopology()
        let opened = try await recordingOpens { router in
            router.snapshots.publish { $0 = snapshot }
            let reply = try await openLink(router, ["url": "https://github.com/manaflow-ai/cmux/pull/1", "target": "cmux",
                                                    "caller": ["agent_session": "agent-a"]]).get()
            #expect(reply["opened_in"]?.stringValue == "cmux", "\(reply)")
        }
        #expect(opened.count == 1)
        #expect(opened.first?.1 == "tab-chat", "beside the agent's chat: \(String(describing: opened.first?.1))")
    }

    /// An agent whose chat tab is closed opens its link in the workspace its session runs in.
    @Test func anAgentWithAClosedChatOpensItsLinkInItsOwnWorkspace() async throws {
        let snapshot = agentTopology()
        let opened = try await recordingOpens { router in
            router.snapshots.publish { $0 = snapshot }
            _ = try await openLink(router, ["url": "https://github.com/manaflow-ai/cmux/pull/1", "target": "cmux",
                                            "caller": ["agent_session": "agent-gone", "workspace": "2487AED7-EDE0-435B-85BE-EA666881E9AD"]]).get()
        }
        #expect(opened.first?.1 == "tab-chat", "\(String(describing: opened.first?.1))")
    }

    /// An agent cmux cannot place is refused (its shim then uses the default browser); the link
    /// never opens beside the focused pane.
    @Test func anAgentCmuxCannotPlaceIsRefused() async throws {
        let snapshot = agentTopology()
        let opened = try await recordingOpens { router in
            router.snapshots.publish { $0 = snapshot }
            let result = await openLink(router, ["url": "https://login.example.test/", "target": "cmux",
                                                 "caller": ["agent_session": "agent-gone"]])
            guard case .failure(let error) = result else {
                Issue.record("expected caller_unavailable, got \(result)")
                return
            }
            #expect(error.code == "caller_unavailable", "\(error)")
            #expect(!error.message.contains("example.test"), "the URL never goes in an error")
        }
        #expect(opened.isEmpty)
    }

    /// Records each `action.run` instead of running it.
    private final class RecordingRuns: ControlActionExecutor, @unchecked Sendable {
        var runs: [ControlActionRequest] = []
        @MainActor func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { runs.append(request); return .ran }
        @MainActor func performActionTracked(_ request: ControlActionRequest) -> ControlActionRun { ControlActionRun(outcome: performAction(request)) }
    }

    /// A snapshot with `openBrowser` in the catalog and `browser.agents.openSignedOut` on.
    private func signedOutTopology() -> ControlSnapshot {
        var snapshot = agentTopology()
        let url = ControlArgumentInfo(name: "url", title: "URL", kind: .string, isRequired: false)
        let profile = ControlArgumentInfo(name: "profile", title: "Profile", kind: .string, isRequired: false)
        snapshot.catalog = ControlCatalog(actions: [
            ControlActionInfo(id: "openBrowser", title: "Open Browser", category: "tab", categoryTitle: "Tabs", cliName: "tab new-browser",
                              symbol: "globe", keywords: [], shortcut: nil, shortcutConfig: nil, arguments: [url, profile], targets: ["tab"],
                              requiresMask: 0, requires: [], isBound: true, isDebugOnly: false, mainMenu: nil),
        ], targetKinds: ["tab", "pane", "workspace"], debugActionsAvailable: false)
        snapshot.settings = ["browser": ["agents": ["openSignedOut": true]]]
        return snapshot
    }

    /// `browser.agents.openSignedOut` on (the report: Claude Code in a cmux terminal ran
    /// `open "https://mail.google.com/mail/?view=cm&..."` and Gmail saved a draft in the person's account): an
    /// agent's link opens through `openBrowser` in the Agents profile, never as the person's click in their
    /// signed-in profile, nor in the system browser. The person's own link (no agent anywhere) still opens as their click.
    @Test func anAgentsLinkOpensSignedOutWhileTheSettingIsOn() async throws {
        let executor = RecordingRuns()
        let snapshot = signedOutTopology()
        let opened = try await recordingOpens(executor: executor) { router in
            router.snapshots.publish { $0 = snapshot }
            let gmail = "https://mail.google.com/mail/?view=cm&fs=1&su=Hi"
            // From an agent chat's shell (its caller), and from a terminal whose opener's parents include `claude`.
            let fromChat = try await openLink(router, ["url": .string(gmail), "target": "cmux", "caller": ["agent_session": "agent-a"]]).get()
            #expect(fromChat["profile"]?.stringValue == "agent", "\(fromChat)")
            let fromClaude = try await openLink(router, ["url": .string(gmail), "target": "cmux", "callers": ["open", "zsh", "claude"]]).get()
            #expect(fromClaude["opened_in"]?.stringValue == "cmux", "\(fromClaude)")
            // A rule or target naming the system browser (where the person is signed in too) opens signed out as well.
            let toSystem = try await openLink(router, ["url": .string(gmail), "target": "system", "callers": ["open", "zsh", "claude"]]).get()
            #expect(toSystem["opened_in"]?.stringValue == "cmux", "\(toSystem)")
            // The person's own `open` (no agent caller, no agent program among its parents).
            let person = try await openLink(router, ["url": "https://example.com/", "target": "cmux", "callers": ["open", "zsh", "login"]]).get()
            #expect(person["profile"] == nil, "\(person)")
        }
        let runs = executor.runs
        #expect(runs.map(\.actionID) == ["openBrowser", "openBrowser", "openBrowser"])
        #expect(runs.allSatisfy { $0.arguments["profile"] == .string("agent") }, "\(runs)")
        #expect(runs.first?.besideCaller == true, "an agent chat's link opens beside its chat")
        #expect(opened.map(\.0.absoluteString) == ["https://example.com/"], "only the person's link opens as their click")
    }

    /// With the cmux browser off an agent's link is refused, and the refusal tells the `open` shims not to
    /// hand it to the system browser (`BrowserAgentSignedOut.noFallbackData`).
    @Test func anAgentsLinkWithTheBrowserOffIsRefusedWithoutFallback() async throws {
        let executor = RecordingRuns()
        let snapshot = signedOutTopology()
        let off = LinkRouting(opensInCmuxBrowser: true, embeddedHosts: [], externalRules: [], browserEnabled: false)
        let opened = try await recordingOpens(executor: executor, routing: off) { router in
            router.snapshots.publish { $0 = snapshot }
            let result = await openLink(router, ["url": "https://mail.google.com/", "callers": ["open", "zsh", "claude"]])
            guard case .failure(let error) = result else {
                Issue.record("expected agent_signed_out, got \(result)")
                return
            }
            #expect(error.code == BrowserAgentSignedOut.refusalCode, "\(error)")
            #expect(error.data?[BrowserAgentSignedOut.noFallbackData.key]?.stringValue == BrowserAgentSignedOut.noFallbackData.value)
        }
        #expect(executor.runs.isEmpty && opened.isEmpty)
    }
}
