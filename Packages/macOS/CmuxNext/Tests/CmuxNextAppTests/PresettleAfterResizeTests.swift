import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Leo 2026-11-29: "i leave a tab then resize another tab and then i go back and then it re-renders instead of simply
/// already being at hte new position". A workspace hid at its old size and was laid out only when shown; once a resize
/// ends, the one hidden last now takes the window's size while hidden (`HiddenWorkspacePresettle`), and no other does.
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
        let presettle = controller.root.presettle
        let host = controller.root.contentHost
        controller.root.layoutSubtreeIfNeeded()
        let before = host.bounds.size
        #expect(next.contentView.isHidden && next.contentView.frame.size == before)
        // Hidden at the window's size: nothing to settle.
        #expect(!presettle.settle(in: host))
        #expect(presettle.hiddenSize(of: next.contentView) == before)
        #expect(presettle.hiddenSize(of: older.contentView) == nil, "only the workspace hidden last is settled")

        let window = try #require(controller.window)
        let settles = presettle.settles
        window.setContentSize(NSSize(width: 1300, height: 820)) // queues the settle (windowDidResize)
        controller.root.layoutSubtreeIfNeeded()
        let after = host.bounds.size
        #expect(after != before)
        _ = presettle.settle(in: host) // the queued task may have run already
        #expect(presettle.settles == settles &+ 1, "one resize settles one workspace once")
        #expect(next.contentView.isHidden, "settling showed the workspace")
        #expect(next.contentView.frame.size == after, "the workspace hidden last kept its old size while hidden")
        #expect(presettle.hiddenSize(of: next.contentView) == before, "the size it hid at must stay: its chats drew nothing hidden")
        #expect(older.contentView.frame.size == before, "an older hidden workspace was laid out too: the cost grows with them")
        // Settled once: a second pass finds nothing.
        #expect(!presettle.settle(in: host))
        #expect(presettle.settles == settles &+ 1)

        // Shown, it forgets the size it hid at.
        state.showWorkspace("k1")
        controller.showWorkspace(requested: state.workspaceID)
        #expect(!next.contentView.isHidden)
        #expect(presettle.hiddenSize(of: next.contentView) == nil)
    }
}
