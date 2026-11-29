import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Leo 2026-11-29: "i leave a tab then resize another tab and then i go back and then it re-renders instead of simply
/// already being at hte new position". A workspace hid at its old size and was laid out only when shown; once a resize
/// ends, the one parked most recently now takes the window's size while hidden, and no other parked one does.
@MainActor struct PresettleAfterResizeTests {
    private static func tree(_ keys: [String]) -> DaemonTree {
        var tree = DaemonTree(registryID: "s-local", workspaces: keys.enumerated().map { index, key in
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(index + 1)), tabs: [TabSnapshot(surface: SurfaceID(rawValue: UInt64(index + 1)), title: "~")])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(index + 1)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key), name: key, screens: [screen])
        })
        tree.personal = PersonalState(workspaces: keys.enumerated().map { index, key in
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: key), index: index)
        })
        return tree
    }

    @Test func aResizeSettlesOnlyTheLikelyNextWorkspaceWhileHidden() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        let keys = ["k0", "k1", "k2"]
        store.apply(snapshot: Self.tree(keys))
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"presettle","workspace_key":"k0"}"#.utf8))
        let state = WindowState(record: record)
        services.windows.registry.provisional[state.id] = keys
        let controller = WindowController(state: state, services: services, frame: NSRect(x: 200, y: 200, width: 1100, height: 720))
        defer {
            controller.teardown()
            controller.window?.close()
        }
        for key in keys {
            state.showWorkspace(key)
            controller.showWorkspace(requested: state.workspaceID)
        }
        let older = try #require(controller.parked["k0"])
        let next = try #require(controller.parked["k1"])
        controller.root.layoutSubtreeIfNeeded()
        let before = controller.root.contentHost.bounds.size
        #expect(next.contentView.isHidden && next.contentView.frame.size == before)
        // Shown again at the size it hid at: nothing to settle.
        #expect(controller.likelyNextParked == nil)
        #expect(!controller.presettleLikelyNext())

        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 1300, height: 820))
        controller.root.layoutSubtreeIfNeeded()
        let after = controller.root.contentHost.bounds.size
        #expect(after != before)
        #expect(controller.likelyNextParked === next, "the most recently parked workspace is the one a switch back shows")

        let presettles = WindowController.presettles
        #expect(controller.presettleLikelyNext())
        #expect(WindowController.presettles == presettles &+ 1)
        #expect(next.contentView.isHidden, "settling showed the workspace")
        #expect(next.contentView.frame.size == after, "the likely next workspace kept its old size while hidden")
        #expect(next.contentView.hiddenAtSize == before, "the size it hid at must stay: its chats drew nothing hidden")
        #expect(older.contentView.frame.size == before, "an older parked workspace was laid out too: the cost grows with them")
        // Settled once: a second pass finds nothing.
        #expect(controller.likelyNextParked == nil)
        #expect(!controller.presettleLikelyNext())

        // Shown, it forgets the size it hid at.
        state.showWorkspace("k1")
        controller.showWorkspace(requested: state.workspaceID)
        #expect(!next.contentView.isHidden)
        #expect(next.contentView.hiddenAtSize == nil)
    }
}
