import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// A chat whose creation answered before any pane lists it (or one bound for a new dock column)
/// still belongs to the workspace of the pane it opened in, so its start gets that workspace's
/// folders and agent-home instead of `path.no_start_folder` (customize-composer-nightly).
@MainActor @Suite(.serialized)
struct AgentTabOpeningPaneWorkspaceTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func services() throws -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]), agentPaneEnvironment: AgentChatActionFixture.environment)
        let store = services.daemon.store
        let json = #"{"app":"cmux-tui","protocol":1,"session":"opening-pane-test","generation":"g1"}"#
        store.connectionState = .connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8)))
        store.apply(snapshot: tree())
        let tabs = services.agentTabs
        tabs.localHost = AgentSessionRef.host(installID: "opening-pane-test")
        tabs.holdsTabs = { _ in true }
        tabs.reachable = { _ in true }
        tabs.create = { _, _, _, _, _, _ in try await Task.sleep(for: .seconds(3600)); throw CancellationError() }
        return services
    }

    @MainActor private final class OpenedSelection {
        var revealTurn: String?
    }

    @Test func aPublishedRightSplitAlreadyHasItsSubagentSelection() throws {
        let services = try Self.services()
        let store = services.daemon.store
        let tabs = services.agentTabs
        let screen = try #require(store.workspaces.first?.screens.first)
        let source = try #require(screen.panes.first)
        let machine = services.daemon.machineID
        let selection = OpenedSelection()
        let session = "neon-parent"
        let reveal = "subagent:call_neon"

        withObservationTracking {
            _ = store.tabListRevision
        } onChange: {
            MainActor.assumeIsolated {
                let tab = screen.panes.lazy.flatMap(\.tabs).first { $0.agentSession?.session == session }
                selection.revealTurn = tab.flatMap { tabs.pendingTurns[AgentTabKey(machine: machine, key: $0.id)] }
            }
        }
        let pending = try tabs.open(in: source.handle, of: services.daemon, session: session, split: .right, revealTurn: reveal)
        defer { pending.result?.cancel() }

        #expect(selection.revealTurn == reveal)
    }

    @Test func aTabNoPaneListsYetBelongsToTheWorkspaceOfThePaneItOpenedIn() throws {
        let services = try Self.services()
        let tabs = services.agentTabs
        try #require(tabs.canHostChat, "this build has no agent page")
        let workspace = try #require(services.daemon.store.workspaces.first)
        let pane = try #require(workspace.screens.first?.panes.first)
        let machine = services.daemon.machineID
        let pending = try tabs.open(in: pane.handle, of: services.daemon)
        // The creation answered under an id the tree does not list yet.
        tabs.rekey(pending.key, to: "tab_unlisted", machine: machine)
        #expect(services.daemon.store.workspace(holdingTab: "tab_unlisted") == nil, "the fixture's tree must not list the tab")
        #expect(tabs.workspace(holding: "tab_unlisted", machine: machine) === workspace)
        if AgentTabStore.agentHomes != nil, AgentHome.isSafeID(workspace.id) {
            #expect(tabs.agentHome(of: "tab_unlisted", machine: machine)?.workspace == workspace.id)
        }
        // Closed, it names no workspace: never a fallback past the pane it opened in.
        tabs.release("tab_unlisted", machine: machine)
        #expect(tabs.openedInPane[tabs.tabKey("tab_unlisted", machine: machine)] == nil)
    }
}
