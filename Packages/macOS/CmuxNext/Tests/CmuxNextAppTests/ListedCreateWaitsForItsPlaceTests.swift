@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextSettings
@testable import CmuxNextSidebar
import Testing

/// A burst of New Workspace under Top, from a member of a group: the daemon lists a new workspace before the document
/// change that places it in the group reaches the app (the two come on different streams). The window listed it where a
/// workspace the document does not place yet lists (first in the machine section, above every group), and every
/// stand-in of a later create, placed at the top of the row before it, drew there too: a pile of new rows above the
/// group's header, which then moved into the group as one block when the place came. The listed workspace now waits,
/// with its stand-in drawn where it will rest, until the shown document places it (bounded: one the document never
/// places lists its own row after `ListedCreatePlaceWaits.limit`).
@MainActor @Suite(.serialized)
struct ListedCreateWaitsForItsPlaceTests {
    static let session = "s-local"
    static let machineSection = "sec_m_s-local"

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }
    static func ws(_ id: String) -> CmuxNextSidebar.SidebarWorkspace { CmuxNextSidebar.SidebarWorkspace(id: WorkspaceID(id), title: id) }

    /// The document as shown: group `gm` holding `members`, then loose `ws-loose`.
    static func projection(members: [String]) -> SidebarDocProjection {
        var items: [String: SidebarDocItem] = [
            "itm_gm": SidebarDocItem(id: "itm_gm", section: machineSection, body: .group(name: "G", color: nil, icon: nil, collapsed: false)),
            "itm_loose": SidebarDocItem(id: "itm_loose", section: machineSection, body: .workspace(ref("ws-loose"))),
        ]
        var rows = [SidebarDocRow(key: "itm_gm", kind: "group", section: machineSection, item: "itm_gm")]
        for member in members {
            items["itm_" + member] = SidebarDocItem(id: "itm_" + member, section: machineSection, parent: "itm_gm", body: .workspace(ref(member)))
            rows.append(SidebarDocRow(key: "itm_" + member, kind: "item", section: machineSection, parent: "itm_gm", depth: 1, item: "itm_" + member, ref: ref(member)))
        }
        rows.append(SidebarDocRow(key: "itm_loose", kind: "item", section: machineSection, item: "itm_loose", ref: ref("ws-loose")))
        let records = SidebarDocRecords(sections: [machineSection: SidebarDocSection(id: machineSection, kind: .machine(session: session))], items: items)
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    /// This Mac's daemon listing `ids` (each its own key and public id).
    static func machines(_ ids: [String]) -> MachineRegistry {
        let daemon = DaemonService()
        daemon.store.apply(snapshot: DaemonTree(registryID: session, workspaces: ids.enumerated().map { index, id in
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(index + 1)), key: WorkspaceKey(rawValue: id), resourceID: ResourceID(rawValue: id), name: id)
        }))
        return MachineRegistry(local: daemon)
    }

    static func document(_ shown: SidebarDocProjection) -> SidebarDocument {
        let store = SidebarDocStore(remote: nil)
        store.shown = shown
        let document = SidebarDocument(stores: { [] }, machine: { _ in nil })
        document.store = store
        return document
    }

    /// The window's rows as listed: the new workspace where an unplaced one lists (first in the machine section).
    static func listed(newFirst: Bool) -> [SidebarRowSection] {
        let group = SidebarGroup(id: GroupID("itm_gm"), name: "G", workspaces: [ws("ws-member")])
        let nodes: [SidebarNode] = (newFirst ? [.workspace(ws("ws-new"))] : []) + [.group(group), .workspace(ws("ws-loose"))]
        return [SidebarRowSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes)]
    }

    /// Where `id` draws: `group/<id>` for a member, else `<index>` among the machine section's top-level nodes.
    static func place(of id: String, in sections: [SidebarRowSection]) -> String? {
        for (index, node) in (sections.first?.nodes ?? []).enumerated() {
            switch node {
            case let .workspace(workspace) where workspace.id.rawValue == id: return "\(index)"
            case let .group(group) where group.workspaces.contains(where: { $0.id.rawValue == id }): return "group/\(id)"
            default: continue
            }
        }
        return nil
    }

    static func rows(current: String) -> PendingWorkspaceRows {
        let rows = PendingWorkspaceRows()
        rows.add(creating: "ws-new", window: "w1", machine: .local, name: "ws-new", opensPage: true, slot: nil,
                 byDefault: NewWorkspaceDefaultSlot(placement: .top, current: current, currentMachine: "local"))
        return rows
    }

    /// What the window draws: the rows as listed through `listing`, with the stand-ins it leaves out at their slots.
    static func drawn(_ rows: PendingWorkspaceRows, machines: MachineRegistry, doc: SidebarDocument) -> [SidebarRowSection] {
        let shown = rows.listing(listed(newFirst: true), in: "w1", machines: machines, doc: doc)
        return PendingWorkspaceRow.adding(rows.rows(in: "w1"), to: shown, home: nil, catchingUp: false)
    }

    @Test func aCreateListedBeforeItsPlaceUnderTopFromAGroupMemberIsNotDrawnAtTheSectionsTop() throws {
        let machines = Self.machines(["ws-member", "ws-loose", "ws-new"])
        let doc = Self.document(Self.projection(members: ["ws-member"])) // the place of ws-new not here yet
        try #require(doc.isActive && doc.store?.version == doc.store?.shownVersion, "fixture: a shown document, not behind")
        let rows = Self.rows(current: "ws-member")
        let drawn = Self.drawn(rows, machines: machines, doc: doc)
        #expect(Self.place(of: "ws-new", in: drawn) == "group/ws-new",
                "the new row draws at \(Self.place(of: "ws-new", in: drawn) ?? "nowhere"), above the group's header, until its place comes")
    }

    @Test func aStandInPlacedAtTheTopOfTheCreateBeforeItDrawsInTheGroupToo() {
        // The next press of the burst: its current row is the listed create still waiting for its place.
        let machines = Self.machines(["ws-member", "ws-loose", "ws-new"])
        let doc = Self.document(Self.projection(members: ["ws-member"]))
        let rows = Self.rows(current: "ws-member")
        rows.add(creating: "ws-next", window: "w1", machine: .local, name: "ws-next", opensPage: true, slot: nil,
                 byDefault: NewWorkspaceDefaultSlot(placement: .top, current: "ws-new", currentMachine: "local"))
        let drawn = Self.drawn(rows, machines: machines, doc: doc)
        #expect(Self.place(of: "ws-next", in: drawn) == "group/ws-next", "the next stand-in followed the new row to \(Self.place(of: "ws-next", in: drawn) ?? "nowhere")")
    }

    @Test func onceTheDocumentPlacesItTheWorkspaceListsItsOwnRow() {
        let machines = Self.machines(["ws-member", "ws-loose", "ws-new"])
        let doc = Self.document(Self.projection(members: ["ws-new", "ws-member"]))
        let rows = Self.rows(current: "ws-member")
        let shown = rows.listing(Self.listed(newFirst: false), in: "w1", machines: machines, doc: doc)
        #expect(Self.place(of: "ws-new", in: shown) == nil, "fixture: the window's own rows do not list ws-new in this check")
        // Placed: nothing is left out of a list that holds it.
        let placed = [SidebarRowSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .group(SidebarGroup(id: GroupID("itm_gm"), name: "G", workspaces: [Self.ws("ws-new"), Self.ws("ws-member")])), .workspace(Self.ws("ws-loose")),
        ])]
        #expect(Self.place(of: "ws-new", in: rows.listing(placed, in: "w1", machines: machines, doc: doc)) == "group/ws-new")
    }

    @Test func aCreateTheDocumentNeverPlacesListsItsOwnRowAfterTheLimit() {
        let machines = Self.machines(["ws-member", "ws-loose", "ws-new"])
        let doc = Self.document(Self.projection(members: ["ws-member"]))
        let rows = Self.rows(current: "ws-member")
        var now = ContinuousClock.now
        rows.placeWaits.now = { now }
        #expect(Self.place(of: "ws-new", in: rows.listing(Self.listed(newFirst: true), in: "w1", machines: machines, doc: doc)) == nil)
        now = now + ListedCreatePlaceWaits.limit + .milliseconds(1)
        #expect(Self.place(of: "ws-new", in: rows.listing(Self.listed(newFirst: true), in: "w1", machines: machines, doc: doc)) == "0",
                "a create the document never places stayed hidden")
    }

    @Test func noDocumentShownKeepsTheListedRow() {
        let machines = Self.machines(["ws-member", "ws-loose", "ws-new"])
        let doc = SidebarDocument(stores: { [] }, machine: { _ in nil })
        let rows = Self.rows(current: "ws-member")
        #expect(Self.place(of: "ws-new", in: rows.listing(Self.listed(newFirst: true), in: "w1", machines: machines, doc: doc)) == "0")
    }
}
