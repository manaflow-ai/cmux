import AppKit
import CmuxNextBridge
import CmuxNextDesign
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// A cold workspace created for a window inherits the window's room scope before `observe()` builds
/// its panes, so initial pane grounds, loading covers and page document-start scripts already resolve
/// in the room/workspace theme instead of flashing the app fallback.
@Suite(.closesItsWindows)
@MainActor struct WorkspaceInitialThemeScopeTests {
    private static func singlePaneTree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "~")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"workspace-initial-theme-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    @Test func coldWorkspaceInheritsRoomThemeBeforeFirstShow() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        store.apply(snapshot: Self.singlePaneTree())
        let workspace = try #require(store.workspaces.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)

        let roomScope = ThemeScope(level: .room)
        let roomBackground = ThemeRGB(hex: 0x1A2B3C)
        let roomInput = ThemeInput(background: roomBackground, foreground: ThemeRGB(hex: 0xEEEEEE))
        roomScope.setOverride(ThemeSpec("room-custom"), input: roomInput)

        let content = WorkspaceContentController(workspace: workspace, daemon: services.daemon, services: services,
                                                 state: state, parentThemeScope: roomScope)
        defer { withExtendedLifetime((services, state, roomScope)) { content.teardown() } }

        #expect(content.themeScope.tokens.windowBackground == roomScope.tokens.windowBackground)
        let pane = try #require(content.panes.values.first)
        #expect(pane.view.themeTokens.windowBackground == roomScope.tokens.windowBackground)
    }

    /// The pane's view is in no container here, so only making the pane can give it the scope: the colors its first page
    /// starts with are the workspace's before the layout, a window or a first show has touched it.
    @Test func aPaneMadeInAThemedWorkspaceHasItsScopeBeforeItsFirstPage() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        store.apply(snapshot: Self.singlePaneTree())
        let workspace = try #require(store.workspaces.first)
        let model = try #require(workspace.screens.first?.panes.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let roomScope = ThemeScope(level: .room)
        roomScope.setOverride(ThemeSpec("room-custom"), input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE)))
        let content = WorkspaceContentController(workspace: workspace, daemon: services.daemon, services: services,
                                                 state: state, parentThemeScope: roomScope)
        defer { withExtendedLifetime((services, state, roomScope)) { content.teardown() } }

        let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id), services: services,
                                  state: state, workspace: content)
        defer { pane.teardown() }

        #expect(pane.view.superview == nil)
        #expect(pane.view.paneScope.parent === content.themeScope)
        #expect(pane.view.paneScope.tokens.windowBackground == roomScope.tokens.windowBackground)
    }
}
