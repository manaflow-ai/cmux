import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The rows change under a held row drag while the pointer does not move (a workspace closes or opens, the rows are
/// put in another order from elsewhere), and then the button comes up: the row lands where the list showed its gap.
///
/// The list is `SidebarRowEdgeReorderDocDragTests`' (loose `w1`, `w2`, `w3` and group `g` of `m1`, `m2`, on the
/// document's drag) in a root that holds the list's top where it is. Its drop only records the move it was sent,
/// so each test makes that move on the model's rows itself (`rows(of:after:moving:)`) and compares the order with
/// the one the held drag showed.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRowDragRebaseTests {
    typealias D = SidebarRowEdgeReorderDocDragTests

    /// A root whose subview keeps its top edge when its height changes, as a scroll view's clip keeps its document's.
    /// The list is as tall as its rows: in a plain root a row more or less moves its top, and the rows with it, under
    /// a pointer that is still in the window.
    private final class TopHeldRoot: NSView {
        override var isFlipped: Bool { true }
    }

    /// `SidebarRowEdgeReorderDocDragTests.list` with the loose rows `loose` over group `g`, in a `TopHeldRoot`.
    static func list(_ drops: D.Drops, loose: [String] = ["w1", "w2", "w3"]) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let ws = { (id: String) in SidebarWorkspace(id: WorkspaceID(id), title: id) }
        let g = SidebarGroup(id: GroupID("g"), name: "Group", color: .purple, workspaces: [ws("m1"), ws("m2")])
        var nodes: [SidebarNode] = loose.map { SidebarNode.workspace(ws($0)) }
        nodes.append(.group(g))
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: WorkspaceID("w1"))
        let section = D.section
        model.docDrag = SidebarDocDrag(item: { key in
            switch key {
            case let .workspace(id): "w_\(id.rawValue)"
            case let .group(group): "g_\(group.rawValue)"
            default: nil
            }
        }, section: { _ in section }, begin: { _ in [:] }, drop: { [drops] _, target in drops.targets.append(target) })
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = TopHeldRoot(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        return (list, window)
    }

    /// The workspace rows the list shows, top to bottom: a held drag's row in the slot its gap is open at.
    static func shown(_ list: SidebarListView) -> [String] {
        list.displayed.rows.compactMap { row -> String? in
            guard case let .workspace(id) = row.key else { return nil }
            return id.rawValue
        }
    }

    /// Whether `node` is loose workspace `id`'s row.
    static func isRow(_ node: SidebarNode, _ id: String) -> Bool {
        guard case let .workspace(workspace) = node else { return false }
        return workspace.id == WorkspaceID(id)
    }

    /// Sets the machine list's rows as `edit` leaves them and shows the set as the sidebar's observer of a
    /// structural change does (`SidebarListView.showModelChange`), as a change the user asked for: under a held drag
    /// the list reloads at once. One that nobody here asked for waits under the drag until the release
    /// (`SidebarHeldDragChangeTests`), which reads the drop again as this reload does.
    static func change(_ list: SidebarListView, _ edit: (inout [SidebarNode]) -> Void) {
        var sections = list.model.sections
        edit(&sections[0].nodes)
        list.model.sections = sections
        list.model.noteUserIntent()
        list.showModelChange(animates: false)
    }

    /// Lifts `w1` and holds it with its bottom 1 pt below `w2`'s middle: the gap opens after `w2`.
    static func holdW1AfterW2(_ list: SidebarListView) throws {
        let w2 = try D.row(list, "w2")
        try D.drag(list, "w1") { card in w2.y + w2.height / 2 + 1 - card.maxY }
        try #require(list.drag?.docTarget == SidebarDocTarget(section: D.section, after: "w_w2"),
                     "the held drag is not over the slot after w2: \(String(describing: list.drag?.docTarget))")
    }

    /// The workspace rows in the order the list shows them at rest once the document has made `target`'s move of
    /// workspace `id`: every loose row and group member, top to bottom. No target moves nothing (a release that keeps
    /// the row's place sends none), and neither does a target beside an item the rows do not hold (the document
    /// refuses that move).
    static func rows(of list: SidebarListView, after target: SidebarDocTarget?, moving id: String) -> [String] {
        struct Entry {
            var key: String
            var members: [String]?
        }
        var entries: [Entry] = []
        for node in list.model.sections[0].nodes {
            switch node {
            case let .workspace(workspace):
                entries.append(Entry(key: "w_\(workspace.id.rawValue)", members: nil))
            case let .group(group):
                entries.append(Entry(key: "g_\(group.id.rawValue)", members: group.workspaces.map { "w_\($0.id.rawValue)" }))
            case .item:
                break
            }
        }
        func flat(_ entries: [Entry]) -> [String] {
            entries.flatMap { $0.members ?? [$0.key] }.map { String($0.dropFirst(2)) }
        }
        guard let target else { return flat(entries) }
        let moved = "w_\(id)"
        var left = entries.filter { $0.key != moved }
        for index in left.indices { left[index].members?.removeAll { $0 == moved } }
        // Where the move puts the row among `siblings`; nil when it names one they do not hold.
        func place(among siblings: [String]) -> Int? {
            if let before = target.before { return siblings.firstIndex(of: before) }
            if let after = target.after { return siblings.firstIndex(of: after).map { $0 + 1 } }
            return min(max(0, target.index ?? siblings.count), siblings.count)
        }
        if let parent = target.parent {
            guard let group = left.firstIndex(where: { $0.key == parent }), var members = left[group].members,
                  let at = place(among: members) else { return flat(entries) }
            members.insert(moved, at: at)
            left[group].members = members
        } else {
            guard let at = place(among: left.map(\.key)) else { return flat(entries) }
            left.insert(Entry(key: moved, members: nil), at: at)
        }
        return flat(left)
    }

    /// The row the drop is beside closes: the release lands the dragged row in the gap the list shows, beside rows
    /// it still holds. The release sent the drop beside the closed row, which the document refuses: the row went back.
    @Test func aDropBesideARowThatClosedLandsInTheGapShown() throws {
        let drops = D.Drops()
        // A loose row under the gap, so that no group is beside it once `w2` is gone.
        let (list, window) = Self.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        try Self.holdW1AfterW2(list)

        Self.change(list) { $0.removeAll { Self.isRow($0, "w2") } }

        try #require(list.drag != nil, "the close of another row ended the drag")
        let look = Self.shown(list)
        D.drop(list)
        #expect(drops.targets.count <= 1, "the drop sent \(drops.targets)")
        #expect(drops.targets.allSatisfy { $0.before != "w_w2" && $0.after != "w_w2" },
                "the drop is beside the row that closed: \(drops.targets)")
        #expect(Self.rows(of: list, after: drops.targets.first, moving: "w1") == look,
                "the drop \(drops.targets) does not land the row where the list showed it: \(look)")
        #expect(list.drag == nil, "the release did not end the drag")
    }

    /// A workspace opens above the open gap: the release lands the dragged row in the gap the list shows. The gap is
    /// drawn at a place counted among the rows and the drop names the row it is beside, so the new row parted them:
    /// the gap showed the dragged row over `w2` and the drop put it under `w2`.
    @Test func aRowThatOpensAboveTheGapLeavesTheDropInTheGapShown() throws {
        let drops = D.Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        try Self.holdW1AfterW2(list)

        Self.change(list) { $0.insert(.workspace(SidebarWorkspace(id: WorkspaceID("n"), title: "n")), at: 0) }

        try #require(list.drag != nil, "a row that opened ended the drag")
        let look = Self.shown(list)
        D.drop(list)
        #expect(drops.targets.count <= 1, "the drop sent \(drops.targets)")
        #expect(Self.rows(of: list, after: drops.targets.first, moving: "w1") == look,
                "the drop \(drops.targets) does not land the row where the list showed it: \(look)")
        #expect(list.drag == nil, "the release did not end the drag")
    }

    /// The rows change away from a row held under a group's last member: the drop it holds stays the one it was (in
    /// the group or after it: one gap means both, and only the held drop tells them apart), and the release sends it.
    @Test func aChangeElsewhereKeepsTheDropHeldAtAGroupsEnd() throws {
        let drops = D.Drops()
        let (list, window) = Self.list(drops)
        defer { window.close() }
        let m2 = try D.row(list, "m2")
        try D.drag(list, "w3") { card in m2.y + m2.height / 2 + 1 - card.maxY }
        let held = try #require(list.drag?.docTarget, "the row held under the group's last member has no drop")

        // The two rows at the top trade places: no row the card is near moves.
        Self.change(list) { $0.swapAt(0, 1) }

        try #require(list.drag != nil, "a change of other rows ended the drag")
        #expect(list.drag?.docTarget == held, "the held drop changed: \(String(describing: list.drag?.docTarget))")
        let look = Self.shown(list)
        D.drop(list)
        #expect(drops.targets == [held], "the drop sent \(drops.targets)")
        #expect(Self.rows(of: list, after: drops.targets.first, moving: "w3") == look,
                "the drop \(drops.targets) does not land the row where the list showed it: \(look)")
    }
}
