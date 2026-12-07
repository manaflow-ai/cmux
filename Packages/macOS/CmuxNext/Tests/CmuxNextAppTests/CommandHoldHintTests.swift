import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Holding Command shows the Control keys too (Lawrence 2026-12-04: "holding cmd should show ctrl
/// hints"): the tab strip's Select Tab 1…9 chips (Ctrl-1…9) show beside the sidebar's Cmd-1…9, so
/// one hold shows every number. A key under the held modifier wins, so the titlebar's Back / Forward
/// keep ⌥⌘, / ⌥⌘. (Lawrence: "global focus history back and forth should not have ctrl +/- shortcuts").
/// Every chip reads the window's real, resolved binding table.
@MainActor @Suite(.serialized)
struct CommandHoldHintTests {
    private static func tree() -> DaemonTree {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [
            TabSnapshot(surface: SurfaceID(rawValue: 1), title: "one"),
            TabSnapshot(surface: SurfaceID(rawValue: 2), title: "two"),
        ])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "cmd-hold-ws"), name: "hints", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "cmd-hold-ws"), index: 0)])
        return tree
    }

    /// One window, one pane with two tabs, its strip and sidebar laid out (the sidebar list draws its
    /// rows only after a reload, as in ShortcutHintScrollTests).
    private static func window() async throws -> WindowController {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["cmd-hold-ws"], frame: CGRect(x: 200, y: 200, width: 1200, height: 760)))
        let hints = try #require(controller.shortcutHints)
        let sidebar = controller.sidebar.container.sidebarView
        func tabChips() -> Int { hints.hints(held: [.control]).filter { $0.target?.hasPrefix("tab:") == true }.count }
        func workspaceChips() -> Int { hints.hints(held: [.command]).filter { $0.target?.hasPrefix("workspace:") == true }.count }
        for _ in 0..<300 where tabChips() < 2 || workspaceChips() < 1 {
            controller.root.layoutSubtreeIfNeeded()
            controller.workspaceContent?.contentView.layoutSubtreeIfNeeded()
            sidebar.layoutSubtreeIfNeeded()
            sidebar.list.reload(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(tabChips() == 2, "a Control hold never showed the two tabs' chips: \(hints.hints(held: [.control]).map(\.text))")
        try #require(workspaceChips() >= 1, "the sidebar never showed a row to put a chip on")
        return controller
    }

    private static func chips(_ controller: WindowController, held: NSEvent.ModifierFlags, prefix: String) throws -> [String] {
        try #require(controller.shortcutHints).hints(held: held).filter { $0.target?.hasPrefix(prefix) == true }.map(\.text)
    }

    @Test func commandHoldShowsTheTabStripsControlNumbers() async throws {
        let controller = try await Self.window()
        defer { controller.window?.close() }
        let control = try Self.chips(controller, held: [.control], prefix: "tab:")
        #expect(control == ["1", "2"].map { Shortcut($0, modifiers: [.control]).displayString })
        let command = try Self.chips(controller, held: [.command], prefix: "tab:")
        #expect(command == control, "holding ⌘ shows \(command) on the tabs, not their ⌃ keys \(control)")
        let workspaces = try Self.chips(controller, held: [.command], prefix: "workspace:")
        // The sidebar keeps its own ⌘ digits (a Home row, when shown, takes ⌘1 first).
        #expect(!workspaces.isEmpty && workspaces.allSatisfy { $0.hasPrefix("⌘") },
                "holding ⌘ still shows the sidebar's own ⌘ digits: \(workspaces)")
    }

    /// The Control keys a Command hold adds never put a Ctrl-- chip on the titlebar's Back / Forward:
    /// those arrows keep their own ⌥⌘, / ⌥⌘., which a Command hold already shows. (Ctrl-- / Ctrl-Shift--
    /// left the catalog, cmux-action-catalog tests/history_keys.rs; this holds on either app FFI pin.)
    @Test func commandHoldShowsNoControlMinusOnTheHistoryArrows() async throws {
        let controller = try await Self.window()
        defer { controller.window?.close() }
        let hints = try #require(controller.shortcutHints)
        let minus = [Shortcut("-", modifiers: [.control]), Shortcut("-", modifiers: [.control, .shift])].map(\.displayString)
        let texts = hints.hints(held: [.command]).map(\.text)
        #expect(!texts.contains(where: minus.contains), "holding ⌘ shows a Ctrl-minus history key: \(texts)")
    }
}
