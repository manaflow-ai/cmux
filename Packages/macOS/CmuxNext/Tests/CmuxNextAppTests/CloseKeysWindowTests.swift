import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// Lawrence 2026-12-05: "if user has a window with only chief, and presses cmd w or cmd shift w, we
/// should close that window." One close-key rule (cmux-window-rules `close_key`, its table in
/// `close_key_tests.rs`; plans/cmux-next/close-keys.md): a press that would leave the window holding
/// nothing a person can close closes the window, as its close button does; any other press closes
/// the focused tab or workspace as before. Before, the last tab's close closed its workspace and left
/// the window open on its Home, and Cmd-W there did nothing. Each case runs the app's own action
/// against a same-tree cmux-tui daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct CloseKeysWindowTests {
    private static func press(_ id: ActionID, _ services: AppServices) -> Bool {
        services.registry.perform(id, invocation: ActionInvocation(origin: .user))
    }

    /// The window's one workspace and its pane, with `extra` more tabs; the pane has the focus.
    private static func window(_ services: AppServices, _ connection: DaemonConnection, extra: Int) async throws -> (WindowController, PaneController) {
        let store = services.daemon.store
        let window = try #require(services.windows.active)
        let model = try #require(store.workspaces.first { !$0.isAnyHome }?.screens.first?.panes.first)
        let pane = try #require(services.paneController(for: model))
        for index in 0..<extra {
            _ = try await connection.newFrontendBrowserTab(url: "https://example.com/\(index)", engine: .webkit, in: model.handle, activate: false)
        }
        try await PinnedPageTests.until({ pane.stripModel.orderedTabs.count == 1 + extra },
                                        report: { "the pane holds \(pane.orderedIDs.map(\.rawValue)), wanted \(1 + extra) tabs" })
        PaneHandlers.focus(pane.layoutPaneID, in: try #require(window.workspaceContent))
        return (window, pane)
    }

    private static func isOpen(_ window: WindowController, _ services: AppServices) -> Bool {
        services.windows.controllers.contains { $0 === window }
    }

    /// Cmd-W on one of two tabs closes that tab and keeps the window; Cmd-W on the window's last tab
    /// closes the window (case 2), which Reopen Closed brings back.
    @Test func cmdWOnTheWindowsLastTabClosesTheWindow() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (window, pane) = try await Self.window(services, connection, extra: 1)
            #expect(Self.press("closeTab", services))
            try await PinnedPageTests.until({ pane.stripModel.orderedTabs.count == 1 },
                                            report: { "Cmd-W on one of two tabs left \(pane.orderedIDs.map(\.rawValue))" })
            #expect(Self.isOpen(window, services), "a window with a tab left stays")
            #expect(Self.press("closeTab", services))
            try await PinnedPageTests.until({ !Self.isOpen(window, services) }, report: { "Cmd-W on the last tab left the window open" })
            #expect(services.windows.reopenClosedWindow(), "the closed window comes back")
        }
    }

    /// Shift-Cmd-W on the window's only workspace closes the window, not only the workspace.
    @Test func shiftCmdWOnTheWindowsLastWorkspaceClosesTheWindow() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let (window, _) = try await Self.window(services, connection, extra: 1)
            #expect(Self.press("closeWorkspace", services))
            try await PinnedPageTests.until({ !Self.isOpen(window, services) }, report: { "Shift-Cmd-W on the last workspace left the window open" })
        }
    }

    /// A window holding only its Home's Chief (case 1, Lawrence's report): Cmd-W and Shift-Cmd-W close
    /// the window. Before, Cmd-W on the Chief did nothing and Shift-Cmd-W was refused ("Home can't be
    /// closed"). The window's other workspace goes by a daemon close, never a key.
    @Test(arguments: ["closeTab", "closeWorkspace"] as [ActionID])
    func aWindowHoldingOnlyItsChiefCloses(_ key: ActionID) async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let (window, home) = try await HomeSplitKeysTests.showHome(services, connection)
            let others = services.windows.registry.members(of: window.state.id).filter { $0 != home.id }
            for other in others {
                try await connection.closeWorkspace(try #require(services.workspace(id: other)?.key), endTerminals: true)
            }
            try await PasswordManagerRouteTests.until({ services.windows.registry.members(of: window.state.id).allSatisfy { $0 == home.id } },
                                                      report: { "the window still lists \(services.windows.registry.members(of: window.state.id))" })
            #expect(Self.isOpen(window, services), "the window keeps its Home")
            #expect(Self.press(key, services))
            try await PasswordManagerRouteTests.until({ !Self.isOpen(window, services) },
                                                      report: { "\(key.rawValue) in a window holding only its Chief left the window open" })
        }
    }
}
