import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Unpin of a member of a group sorted by name is the slowest pin action measured (2026-12-10: the mark goes and the row
/// reaches its name place 11-14 display refreshes after the press, against about 4 for Pin).
///
/// The rows show the Unpin at once: the member draws no mark and is listed at its name place. But the list holds a
/// structural reload that moves a workspace whose pin the rows and the App disagree on, for up to 150 ms
/// (`SidebarListView.holdsHalfPin`, `pinHoldWait`), waiting for the other half of a pin to the Pinned band. The App's
/// answer (`PinCommands.isWorkspacePinned`) read the daemon's confirmed records, which hold the pin until the daemon's
/// batch comes back: for that round trip the unpinned member read pinned, listed outside Pinned, so its move waited
/// for the hold's deadline or the daemon, whichever came first. Pin does not wait: its member reads pinned in its group
/// in the rows, which the hold leaves alone. A manual group's Unpin keeps the member's slot, so no move waits.
///
/// The App reads a group member's pin from the document as shown, the person's pending Pin or Unpin included. The
/// counts: after Unpin and after Pin, with the daemon never answering, what the App answers for the member, and that the
/// confirmed records still hold the start, pinned (the path under test ran without the daemon).
@MainActor @Suite(.serialized) struct UnpinReadsTheShownPinTests {
    static let session = "s-local"
    static let section = "sec_m_s-local"
    static let stored = ["alpha", "mike", "zulu"]
    /// The member pinned in its group at the start.
    static let member = "zulu"

    static func documentData() -> Data {
        let orders = ["a", "b", "c"]
        let items = stored.enumerated().map { index, key in
            let pinned = key == member ? #", "extra": {"pinned": true}"# : ""
            return #"{"id": "w_\#(key)", "section": "\#(section)", "parent": "g_pins", "order": "\#(orders[index])", "body": {"type": "workspace", "ref": {"session_id": "\#(session)", "workspace_id": "\#(key)"}}\#(pinned)}"#
        }
        let group = #"{"id": "g_pins", "section": "\#(section)", "order": "a", "body": {"type": "group", "name": "Pins"}, "extra": {"sort": "name"}}"#
        return Data(#"{"revision": "1", "sections": [{"id": "\#(section)", "kind": {"type": "machine", "session_id": "\#(session)"}}], "items": [\#(([group] + items).joined(separator: ","))]}"#.utf8)
    }

    @Test(.timeLimit(.minutes(5)))
    func aGroupMembersPinReadsAsShownBeforeTheDaemonAnswers() async throws {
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
        // A daemon that never answers: every change stays pending for the whole test.
        let document = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: Self.documentData()))
        services.sidebarDoc.store = document
        document.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(20)) { document.isActive }
        try #require(document.isActive, "fixture: the sidebar document did not load")
        let live = { services.sidebarDoc.docMachines.liveRefs() }
        document.show(live: live())
        let controller = try #require(windows.openWindow(workspaces: Self.stored, frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        defer { controller.teardown(); controller.window?.close() }
        windows.didActivate(controller)
        for _ in 0..<50 where controller.workspaceContent == nil { await LargeSessionWindowFixture.drainMain() }
        document.show(live: live())
        controller.sidebar.sameTurn.syncNow(rows: true)
        await LargeSessionWindowFixture.drainMain()

        let item = try #require(services.sidebarDoc.item(workspace: Self.member), "fixture: the document places no item for the member")
        let workspace = try #require(services.workspace(id: Self.member), "fixture: the App has no workspace \(Self.member)")
        let commands = PinCommands(context: AppActionContext(services: services))
        try #require(document.records.isPinned(item: item) && commands.isWorkspacePinned(workspace),
                     "fixture: the member does not start pinned in its group")

        for pinned in [false, true] {
            let press = pinned ? "Pin" : "Unpin"
            try commands.setWorkspacePinned(Self.member, pinned: pinned, origin: .user)
            // Shown, as the document's follower shows it, and the window's rows pass.
            document.show(live: live())
            controller.sidebar.sameTurn.syncNow(rows: true)
            try #require(document.shown?.pinnedInGroup.contains(item) == pinned, "fixture: the shown document does not hold the \(press)")
            // The daemon never answers: the confirmed records keep the start (pinned) through both presses.
            try #require(document.records.isPinned(item: item), "fixture: the daemon answered a press")
            #expect(commands.isWorkspacePinned(workspace) == pinned,
                    "after the \(press), before the daemon's answer, the App reads the member \(pinned ? "unpinned" : "pinned"): the list holds its move for the other half of a band pin")
        }
    }
}
