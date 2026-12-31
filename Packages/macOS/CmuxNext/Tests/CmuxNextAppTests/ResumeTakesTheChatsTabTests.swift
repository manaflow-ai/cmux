import CmuxNextActions
import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// `/resume` and a pick opened the chat in a new workspace, away from the chat it was typed in. The pick
/// takes that chat's tab; a plain search (Command-K, Show all) leaves the chat it was asked from alone.
@Suite(.closesItsWindows)
@MainActor struct ResumeTakesTheChatsTabTests {
    private static func services() throws -> AppServices {
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.agentTabs.localHost = "install:resume-test"
        let json = #"{"app":"cmux-tui","protocol":1,"session":"resume-test","generation":"g1"}"#
        services.daemon.store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8)))
        let tabs = [("install:resume-test", "s-1"), ("install:resume-test", nil), ("chief:home", "s-chief")].enumerated().map { index, chat in
            var tab = TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), kind: .conversation, title: "chat", browserRenderer: "frontend")
            tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: chat.0, session: chat.1, harness: "claude"))
            return tab
        }
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])]))
        return services
    }

    private static func key(_ surface: UInt64, _ services: AppServices) throws -> String {
        try #require(services.daemon.store.tab(surface: SurfaceID(rawValue: surface))).id
    }

    private static func search(from tab: String?, resumes: Bool) -> ActionInvocation {
        ActionInvocation(target: tab.map { ActionTargetRef(kind: .tab, id: $0) },
                         arguments: resumes ? [AgentPaneModel.resumesHereArgument: .string("true")] : [:])
    }

    @Test func onlyResumeAndAnUnstartedChatGiveTheirTab() throws {
        let services = try Self.services()
        let started = try Self.key(1, services), unstarted = try Self.key(2, services)
        #expect(AgentChatsPalettePage.replacedTab(Self.search(from: started, resumes: true), services: services) == started)
        #expect(AgentChatsPalettePage.replacedTab(Self.search(from: started, resumes: false), services: services) == nil)
        #expect(AgentChatsPalettePage.replacedTab(Self.search(from: unstarted, resumes: false), services: services) == unstarted)
        #expect(AgentChatsPalettePage.replacedTab(Self.search(from: nil, resumes: false), services: services) == nil)
    }

    @Test func chiefKeepsItsTab() throws {
        let services = try Self.services()
        #expect(services.agentTabs.givesPlaceToResumedChat(try Self.key(1, services)))
        #expect(!services.agentTabs.givesPlaceToResumedChat(try Self.key(3, services)))
    }
}
