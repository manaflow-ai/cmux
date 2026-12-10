import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Pin Workspace on a member of a group shows late (reported 2026-12-09): after Pin Workspace in a member's menu, the
/// pin mark and the row's move to its place among the group's pinned members both show after the menu has closed, not
/// with it. The rule: what a press changes shows in the turn of the press, and the daemon's answer confirms it or takes
/// it back.
///
/// The pin does not wait for the daemon. The command (`PinCommands.setWorkspacePinned`) applies the pin to the sidebar
/// document's own mirror in the turn of the press (`SidebarDocStore.pin`). What the row waits for is the list: the
/// document is shown again on a later turn (its projection is made off the main actor), the window's rows pass runs a
/// turn after that, and the list draws a turn after the rows. A new workspace's placement already shows in its own
/// turn (`SidebarBridge.place`: the document shown again and the rows pass, both in that turn); Pin and Unpin do not.
///
/// The fix (`SidebarDocStore.setPinned`) shows the document again and runs the active window's rows pass for a
/// person's Pin or Unpin as soon as the document's projection is made, without waiting for the follower. The
/// projection is made off the main thread: on a long sidebar it is the slow call, and made in the press's turn it
/// stopped every frame (the button's own press look too) until the change drew.
///
/// The counts: the projections the press's turn made on the main thread (none is wanted); then, with no daemon answer
/// and no follower, how many of the group's members draw the pin mark (one is wanted) and where the pinned member
/// lists (where the document's own projection places it). The test shows the document again by hand between its two
/// halves, so the second half starts from a list that draws the pin.
@MainActor @Suite(.serialized) struct PinShowsInThePressTurnTests {
    static let session = "s-local"
    static let section = "sec_m_s-local"
    /// Key and name of each workspace, in the document's stored order.
    static let stored = ["alpha", "mike", "zulu"]
    /// The member the test pins: the group's last, so its pin moves it.
    static let pinned = "zulu"

