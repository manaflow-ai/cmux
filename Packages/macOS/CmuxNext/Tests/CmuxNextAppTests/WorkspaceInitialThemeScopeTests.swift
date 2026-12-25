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
        func chain() -> String { var out: [String] = []; var v: NSView? = pane.view; while let x = v { out.append("\(type(of: x)) \(x.frame)"); v = x.superview }; return out.joined(separator: " < ") }
        print("PROBE theme before", chain(), pane.view.themeTokens.windowBackground)
        content.contentView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        content.contentView.layoutSubtreeIfNeeded()
        print("PROBE theme after layout", chain(), pane.view.themeTokens.windowBackground)
        #expect(pane.view.themeTokens.windowBackground == roomScope.tokens.windowBackground)
    }
}
