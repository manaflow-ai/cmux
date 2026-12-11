@testable import CmuxNextApp
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextSidebar
import CmuxNextWindowRules
import Foundation
import Testing

/// Lawrence 2026-12-07: "sometimes i do cmd shift u and it focuses a workspace that i think is indeed unread, but
/// doesnt look unread ... like in workspace does not have the blue dot". Jump to Latest Unread (Shift-Command-U) and
/// the sidebar's blue dot read one state: the workspace the key lands on shows the dot where the sidebar draws it (a
/// list row, or a pinned row or tile in the top band), and every workspace that shows a dot is one the key can land
/// on, a tab marked unread with Option-Command-U and an agent's request included.
///
/// Before: a pinned workspace's band item was mapped with no unread state (`SidebarMapping.tileInfos`,
/// `showsUnread: false` since the first pinned tiles, 70c3de73d1e2), so the key landed on a pinned workspace with no
/// dot (every unread notification on Lawrence's Mac sat in his three pinned workspaces); and the key read only
/// notifications, so a tab marked unread or an agent's request showed a dot the key said was not there.
@MainActor
struct JumpToUnreadLandsOnADotTests {
    /// The sidebar workspaces: the pinned ones draw as band items, the rest as list rows.
    enum Fixture: String, CaseIterable {
        case pinnedNotified, listedNotified, pinnedTabMarked, listedTabMarked, agentAsks, workspaceMarked, read

        var pinned: Bool { [.pinnedNotified, .pinnedTabMarked].contains(self) }
        /// When its tab's notification was posted: the pinned one is the latest.
        var notifiedAt: UInt64? { self == .pinnedNotified ? 3_000 : self == .listedNotified ? 1_000 : nil }
    }

    static func store() throws -> DaemonStore {
        let store = DaemonStore()
        let workspaces = Fixture.allCases.enumerated().map { index, fixture in
            let id = UInt64(index + 1)
            let notification = fixture.notifiedAt.map {
                TabNotification(notification: .init(rawValue: id), unread: true, createdAtMs: $0)
            }
            let tabs = [TabSnapshot(surface: SurfaceID(rawValue: id * 10), title: "~"),
                        TabSnapshot(surface: SurfaceID(rawValue: id * 10 + 1), title: "agent", notification: notification)]
            let pane = PaneSnapshot(id: PaneID(rawValue: id), focusedAt: id, tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: fixture.rawValue), name: fixture.rawValue,
                                     screens: [screen], markedUnread: fixture == .workspaceMarked)
        }
        store.apply(snapshot: DaemonTree(workspaces: workspaces))
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"jump-dot","generation":"g1","capabilities":["state-resources-v1","tab-mark-unread-v1","tab-attention-v1","tab-attention-request-id-v1"]}"#.utf8))
        store.noteHandshake(identity)
        for fixture in [Fixture.pinnedTabMarked, .listedTabMarked, .agentAsks] {
            let tab = try #require(workspace(fixture, in: store).screens.first?.panes.first?.tabs.last)
            let attention = fixture == .agentAsks ? TabAttention(reason: "Approve the deploy", atMs: 2_000, requestID: String(repeating: "a", count: 32)) : nil
            tab.applyState(SessionStateMirror.TabRecord(markedUnread: fixture != .agentAsks, attention: attention), progress: nil)
        }
        return store
    }

    static func workspace(_ fixture: Fixture, in store: DaemonStore) throws -> WorkspaceModel {
        try #require(store.workspaces.first { $0.name == fixture.rawValue })
    }

    /// Whether the sidebar draws the blue dot for `fixture`: on its band item when pinned, else on its list row.
    static func drawsDot(_ fixture: Fixture, in store: DaemonStore) throws -> Bool {
        let workspace = try workspace(fixture, in: store)
        if fixture.pinned { return SidebarWorkspaceItems.workspaceInfo(workspace, machine: .local).unreadDot }
        return SidebarMapping.shared.row(workspace, machine: .local).unread.isUnread
    }

    @Test func theKeyLandsOnTheLatestUnreadAndItsPinnedRowShowsTheDot() throws {
        let store = try Self.store()
        let places = store.unreadDotPlaces()
        let plan = try #require(WindowRules().unreadPlan(.jumpToUnread, createdAt: places.map(\.createdAtMs)))
        let index = try #require(plan.open, "Shift-Command-U found nothing unread")
        let landed = try #require(Fixture(rawValue: places[index].workspace.name))
        #expect(landed == .pinnedNotified, "Shift-Command-U landed on \(landed), not the latest notification's pinned workspace")
        #expect(try Self.drawsDot(landed, in: store), "Shift-Command-U landed on \(landed), whose sidebar item draws no blue dot")
    }

    /// An agent that asks after every notification is the latest unread: the key goes to its request first.
    @Test func anAgentsNewerRequestIsTheLatestUnread() throws {
        let store = try Self.store()
        let tab = try #require(Self.workspace(.agentAsks, in: store).screens.first?.panes.first?.tabs.last)
        tab.applyState(SessionStateMirror.TabRecord(attention: TabAttention(reason: "Approve the deploy", atMs: 9_000,
                                                                           requestID: String(repeating: "b", count: 32))), progress: nil)
        let places = store.unreadDotPlaces()
        let plan = try #require(WindowRules().unreadPlan(.jumpToUnread, createdAt: places.map(\.createdAtMs)))
        let index = try #require(plan.open, "Shift-Command-U found nothing unread")
        #expect(places[index].workspace.name == Fixture.agentAsks.rawValue,
                "Shift-Command-U landed on \(places[index].workspace.name), not the agent that asked last")
    }

    @Test func everyDotIsAPlaceTheKeyCanLandAndNoOther() throws {
        let store = try Self.store()
        let reachable = Set(store.unreadDotPlaces().compactMap { Fixture(rawValue: $0.workspace.name) })
        let dotted = Set(try Fixture.allCases.filter { try Self.drawsDot($0, in: store) })
        #expect(dotted == Set(Fixture.allCases).subtracting([.read]), "the sidebar draws dots on \(dotted.map(\.rawValue).sorted())")
        #expect(reachable == dotted, "Shift-Command-U reaches \(reachable.map(\.rawValue).sorted()); the sidebar dots \(dotted.map(\.rawValue).sorted())")
    }
}
