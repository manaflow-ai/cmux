import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDesign
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A notification moves its workspace to the top of its group (`notifications.attention.moveToTop`). The person did not
/// make that move, but on the sidebar document it went out as a user's move and put an undo step: Cmd-Z took the
/// notification's move back, where the person meant to undo their own last change. The app's own move puts no step; the
/// same move by Move Workspace to Top still puts one.
@MainActor @Suite(.serialized) struct NotificationMoveIsNoUndoStepTests {
    static let session = "s-local"
    static let section = "sec_m_s-local"
    /// Key of each workspace, in the document's stored order inside its one group.
    static let stored = ["mike", "zulu", "alpha"]

    static func documentData() -> Data {
        let orders = ["a", "b", "c"]
        let items = stored.enumerated().map { index, key in
            #"{"id": "w_\#(key)", "section": "\#(section)", "parent": "g_1", "order": "\#(orders[index])", "body": {"type": "workspace", "ref": {"session_id": "\#(session)", "workspace_id": "\#(key)"}}}"#
        }
        let group = #"{"id": "g_1", "section": "\#(section)", "order": "a", "body": {"type": "group", "name": "Group"}}"#
        return Data(#"{"revision": "1", "sections": [{"id": "\#(section)", "kind": {"type": "machine", "session_id": "\#(session)"}}], "items": [\#(([group] + items).joined(separator: ","))]}"#.utf8)
    }

    /// The members of the document's one group, in the stored order.
    static func placed(_ document: SidebarDocStore) -> [String] {
        for case let .group(group) in document.shown?.machines[session] ?? [] { return group.members.map(\.workspaceID) }
        return []
    }

    @Test(.timeLimit(.minutes(5)))
    func aNotificationsMoveToTheTopPutsNoUndoStepAndMoveToTopStillDoes() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        let windows = services.windows
        windows.ordersWindowsIn = false
        _ = services.sidebarLayout
        let store = services.machines.local.store
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        var tree = DaemonTree(registryID: Self.session, workspaces: Self.stored.enumerated().map { index, key in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key),
                              resourceID: ResourceID(rawValue: key), name: key)
        })
        tree.personal = PersonalState(workspaces: Self.stored.enumerated().map { index, key in
            PersonalWorkspace(sessionID: Self.session, workspaceKey: WorkspaceKey(rawValue: key), index: index)
        })
        store.apply(snapshot: tree)
        let document = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: Self.documentData()))
        services.sidebarDoc.store = document
        document.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(20)) { document.isActive }
        try #require(document.isActive, "fixture: the sidebar document did not load")
        document.show(live: services.sidebarDoc.docMachines.liveRefs())
        // The window shows "zulu"; a notified workspace a window shows stays where it is, so "alpha" and "mike" move.
        let controller = try #require(windows.openWindow(workspaces: ["zulu", "mike", "alpha"], frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        defer { controller.teardown(); controller.window?.close() }
        windows.didActivate(controller)
        for _ in 0..<50 where controller.workspaceContent == nil { await LargeSessionWindowFixture.drainMain() }
        if controller.state.workspaceID != "zulu" { controller.state.workspaceID = "zulu" }
        await LargeSessionWindowFixture.drainMain()
        document.show(live: services.sidebarDoc.docMachines.liveRefs())
        let bridge = controller.sidebar
        bridge.sameTurn.syncNow(rows: true)
        await LargeSessionWindowFixture.drainMain()
        try #require(services.sidebarDoc.isActive && services.sidebarDoc.store === document && bridge.model.docDrag != nil,
                     "fixture: the window's rows are not on the sidebar document")
        try #require(Self.placed(document) == Self.stored, "fixture: the document stores \(Self.placed(document))")
        let alpha = try #require(services.machines.workspace(id: "alpha")?.0, "fixture: no workspace alpha")
        let mike = try #require(services.machines.workspace(id: "mike")?.0, "fixture: no workspace mike")
        try #require(DesignSettings.shared.attention.movesToTop(finishedTurn: true), "fixture: move to top is off")

        // Every change that asks for an undo step, counted.
        var steps: [String] = []
        document.onUndoPending = { title in
            steps.append(title)
            return nil
        }

        // The notification's move: the row goes first in its group, and no undo step is asked for.
        services.notifications.moveToTop(alpha, finishedTurn: true)
        try #require(Self.placed(document).first == "alpha",
                     "the path under test did not run: the document stores \(Self.placed(document)) after the notification")
        #expect(steps.isEmpty, "a notification's move asked for an undo step: \(steps)")

        // The control: the person's own Move to Top of the same kind still puts its step.
        #expect(WorkspaceVerbHandlers.place(mike, .top(anchor: mike.id), in: bridge, services: services))
        #expect(Self.placed(document).first == "mike", "Move to Top did not move: the document stores \(Self.placed(document))")
        #expect(steps.count == 1, "the person's Move to Top put \(steps.count) undo steps")
    }
}
