import AppKit
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// What a group's lift lays out. user, 2026-12-08: "an open wrokpascse group (Espeically a large one) takes
/// considerably logner fo rintial darg movement". The lift laid every row of the list out again for the drag's base
/// (the list without the group): 2,349 rows to lift a group of 5 from a list of 2,356. The list already shows those
/// rows, so the base is the shown layout with the group's rows taken out (`SidebarLayout.lifting`): a lift lays out
/// no row, in a list of 5,000 workspaces as in one of 200, and its base is still the layout a full layout makes. A
/// doubt (here: a model change that waits for the pointer to leave the list) lays the list out, as before.
/// Counts of rows laid out (`layout_rows`), not times. Prints `GROUP-LIFT-BASE` lines.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(5))) struct SidebarGroupLiftBaseTests {
    typealias Lists = SidebarGroupDragLiftCostTests

    /// A list of `sections` hosted as the app hosts it, the document of a scroll view 600 pt tall (as
    /// `SidebarGroupDragLiftCostTests.list` is, and for its reason: a list straight in a plain view makes a view for
    /// every row), on the document as the app's own sidebar is.
    static func list(_ sections: [SidebarSection]) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections, activeWorkspaceID: nil)
        model.docDrag = Lists.doc()
        let list = SidebarListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 240, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 600))
        scroll.drawsBackground = false
        window.contentView = scroll
        scroll.tile()
        list.frame = NSRect(origin: .zero, size: scroll.contentSize)
        scroll.documentView = list
        window.orderFrontRegardless()
        list.pointerIsOverList = { _ in false }
        list.reload(animated: false)
        return (list, window)
    }

    /// Lifts `group` by the row that is its on screen (its header, or the one row it draws as), as the pointer's first
    /// move past the drag threshold does: the rows the lift's turn laid out, and the drag.
    static func lift(_ group: GroupID, in list: SidebarListView) throws -> (laidOut: Int, drag: SidebarListDrag) {
        let head = try #require(list.displayed.groupRow(group), "\(group) draws no row")
        let press = SidebarPress(key: head.key, point: NSPoint(x: 80, y: head.y + head.height / 2))
        list.press = press
        let before = SidebarPerfCounters.count(.layoutRows)
        list.beginDrag(press)
        let laidOut = SidebarPerfCounters.count(.layoutRows) - before
        let drag = try #require(list.drag, "\(group) did not lift")
        try #require(drag.group != nil, "the lift of \(group) is not a group's")
        return (laidOut, drag)
    }

    /// The list without the dragged group as a full layout makes it: what every lift made its base with before.
    static func made(_ list: SidebarListView) -> SidebarLayout {
        SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: list.options(includeGap: false))
    }

    /// Ends the drag as Escape does and lets its card land.
    static func end(_ list: SidebarListView) {
        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    @Test func aGroupsLiftLaysOutNoRowOfAListOf200Or5000Workspaces() throws {
        for count in [200, 5000] {
            let (list, window) = Lists.list(count, big: 10)
            defer { window.close() }
            list.pointerIsOverList = { _ in false }
            let rows = list.displayed.rows.count
            let (laidOut, drag) = try Self.lift(GroupID("lc-big"), in: list)
            defer { Self.end(list) }
            let base = try #require(drag.group).slots.base
            print("GROUP-LIFT-BASE workspaces=\(count) list rows=\(rows) rows laid out at the lift=\(laidOut) base rows=\(base.rows.count)")
            #expect(laidOut == 0, "\(count) workspaces: the lift laid out \(laidOut) rows of a list of \(rows)")
            // The group's header and its ten members left; every other row is in the base.
            #expect(base.rows.count == rows - 11, "\(count) workspaces: the base has \(base.rows.count) rows of the list's \(rows)")
            #expect(base == Self.made(list), "\(count) workspaces: the base is not the layout a full layout makes without the group")
        }
    }

    /// The groups a lift meets, in one list: an open group with a subgroup under it, that subgroup alone, a group
    /// drawn as its one row, a collapsed group. A fresh list for each lift.
    nonisolated static let shapes = ["gb-open", "gb-sub", "gb-solo", "gb-shut"]

    static func shapeSections() -> [SidebarSection] {
        func ws(_ id: String, _ title: String? = nil) -> SidebarWorkspace {
            SidebarWorkspace(id: WorkspaceID(id), title: title ?? "workspace \(id)")
        }
        func group(_ id: String, _ name: String, _ members: [SidebarWorkspace], collapsed: Bool = false, under: String? = nil) -> SidebarNode {
            var made = SidebarGroup(id: GroupID(id), name: name, color: .green, isCollapsed: collapsed, workspaces: members)
            made.parent = under.map { GroupID($0) }
            return .group(made)
        }
        var nodes: [SidebarNode] = [
            .workspace(ws("gb-first")),
            group("gb-open", "Open", [ws("gb-o0"), ws("gb-o1"), ws("gb-o2")]),
            group("gb-sub", "Sub", [ws("gb-s0"), ws("gb-s1")], under: "gb-open"),
            group("gb-solo", "solo", [ws("gb-so0", "solo")]),
            group("gb-shut", "Shut", [ws("gb-c0"), ws("gb-c1"), ws("gb-c2")], collapsed: true),
        ]
        nodes += (0..<30).map { SidebarNode.workspace(ws("gb-l\($0)")) }
        return [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: nodes)]
    }

    @Test(arguments: shapes) func aNestedASoleOrACollapsedGroupsLiftLaysOutNoRow(group id: String) throws {
        let (list, window) = Self.list(Self.shapeSections())
        defer { window.close() }
        let group = GroupID(id)
        let head = try #require(list.displayed.groupRow(group), "\(id) draws no row")
        if id == "gb-solo" { try #require(head.standsForGroup, "fixture: the group of one row draws a header") }
        let sub = SidebarRowKey.group(GroupID("gb-sub"))
        if id == "gb-open" { try #require(list.displayed.row(for: sub) != nil, "fixture: the subgroup draws no header") }
        let (laidOut, drag) = try Self.lift(group, in: list)
        defer { Self.end(list) }
        let base = try #require(drag.group).slots.base
        print("GROUP-LIFT-BASE group=\(id) rows laid out at the lift=\(laidOut) base rows=\(base.rows.count)")
        #expect(laidOut == 0, "\(id): the lift laid out \(laidOut) rows")
        #expect(base.groupRow(group) == nil, "\(id): the base still draws the group")
        if id == "gb-open" { #expect(base.row(for: sub) == nil, "the base still draws the lifted group's subgroup") }
        #expect(base == Self.made(list), "\(id): the base is not the layout a full layout makes without the group")
    }

    /// A model change nobody here asked for waits while the pointer is over the rows (`showModelChange`): the list
    /// shows the rows as they were. A lift then lays the list out, as every lift did: its base is the model's.
    @Test func aLiftWhileAModelChangeWaitsForThePointerLaysTheListOut() throws {
        let (list, window) = Lists.list(200, big: 10)
        defer { window.close() }
        list.pointerIsOverList = { _ in true }
        let added = WorkspaceID("lc-late")
        var sections = list.model.sections
        sections[0].nodes.append(.workspace(SidebarWorkspace(id: added, title: "late")))
        list.model.sections = sections
        let shown = list.showModelChange(animates: false)
        try #require(!shown && list.holdsModelChange, "fixture: the change did not wait for the pointer")
        try #require(list.displayed.row(for: .workspace(added)) == nil, "fixture: the list shows the change that waits")
        let (laidOut, drag) = try Self.lift(GroupID("lc-big"), in: list)
        defer { Self.end(list) }
        let base = try #require(drag.group).slots.base
        print("GROUP-LIFT-BASE held change: rows laid out at the lift=\(laidOut) base rows=\(base.rows.count)")
        #expect(laidOut >= base.rows.count, "the lift laid out \(laidOut) rows for a base of \(base.rows.count)")
        #expect(base.row(for: .workspace(added)) != nil, "the base does not list the row the model added")
        #expect(base == Self.made(list), "the base is not the layout a full layout makes without the group")
    }
}
