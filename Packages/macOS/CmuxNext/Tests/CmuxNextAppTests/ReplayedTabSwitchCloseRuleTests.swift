import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextActions
import CmuxNextTestSupport
import Foundation
import Testing

/// The tab close rule (close-focus.md, "One close-selection rule") hears a person's tab switch, and only a person's: a
/// person's switch to a tab outside the opener family forgets the pane's opener relations (Chrome's rule), and a tool's
/// switch (the CLI, MCP, a script) keeps them. A key the app holds during a New Tab creation and runs again later
/// (``NewTabInputCoordinator/replay(_:held:in:router:keyboard:readyPage:)``) is a person's key. Before, the focus source
/// named only the event of `NSApplication.sendEvent`, so the replayed Ctrl-<number> counted as a tool's switch: the
/// relations stayed, and Cmd-W on the tab went to its opener's other tab, not to the tab beside it.
/// Driven through the real key router, the window's focus coordinator, its pane and its close rule.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ReplayedTabSwitchCloseRuleTests {
    /// One workspace, one pane with four tabs: T1 B A X.
    private static func tree() -> DaemonTree {
        let tabs = (1...4).map { TabSnapshot(surface: SurfaceID(rawValue: UInt64($0)), title: "t\($0)") }
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "rule-ws"), name: "rule", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "rule-ws"), index: 0)])
        return tree
    }

    /// The window on the tree, its pane on T1, with A and B made from T1 in the background (a task's tabs).
    private static func withPane(_ body: (AppServices, NSWindow, PaneController) async throws -> Void) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree())
        let controller = try #require(services.windows.openWindow(workspaces: ["rule-ws"], frame: CGRect(x: 200, y: 200, width: 1000, height: 700)))
        defer {
            controller.teardown()
            controller.window?.close()
        }
        for _ in 0..<200 where controller.workspaceContent?.panes.first?.value.orderedIDs.count != 4 { try await Task.sleep(for: .milliseconds(10)) }
        let pane = try #require(controller.workspaceContent?.panes.first?.value)
        let tabs = pane.orderedIDs
        try #require(tabs.count == 4, "the pane never listed its four tabs: \(tabs)")
        controller.focus.send(.focusPane(pane.paneKey, source: .programmatic))
        try #require(pane.stripModel.selectedID == tabs[0], "set-up: T1 is not selected")
        let rule = try #require(pane.state?.selection.closeRule)
        rule.made(tabs[2].rawValue, from: tabs[0].rawValue, in: pane.paneKey, foreground: false)
        rule.made(tabs[1].rawValue, from: tabs[0].rawValue, in: pane.paneKey, foreground: false)
        try #require(!rule.isEmpty, "set-up: the close rule holds no relation")
        try await body(services, try #require(controller.window), pane)
    }

    /// The tab the pane selects when A, its third tab, closes: the strip's own close rule (the tab's id).
    private static func successorOfA(in pane: PaneController) throws -> String? {
        let tabs = pane.orderedIDs, closer = try #require(pane.stripModel.closeSuccessor)
        let surviving = tabs.filter { $0 != tabs[2] }
        return closer(tabs[2], tabs, surviving, Set(surviving), [:])?.rawValue
    }

    /// Ctrl-<number>, the shipped Select Tab by Number key.
    private static func controlDigit(_ digit: Int, in window: NSWindow) throws -> NSEvent {
        let codes: [Int: UInt16] = [1: 18, 2: 19, 3: 20, 4: 21]
        let code = try #require(codes[digit])
        return try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, characters: "\(digit)",
                                             charactersIgnoringModifiers: "\(digit)", isARepeat: false, keyCode: code))
    }

    /// A person's Ctrl-4 (X) then Ctrl-3 (A), held during a New Tab creation and run again by the router: the switch
    /// to X, outside the family, forgets the relations, so Cmd-W on A selects X, the tab after it.
    @Test func aReplayedHeldTabSwitchIsAPersonsSwitch() async throws {
        try await Self.withPane { services, window, pane in
            let tabs = pane.orderedIDs
            for (digit, tab) in [(4, tabs[3]), (3, tabs[2])] {
                let key = try Self.controlDigit(digit, in: window)
                NewTabInputCoordinator.replay(key, held: key, in: window, router: services.keyRouter)
                try #require(pane.stripModel.selectedID == tab, "the replayed Ctrl-\(digit) did not select tab \(digit): \(String(describing: pane.stripModel.selectedID))")
            }
            let pick = try Self.successorOfA(in: pane)
            #expect(pick == tabs[3].rawValue, "Cmd-W on A selects \(String(describing: pick)); X is \(tabs[3].rawValue), B (the kept relation) \(tabs[1].rawValue)")
        }
    }

    /// The same two switches by a tool (the CLI's Select Tab by Number): the relations stay, so Cmd-W on A selects B,
    /// the other tab its opener T1 made.
    @Test func aToolsTabSwitchKeepsTheRelations() async throws {
        try await Self.withPane { services, _, pane in
            let tabs = pane.orderedIDs
            for (number, tab) in [(4, tabs[3]), (3, tabs[2])] {
                _ = services.registry.perform("selectSurfaceByNumber", invocation: ActionInvocation(arguments: ["index": .int(number)], origin: .cli,
                                                                                                    focusRequested: true))
                try #require(pane.stripModel.selectedID == tab, "the CLI's select \(number) did not select it: \(String(describing: pane.stripModel.selectedID))")
            }
            let pick = try Self.successorOfA(in: pane)
            #expect(pick == tabs[1].rawValue, "Cmd-W on A selects \(String(describing: pick)); B is \(tabs[1].rawValue)")
        }
    }
}
