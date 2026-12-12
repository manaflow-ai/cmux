import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A person's Pin or Unpin of a group member costs one projection, at any workspace count (the verifier's NO on the
/// press-turn pin, 2026-12-10: on 1,500 workspaces the try app's main thread answered its socket about a quarter as
/// often as the base's while pinning).
///
/// The press lays the change on the rows already shown and makes no projection (`SidebarDocStore.setPinned`). Two
/// callers then wanted the same projection, made off the main actor: the press's own confirming show
/// (`reshowOffMain`) and the app's document follower, woken by the same version change (`SidebarDocMachines.follow`,
/// `showOffMain`). Neither found the other's in the cache, since neither had finished, so each made one: two full
/// `project` calls per press, each holding the mirror's lock that the main thread's mirror calls wait on. The base made
/// one, on the main thread, and its follower found it cached.
///
/// The counts, per press, from the press until both shows are in: the projections made (one wanted, none of them on the
/// main thread) and the changes of the shown document (one wanted: the press's own; each is a rows pass). Both at 3 workspaces and with 400 loose ones beside
/// the group, so the count does not grow with the session. The follower's step runs as the app runs it, a task woken in
/// the press's turn. The daemon never answers.
@MainActor @Suite(.serialized) struct PinProjectionsPerPressTests {
    typealias Fixture = PinShowsInThePressTurnTests
    static let section = Fixture.section

    /// `PinShowsInThePressTurnTests.documentData` with `loose` workspaces after the group, outside it.
    static func documentData(loose: [String]) -> Data {
        let orders = ["a", "b", "c"]
        let members = Fixture.stored.enumerated().map { index, key in
            #"{"id": "w_\#(key)", "section": "\#(section)", "parent": "g_pins", "order": "\#(orders[index])", "body": {"type": "workspace", "ref": {"session_id": "\#(Fixture.session)", "workspace_id": "\#(key)"}}}"#
        }
        let others = loose.map { key in
            #"{"id": "w_\#(key)", "section": "\#(section)", "order": "b\#(key)", "body": {"type": "workspace", "ref": {"session_id": "\#(Fixture.session)", "workspace_id": "\#(key)"}}}"#
        }
        let group = #"{"id": "g_pins", "section": "\#(section)", "order": "a", "body": {"type": "group", "name": "Pins"}}"#
        return Data(#"{"revision": "1", "sections": [{"id": "\#(section)", "kind": {"type": "machine", "session_id": "\#(Fixture.session)"}}], "items": [\#(([group] + members + others).joined(separator: ","))]}"#.utf8)
    }

    @Test(.timeLimit(.minutes(5)), arguments: [0, 400])
    func pinAndUnpinOfAGroupMemberMakeOneProjectionEach(loose count: Int) async throws {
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
        let loose = (0..<count).map { String(format: "l%04d", $0) }
        let keys = Fixture.stored + loose
        var tree = DaemonTree(registryID: Fixture.session, workspaces: keys.enumerated().map { index, key in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: key),
                              resourceID: ResourceID(rawValue: key), name: key)
        })
        tree.personal = PersonalState(workspaces: keys.enumerated().map { index, key in
            PersonalWorkspace(sessionID: Fixture.session, workspaceKey: WorkspaceKey(rawValue: key), index: index)
        })
        store.apply(snapshot: tree)
        let document = SidebarDocStore(remote: SidebarGroupDragRailTests.Remote(document: Self.documentData(loose: loose)))
        services.sidebarDoc.store = document
        document.refresh()
        await RapidWorkspaceCreateTests.wait(within: .seconds(20)) { document.isActive }
        try #require(document.isActive, "fixture: the sidebar document did not load")
        let live = { services.sidebarDoc.docMachines.liveRefs() }
        document.show(live: live())
        let controller = try #require(windows.openWindow(workspaces: keys, frame: CGRect(x: 200, y: 200, width: 1100, height: 720)))
        defer { controller.teardown(); controller.window?.close() }
        windows.didActivate(controller)
        for _ in 0..<50 where controller.workspaceContent == nil { await LargeSessionWindowFixture.drainMain() }
        await LargeSessionWindowFixture.drainMain()
        document.show(live: live())
        let bridge = controller.sidebar
        bridge.sameTurn.syncNow(rows: true)
        await LargeSessionWindowFixture.drainMain()
        try #require(windows.active === controller, "fixture: the window is not the active one")
        try #require(services.sidebarDoc.isActive && bridge.model.docDrag != nil, "fixture: the window's rows are not on the sidebar document")
        try #require(Fixture.shown(bridge) == Fixture.stored.sorted(), "fixture: the group shows \(Fixture.shown(bridge))")
        try #require(document.projection(live: live())?.items.count == keys.count, "fixture: the document does not place every workspace")
        let commands = PinCommands(context: AppActionContext(services: services))

        for pinned in [true, false] {
            let press = pinned ? "Pin" : "Unpin"
            let (projections, onMain) = (Fixture.projections(), SidebarMirror.calls["project_main", default: 0])
            let changes = document.shownChanges
            try commands.setWorkspacePinned(Fixture.pinned, pinned: pinned, origin: .user)
            try #require(Fixture.marked(bridge) == (pinned ? [Fixture.pinned] : []), "fixture: the \(press) did not show in its turn")
            // The follower's step, woken by the press's version change (`SidebarDocMachines.follow`).
            let follower = Task { await document.showOffMain(live: live()) }
            await follower.value
            _ = await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { document.shownVersion == document.version }
            await LargeSessionWindowFixture.drainMain()
            try #require(document.shownVersion == document.version, "fixture: the \(press)'s projection never landed")
            let made = Fixture.projections() - projections
            let madeOnMain = SidebarMirror.calls["project_main", default: 0] - onMain
            let changed = document.shownChanges - changes
            #expect(made == 1, "the \(press) with \(keys.count) workspaces made \(made) projections, wanted 1")
            #expect(madeOnMain == 0, "the \(press) with \(keys.count) workspaces made \(madeOnMain) projections on the main thread")
            #expect(changed == 1, "the \(press) with \(keys.count) workspaces changed the shown document \(changed) times, wanted 1 (each one is a rows pass)")
            #expect(Fixture.marked(bridge) == (pinned ? [Fixture.pinned] : []), "after the \(press) the group marks \(Fixture.marked(bridge))")
        }
    }
}
