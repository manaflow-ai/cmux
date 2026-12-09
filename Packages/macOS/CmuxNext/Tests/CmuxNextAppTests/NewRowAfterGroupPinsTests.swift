@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextLayout
import CmuxNextSettings
@testable import CmuxNextSidebar
import Testing

/// New Workspace pressed from a member of a group that pins some of its members drew the new row right under the
/// group's header, above every pinned member. The sidebar document lists a group's pinned members first, so the
/// workspace's own row came right after them: the new row stood above the pinned rows, then crossed them. Pressed
/// several times, every new row stood above them at first.
///
/// The row of a create (`PendingWorkspaceRows`) draws from its first layout where the document will list the
/// workspace: no pinned member of its group is listed below it.
@MainActor @Suite struct NewRowAfterGroupPinsTests {
    static let session = "s-local", machine = "sec_m_s-local", group = "itm_gm"
    static let pins = ["ws-p1", "ws-p2", "ws-p3", "ws-p4"], plain = ["ws-a", "ws-b"]

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }
    static func itemID(_ id: String) -> String { "itm_" + id.dropFirst(3) }

    /// This Mac's list: the group `gm` of `pins` (pinned in it when `pinned`), then `plain`.
    static func projection(pinned: Bool) -> SidebarDocProjection {
        var items = [group: SidebarDocItem(id: group, section: machine, body: .group(name: "work", color: nil, icon: nil, collapsed: false))]
        var rows = [SidebarDocRow(key: group, kind: "group", section: machine, item: group)]
        for id in pins + plain {
            let item = itemID(id)
            items[item] = SidebarDocItem(id: item, section: machine, parent: group, body: .workspace(ref(id)), pinnedInGroup: pinned && pins.contains(id))
            rows.append(SidebarDocRow(key: item, kind: "item", section: machine, parent: group, depth: 1, item: item, ref: ref(id)))
        }
        let records = SidebarDocRecords(sections: [machine: SidebarDocSection(id: machine, kind: .machine(session: session))], items: items)
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    /// The window's rows as the app maps them: no row carries the document's pin (the list's model marks them).
    static func live() -> [SidebarRowSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .group(SidebarGroup(id: GroupID(group), name: "work", workspaces: (pins + plain).map { SidebarWorkspace(id: WorkspaceID($0), title: $0) })),
        ])]
    }

    /// A create's row for workspace `id`, made while the window showed `current`.
    static func create(_ id: String, _ placement: NewWorkspacePlacement, from current: String) -> PendingWorkspaceRows.Row {
        PendingWorkspaceRows.Row(id: id, window: "w", machine: .local, face: SidebarWorkspace(id: WorkspaceID(id), title: id), slot: nil,
                                 byDefault: NewWorkspaceDefaultSlot(placement: placement, current: current))
    }

    /// The group's rows, in order, at the first layout after the press.
    static func firstLayout(pinned: Bool, creating: [PendingWorkspaceRows.Row]) -> [String] {
        shown(pinned: pinned, creating: creating).sections.flatMap(\.nodes).flatMap { node -> [String] in
            if case let .group(listed) = node { listed.workspaces.map(\.id.rawValue) } else { [] }
        }
    }

    /// The list's model at the first layout after the press: the rows' writer shows the window's rows with the
    /// creates' rows, and the model holds the result.
    static func shown(pinned: Bool, creating: [PendingWorkspaceRows.Row]) -> SidebarModel {
        let store = SidebarDocStore(remote: nil)
        store.shown = projection(pinned: pinned)
        let placed = Set(pins + plain)
        let model = SidebarModel()
        model.docDrag = SidebarDocDrag(document: store, item: { key in
            // Only the workspaces the document places: a new one has no item until the daemon has made it.
            if case let .workspace(id) = key, placed.contains(id.rawValue) { return itemID(id.rawValue) }
            return nil
        }, section: { id in id == .machine(.local) ? machine : nil }, begin: { _ in [:] }, drop: { _, _ in })
        let rows = SidebarRows(model: model, document: { store })
        rows.show(live(), shownAt: store.shownChanges, creating: (creating, nil))
        return model
    }

    /// The pinned members listed below the first of `new`: 0 where the document lists a new workspace.
    static func pinnedBelow(_ new: [String], in order: [String]) -> Int {
        guard let first = order.firstIndex(where: new.contains) else { return -1 }
        return order[first...].filter(pins.contains).count
    }

    @Test func aNewRowUnderTopStandsAfterItsGroupsPinnedMembersAtItsFirstLayout() throws {
        let documentPins = Self.projection(pinned: true).pinnedInGroup, wanted = Set(Self.pins.map(Self.itemID))
        let pinsAreInTheDocument = documentPins == wanted
        try #require(pinsAreInTheDocument, "fixture: the document pins \(documentPins.sorted())")
        let order = Self.firstLayout(pinned: true, creating: [Self.create("ws-new", .top, from: "ws-a")])
        #expect(Self.pinnedBelow(["ws-new"], in: order) == 0, "pinned members listed below the new row: \(order)")
        #expect(order == Self.pins + ["ws-new"] + Self.plain, "the group lists \(order)")
    }

    /// New Workspace pressed three times, each from the one made before: every new row stands after the pinned
    /// members, the newest first.
    @Test func everyNewRowOfABurstStandsAfterThePinnedMembers() {
        let burst = [Self.create("ws-n1", .top, from: "ws-a"), Self.create("ws-n2", .top, from: "ws-n1"), Self.create("ws-n3", .top, from: "ws-n2")]
        let order = Self.firstLayout(pinned: true, creating: burst)
        #expect(Self.pinnedBelow(burst.map(\.id), in: order) == 0, "pinned members listed below a new row: \(order)")
        #expect(order == Self.pins + ["ws-n3", "ws-n2", "ws-n1"] + Self.plain, "the group lists \(order)")
    }

    /// A close picks the workspace its window shows next from the list's rows (the rows as drawn, then the model's:
    /// `InstantClose`, `WindowManager.repairSelections`), and those hold each create's row where it draws. Drawn above
    /// the pinned members, the last new row of a burst handed the selection to the group's first pinned member when it
    /// closed: a workspace that was never next to it, and the one the next close press then named. Closed newest
    /// first, each new row hands off to the next one, and the last to the group's first unpinned member.
    @Test func closingABurstNewestFirstNeverSelectsAPinnedMember() {
        let burst = [Self.create("ws-n1", .top, from: "ws-a"), Self.create("ws-n2", .top, from: "ws-n1"), Self.create("ws-n3", .top, from: "ws-n2")]
        let model = Self.shown(pinned: true, creating: burst), rule = WindowCloseSelection()
        var rows = model.allWorkspaces.map(\.id.rawValue), picks: [String] = []
        for closed in ["ws-n3", "ws-n2", "ws-n1"] {
            let left = rows.filter { $0 != closed }
            // The app's two orders. No list is mounted here, so none is drawn and the model's rows decide.
            let pick = WindowRegistry.repairedSelection(current: closed, previous: rows, members: left,
                                                        orders: [model.drawnWorkspaceOrder().map(\.rawValue), rows], rule: rule)
            picks.append(pick ?? "none")
            rows = left
        }
        let pinnedPicks = picks.filter { Self.pins.contains($0) }
        #expect(pinnedPicks.isEmpty, "a close selected a pinned member: \(picks)")
        #expect(picks == ["ws-n2", "ws-n1", "ws-a"], "the closes selected \(picks)")
    }

    /// Made from a pinned member under After Current: right below that member is among the pinned members, where the
    /// document lists no unpinned row.
    @Test func aNewRowMadeFromAPinnedMemberStandsAfterThePinnedMembers() {
        let order = Self.firstLayout(pinned: true, creating: [Self.create("ws-new", .afterCurrent, from: "ws-p2")])
        #expect(Self.pinnedBelow(["ws-new"], in: order) == 0, "pinned members listed below the new row: \(order)")
        #expect(order == Self.pins + ["ws-new"] + Self.plain, "the group lists \(order)")
    }

    /// The places that were right stay: the group's top with no pinned member, right below an unpinned member, the
    /// group's end.
    @Test func aPlaceBelowThePinnedMembersIsKept() {
        let top = Self.firstLayout(pinned: false, creating: [Self.create("ws-new", .top, from: "ws-a")])
        #expect(top == ["ws-new"] + Self.pins + Self.plain, "no member pinned, under Top: \(top)")
        let after = Self.firstLayout(pinned: true, creating: [Self.create("ws-new", .afterCurrent, from: "ws-a")])
        #expect(after == Self.pins + ["ws-a", "ws-new", "ws-b"], "right below an unpinned member: \(after)")
        let bottom = Self.firstLayout(pinned: true, creating: [Self.create("ws-new", .bottom, from: "ws-a")])
        #expect(bottom == Self.pins + Self.plain + ["ws-new"], "under Bottom: \(bottom)")
    }
}
