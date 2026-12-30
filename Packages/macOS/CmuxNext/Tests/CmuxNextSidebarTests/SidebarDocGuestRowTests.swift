@testable import CmuxNextSidebar
import Testing

/// `cmux ssh tinybox` from this Mac's `ws-1`: the document lists tinybox's `ws-9` in this Mac's list, where Cmd-N would
/// put a new workspace, so its row draws there and not in tinybox's own rows.
@MainActor @Suite struct SidebarDocGuestRowTests {
    static let local = "s-local", box = "s-box"
    static let boxMachine = MachineID("ssh:tinybox")
    static let remote = SidebarDocWorkspaceRef(sessionID: box, workspaceID: "ws-9")

    /// This Mac's `ws-1` and `ws-2`, with tinybox's `ws-9` at `index` of that list (nil: in tinybox's own).
    static func projection(remoteAt index: Int?) -> SidebarDocProjection {
        var projection = SidebarDocProjection(wire: SidebarDocWire.Projection(
            sections: [], machines: [:], items: [], machineSections: [:], machineOrder: [], unplaced: [],
            bandGroups: [], hostGroups: [], archived: [], groupSorts: [:], pinnedInGroup: []), revision: 1)
        let own = ["ws-1", "ws-2"].map { SidebarDocWorkspaceRef(sessionID: local, workspaceID: $0) }
        projection.machineSections = [local: "sec_m_s-local", box: "sec_m_s-box"]
        for ref in own + [remote] { projection.items[ref] = item(ref.workspaceID) }
        var list = own.map { SidebarDocProjection.Node.workspace($0, item: item($0.workspaceID)) }
        let guest = SidebarDocProjection.Node.workspace(remote, item: item("ws-9"))
        if let index { list.insert(guest, at: index) }
        projection.machines = [local: list, box: index == nil ? [guest] : []]
        return projection
    }

    static func item(_ workspace: String) -> String { "itm_" + workspace }

    static func row(_ id: String, on machine: MachineID) -> SidebarNode {
        var row = SidebarWorkspace(id: WorkspaceID(id), title: id)
        row.machineID = machine
        return .workspace(row)
    }

    /// The bridge's mapping: each machine's rows in its own section.
    static func raw() -> [SidebarSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)),
                        nodes: [row("ws-1", on: .local), row("ws-2", on: .local)]),
         SidebarSection(kind: .machine(SidebarMachine(id: boxMachine, name: "tinybox", kind: .ssh)), nodes: [row("ws-9", on: boxMachine)])]
    }

    /// `confirmed`: the daemon answered the remote row's adopt and move; until then only its ref names it.
    static func drag(_ store: SidebarDocStore? = nil, confirmed: Bool = true) -> SidebarDocDrag {
        SidebarDocDrag(document: store, item: { key in
            guard case let .workspace(id) = key, confirmed || id.rawValue != "ws-9" else { return nil }
            return item(id.rawValue)
        }, section: { $0 == .machine(.local) ? "sec_m_s-local" : $0 == .machine(boxMachine) ? "sec_m_s-box" : nil },
        begin: { _ in [:] }, drop: { _, _ in },
        adoptRef: { $0.rawValue == "ws-9" ? ["session_id": box, "workspace_id": "ws-9", "workspace_key": "ws-9"] : nil })
    }

    static func rows(_ sections: [SidebarSection], _ machine: MachineID) -> [String] {
        sections.first { $0.id == .machine(machine) }?.nodes.compactMap { if case let .workspace(row) = $0 { row.id.rawValue } else { nil } } ?? []
    }

    @Test func aRemoteWorkspaceDrawsWhereThisMacsListHoldsIt() {
        let projection = Self.projection(remoteAt: 1), drag = Self.drag()
        let once = projection.arrange(Self.raw(), drag: drag)
        #expect(Self.rows(once, .local) == ["ws-1", "ws-9", "ws-2"])
        #expect(Self.rows(once, Self.boxMachine).isEmpty)
        #expect(projection.arrange(once, drag: drag) == once)
        let grouped = projection.arrange(Self.raw(), drag: drag, mixesMachines: false)
        #expect(Self.rows(grouped, .local) == ["ws-1", "ws-2"])
        #expect(Self.rows(grouped, Self.boxMachine) == ["ws-9"])
        // The document no longer lists it here: it goes home.
        let home = Self.projection(remoteAt: nil).arrange(once, drag: drag)
        #expect(Self.rows(home, .local) == ["ws-1", "ws-2"])
        #expect(Self.rows(home, Self.boxMachine) == ["ws-9"])
    }

    /// Its move changes no row of either machine, and the rows' pass (`SidebarRows.show(unlessShown:)`) skips a set while
    /// the arrangement is current: the row of `cmux ssh` stayed last until some other workspace changed. It draws in its
    /// place before the daemon confirms the move, since the confirmation redraws nothing.
    @Test func itsMoveMakesTheArrangementStaleAndDrawsBeforeTheDaemonConfirmsIt() {
        let store = SidebarDocStore(remote: nil), model = SidebarModel()
        model.groupsByComputer = false
        model.docDrag = Self.drag(store, confirmed: false)
        store.shown = Self.projection(remoteAt: nil)
        model.setSections(Self.raw())
        #expect(model.arrangementIsCurrent)
        for (index, order) in [(2, ["ws-1", "ws-2", "ws-9"]), (1, ["ws-1", "ws-9", "ws-2"]), (0, ["ws-9", "ws-1", "ws-2"])] {
            store.shown = Self.projection(remoteAt: index)
            #expect(!model.arrangementIsCurrent, "the list still draws the remote row where it was")
            model.setSections(Self.raw())
            #expect(model.arrangementIsCurrent)
            #expect(Self.rows(model.sections, .local) == order)
        }
    }
}
