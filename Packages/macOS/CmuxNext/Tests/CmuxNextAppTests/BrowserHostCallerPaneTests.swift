import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// A caller whose workspace disappeared must not open its next tab in the person's window.
@MainActor @Suite(.serialized)
struct BrowserHostCallerPaneTests {
    @Test(arguments: ["workspace", "terminal", "both", "incognito"])
    func anUnresolvableCallerNeverFallsBackToThePersonsPane(_ caller: String) throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(
            #"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let keys = ["user-workspace", "agent-workspace"]
        var tree = DaemonTree(registryID: "s-local", workspaces: keys.enumerated().map { index, key in
            let id = UInt64(index + 1)
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id))])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: key), name: key, screens: [screen])
        })
        tree.personal = PersonalState(workspaces: keys.enumerated().map { index, key in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key), index: index)
        })
        store.apply(snapshot: tree)
        services.windows.ordersWindowsIn = false
        let window = try #require(services.windows.openWindow(workspaces: [keys[0]]))
        defer { window.teardown(); window.window?.close() }
        // Home parks the person's workspace: even without a focused pane it remains a tempting fallback.
        window.state.page = .home
        let source = AppBrowserHostTabs()
        source.services = services
        let tabs = services.cache.browserTabs
        #expect(try source.sessionTabPane(tabs, place: .init()).handle == 1)
        #expect(try source.sessionTabPane(tabs, place: .init(workspace: keys[1])).handle == 2)

        if caller == "incognito" { tabs.isIncognitoPane = { $0.handle == 2 } }
        let workspace = caller == "terminal" ? nil : caller == "incognito" ? keys[1] : "gone-workspace"
        let terminal = caller == "workspace" || caller == "incognito" ? nil : "term_gone"
        #expect(throws: (any Error).self) {
            try source.sessionTabPane(tabs, place: .init(workspace: workspace, terminal: terminal))
        }
        #expect(window.state.workspaceID == keys[0])
        #expect(window.state.page == .home)
        #expect(store.workspaces.count == 2)
    }
}