    static func documentData() -> Data {
        let orders = ["a", "b", "c"]
        let items = stored.enumerated().map { index, key in
            #"{"id": "w_\#(key)", "section": "\#(section)", "parent": "g_pins", "order": "\#(orders[index])", "body": {"type": "workspace", "ref": {"session_id": "\#(session)", "workspace_id": "\#(key)"}}}"#
        }
        let group = #"{"id": "g_pins", "section": "\#(section)", "order": "a", "body": {"type": "group", "name": "Pins"}}"#
        return Data(#"{"revision": "1", "sections": [{"id": "\#(section)", "kind": {"type": "machine", "session_id": "\#(session)"}}], "items": [\#(([group] + items).joined(separator: ","))]}"#.utf8)
    }

    /// The members the window's one group lists, in order.
    static func shown(_ bridge: SidebarBridge) -> [String] {
        for case let .group(group) in bridge.model.sections.flatMap(\.nodes) { return group.workspaces.map(\.id.rawValue) }
        return []
    }

    /// The members of the window's one group that draw the pin mark.
    static func marked(_ bridge: SidebarBridge) -> [String] {
        for case let .group(group) in bridge.model.sections.flatMap(\.nodes) {
            return group.workspaces.filter(\.isPinnedInGroup).map(\.id.rawValue)
        }
        return []
    }

    /// The members of `projection`'s one group, in the order the document places them.
    static func placed(_ projection: SidebarDocProjection?) -> [String] {
        for case let .group(group) in projection?.machines[session] ?? [] { return group.members.map(\.workspaceID) }
        return []
    }

    @Test(.timeLimit(.minutes(5)))
    func pinAndUnpinOfAGroupMemberShowInTheTurnOfThePress() async throws {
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
        await LargeSessionWindowFixture.drainMain()
        document.show(live: live())
        let bridge = controller.sidebar
        bridge.sameTurn.syncNow(rows: true)
        await LargeSessionWindowFixture.drainMain()

        // The fixture: the active window's rows are on the document, the group lists its members in the stored order,
        // and none is pinned.
        try #require(windows.active === controller, "fixture: the window is not the active one")
        try #require(services.sidebarDoc.isActive && services.sidebarDoc.store === document && bridge.model.docDrag != nil,
                     "fixture: the window's rows are not on the sidebar document")
        try #require(Self.shown(bridge) == Self.stored, "fixture: the group shows \(Self.shown(bridge))")
        try #require(Self.marked(bridge).isEmpty, "fixture: \(Self.marked(bridge)) draw a pin mark before any pin")
        let item = try #require(services.sidebarDoc.item(workspace: Self.pinned), "fixture: the document places no item for the member")
        let commands = PinCommands(context: AppActionContext(services: services))

        // The press: the mirror takes the pin at once, and the press's turn makes no projection on the main thread
        // (a projection of a long sidebar is the slow call; on the main thread it stopped every frame until the
        // change drew). The change then shows as soon as the projection made off the main thread is in: this
        // fixture has no follower, so nothing else shows it.
        let mainBefore = SidebarMirror.calls["project_main", default: 0]
        try commands.setWorkspacePinned(Self.pinned, pinned: true, origin: .user)
        let mainInPress = SidebarMirror.calls["project_main", default: 0] - mainBefore
        // The path under test ran, and without the daemon: the confirmed records hold no pin (a pin is no record
        // write: the store's mirror holds it until the daemon's batch), and the projection of that mirror marks the
        // member pinned in its group and places it somewhere else than it stood.
        try #require(!document.records.isPinned(item: item), "fixture: the daemon answered the pin")
        let pinnedProjection = try #require(document.projection(live: live()), "fixture: the document gives no projection")
        let pinnedOrder = Self.placed(pinnedProjection)
        try #require(pinnedProjection.pinnedInGroup.contains(item),
                     "the path under test did not run: the store's mirror holds no pin for \(item), pinned in groups \(pinnedProjection.pinnedInGroup)")
        try #require(pinnedOrder != Self.stored && Set(pinnedOrder) == Set(Self.stored),
                     "fixture: the document's projection after the pin places \(pinnedOrder)")
        #expect(mainInPress == 0, "the Pin's turn made \(mainInPress) projections on the main thread")
        _ = await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { Self.marked(bridge) == [Self.pinned] && Self.shown(bridge) == pinnedOrder }
        #expect(Self.marked(bridge) == [Self.pinned],
                "after the Pin \(Self.marked(bridge).count) of the group's members draw the pin mark: \(Self.marked(bridge)), wanted \([Self.pinned])")
        #expect(Self.shown(bridge) == pinnedOrder,
                "after the Pin the group lists \(Self.shown(bridge)); the document places \(pinnedOrder)")

        // Between the halves the document is shown by hand, as the app's follower shows it: the second half starts
        // from a list that draws the pin, with or without the fix.
        document.show(live: live())
        bridge.sameTurn.syncNow(rows: true)
        await LargeSessionWindowFixture.drainMain()
        try #require(Self.marked(bridge) == [Self.pinned] && Self.shown(bridge) == pinnedOrder,
                     "fixture: shown by hand, the group lists \(Self.shown(bridge)) and marks \(Self.marked(bridge))")

        // Unpin, the same counts: no projection on the main thread in its turn, then no member draws the mark, and the
        // member lists where the document places it now.
        let mainBeforeUnpin = SidebarMirror.calls["project_main", default: 0]
        try commands.setWorkspacePinned(Self.pinned, pinned: false, origin: .user)
        let mainInUnpin = SidebarMirror.calls["project_main", default: 0] - mainBeforeUnpin
        let unpinnedProjection = try #require(document.projection(live: live()), "fixture: the document gives no projection")
        let unpinnedOrder = Self.placed(unpinnedProjection)
        try #require(!unpinnedProjection.pinnedInGroup.contains(item),
                     "the path under test did not run: the store's mirror still holds the pin for \(item)")
        try #require(Set(unpinnedOrder) == Set(Self.stored), "fixture: the document's projection after the unpin places \(unpinnedOrder)")
        #expect(mainInUnpin == 0, "the Unpin's turn made \(mainInUnpin) projections on the main thread")
        _ = await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { Self.marked(bridge).isEmpty && Self.shown(bridge) == unpinnedOrder }
        #expect(Self.marked(bridge).isEmpty,
                "after the Unpin \(Self.marked(bridge).count) of the group's members still draw the pin mark: \(Self.marked(bridge))")
        #expect(Self.shown(bridge) == unpinnedOrder,
                "after the Unpin the group lists \(Self.shown(bridge)); the document places \(unpinnedOrder)")
    }
}
