import AppKit
import CmuxNextDaemon
import CmuxNextResources
import CmuxNextTabs
import Testing
@testable import CmuxNextApp

/// NIGHTLY 4776397360201 (2026-12-07): under memory pressure "warning", the browser hibernation measured
/// `ResourceTarget.everything` to rank its pages, at most every 30 s. On Lawrence's Mac that was 1,188 chat
/// tabs: 1,049 `_acpmux/session_resources` requests in one burst (38 s of acpmux handler time), and a
/// `terminal-resources` request to every terminal daemon, for a ranking that reads only the browser pages
/// it may discard (`BrowserHibernation.candidate`). An agent runs in acpmux, so discarding its page frees
/// none of the agent's memory either. The hibernation measures only those pages: no agent, no daemon.
@MainActor @Suite(.serialized)
struct HibernationMemoryAsksNoAgentTests {
    private static let host = "install:this-mac"

    /// `count` workspaces, each with a started chat, a terminal and a browser page, on this Mac's store.
    private static func services(workspaces count: UInt64) -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.agentTabs.localHost = host
        services.machines.local.store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: id * 10 + 1), kind: .conversation, title: "Fix the build", url: "about:blank")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "s-\(id)", harness: "claude"))
            let terminal = TabSnapshot(surface: SurfaceID(rawValue: id * 10 + 2), kind: .pty, title: "zsh")
            let page = TabSnapshot(surface: SurfaceID(rawValue: id * 10 + 3), kind: .browser, title: "Docs", url: "https://example.com")
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [chat, terminal, page])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
        return services
    }

    @Test func hibernationMeasuresNoAgentAndNoDaemon() throws {
        let services = Self.services(workspaces: 20)
        let everything = services.resources.resolve(.everything)
        try #require(everything.agents.count == 20, "fixture: one started chat per workspace")
        try #require(everything.daemons.count == 1, "fixture: the terminals' daemon")

        let measured = services.resources.resolve(services.hibernationMemoryTarget)
        #expect(measured.agents.isEmpty, "a hibernation memory sample asked acpmux about \(measured.agents.count) chats")
        #expect(measured.daemons.isEmpty, "a hibernation memory sample asked \(measured.daemons.count) terminal daemons")
        withExtendedLifetime(services) {}
    }

    /// The pages target keeps the tabs it names, a chat's page too (its WebContent process), and asks no agent.
    @Test func pagesTargetKeepsItsTabsAndAsksNoAgent() throws {
        let services = Self.services(workspaces: 3)
        let tabs = services.machines.local.store.workspaces.flatMap { $0.screens.flatMap(\.panes).flatMap(\.tabs) }
        let named = tabs.filter { $0.kind != .pty }.map(\.id)
        try #require(named.count == 6, "fixture: three chats and three pages")

        let measured = services.resources.resolve(.pages(named))
        #expect(Set(measured.tabs.map(\.tabID)) == Set(named))
        #expect(measured.agents.isEmpty, "the pages target asked acpmux about \(measured.agents.count) chats")
        #expect(measured.daemons.isEmpty)
        #expect(!measured.includesAppShare)
        withExtendedLifetime(services) {}
    }
}
