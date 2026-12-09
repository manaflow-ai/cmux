import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Aziz 2026-12-07, on a recording of a hovered and a selected group member: "Fix the corner overlap in the
/// group/workspace highlight. Indent the hover highlight farther to the right. Align the highlight after the ...
/// workspace-group area on the left." #76284 had put a group's rail inside the pill edge its rows share and drawn it
/// over their fills: it crossed the rounded left corners of every lit member, a sliver of fill left of it and its
/// ends past the corners. The rule: the rail has a lane of its own left of that edge, and no row's fill (hover,
/// selection, both, a drop target's), the header's included, is ever under it. The pill edge stays the one the
/// header and the ungrouped rows have (Lawrence 2026-12-06), and a member keeps their text column (Leo 2026-10-21).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarGroupRailLaneTests {
    static let looseID = WorkspaceID("ws-loose")
    static let group = GroupID("g-lane")
    static let foldedGroup = GroupID("g-folded")
    static let members = [WorkspaceID("ws-first"), WorkspaceID("ws-middle"), WorkspaceID("ws-last")]

    /// What lights a row's fill.
    enum Lit: String, CaseIterable, Sendable {
        case rest, hover, selected, selectedHover, dropTarget
        var selects: Bool { self == .selected || self == .selectedHover }
        var hovers: Bool { self == .hover || self == .selectedHover }
    }

    /// A loose row, an open group of three (a first, a middle and a last member) and a folded group, in a 260 pt
    /// sidebar; `lit` lights `target` (the list's own hover and selection, a drop as the list sets it).
    static func sidebar(tint: GroupTint, pinned: Bool = false, lit: Lit = .rest, target: SidebarRowKey? = nil) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var open = SidebarGroup(id: group, name: "Remote sessions", color: .pink, isPinned: pinned,
                                workspaces: zip(members, ["first", "middle", "last"]).map { SidebarWorkspace(id: $0, title: $1) })
        open.tint = tint
        var folded = SidebarGroup(id: foldedGroup, name: "Folded", color: .blue, isCollapsed: true,
                                  workspaces: [SidebarWorkspace(id: WorkspaceID("ws-hidden"), title: "hidden")])
        folded.tint = tint
        // Nothing selected unless `lit` selects the target: a row at rest draws no fill.
        var selected: WorkspaceID?
        if lit.selects, case let .workspace(id)? = target { selected = id }
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(SidebarWorkspace(id: looseID, title: "scratch")), .group(open), .group(folded),
            ]),
        ], activeWorkspaceID: selected)
        let design = DesignSettings()
        design.sidebarSections.groupHeaderBackground = .auto
        let sidebar = SidebarView(model: model, design: design)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.layoutSubtreeIfNeeded()
        let list = sidebar.list
        list.reload(animated: false)
        if let target, let view = list.rowViews[target] {
            if lit.hovers { list.setHovered(target) }
            if lit == .dropTarget {
                (view as? WorkspaceRowView)?.isDropTarget = true
                (view as? GroupHeaderRowView)?.isDropTarget = true
            }
            view.updateLayer()
        }
        list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return (sidebar, window)
    }

    /// The open group's rail in list coordinates: a colored group's line, a block's rail beside the block.
    static func rail(_ list: SidebarListView, _ id: GroupID = group) throws -> CGRect {
        let line = try #require(list.groupLineViews.lines.first { $0.group == id }, "the open group has no members' line")
        return try #require(line.isBlock ? line.blockRailLine?.frame : line.frame, "the group has no rail")
    }

    static func withDensity(_ density: SidebarDensity, _ body: () throws -> Void) rethrows {
        let design = DesignSettings.shared
        let saved = design.sidebarSections
        defer { design.sidebarSections = saved }
        design.sidebarSections.density = density
        try body()
    }

    /// The geometry of one group, at every density, colored and with no color, pinned or not: one pill edge for the
    /// loose row, the header and every member; the rail in the lane left of it, a gap from the fills, on the list; it
    /// runs from under the header to the last member's bottom and touches no row.
    @Test(arguments: SidebarDensity.allCases, [GroupTint.palette(.pink), .none])
    func theRailRunsInItsLaneBesideTheRows(density: SidebarDensity, tint: GroupTint) throws {
        try Self.withDensity(density) {
            for pinned in [false, true] {
                let label = "\(density.rawValue) \(tint.isNone ? "no color" : "pink")\(pinned ? " pinned" : "")"
                let (sidebar, window) = Self.sidebar(tint: tint, pinned: pinned)
                defer { window.close() }
                let list = sidebar.list
                let rail = try Self.rail(list)
                let loose = try #require(list.rowViews[.workspace(Self.looseID)], "\(label): no loose row")
                let header = try #require(list.rowViews[.group(Self.group)], "\(label): no header")
                let rows = try Self.members.map { try #require(list.rowViews[.workspace($0)], "\(label): no row for \($0.rawValue)") }
                for row in [header] + rows {
                    #expect(row.frame.minX == loose.frame.minX && row.frame.maxX == loose.frame.maxX,
                            "\(label): a grouped pill spans \(row.frame.minX)...\(row.frame.maxX), the loose row's \(loose.frame.minX)...\(loose.frame.maxX)")
                }
                #expect(rail.width == SidebarStyle.groupBarWidth, "\(label): the rail is \(rail.width) pt wide")
                #expect(rail.minX >= 0, "\(label): the rail \(rail) runs off the list")
                #expect(rail.maxX == loose.frame.minX - SidebarStyle.groupRailInset,
                        "\(label): the rail ends at \(rail.maxX), the pills start at \(loose.frame.minX): want a \(SidebarStyle.groupRailInset) pt gap")
                #expect(rail.minY >= header.frame.maxY && rail.minY <= rows[0].frame.minY, "\(label): the rail starts at \(rail.minY), under a header ending at \(header.frame.maxY)")
                #expect(rail.maxY == rows[2].frame.maxY, "\(label): the rail ends at \(rail.maxY), the last member at \(rows[2].frame.maxY)")
                for view in list.rowViews.values {
                    #expect(!view.frame.intersects(rail), "\(label): the rail \(rail) runs over a row's fill \(view.frame)")
                }
                // A folded group has no rail, and its header keeps the edge.
                #expect(!list.groupLineViews.lines.contains { $0.group == Self.foldedGroup && ($0.blockRailLine != nil || !$0.isBlock) },
                        "\(label): a folded group drew a rail")
                let folded = try #require(list.rowViews[.group(Self.foldedGroup)], "\(label): no folded header")
                #expect(folded.frame.minX == loose.frame.minX, "\(label): the folded header starts at \(folded.frame.minX)")
            }
        }
    }

    /// Every lit state of every row of the group: the fill is the row's own layer (no layer of its own), on the shared
    /// pill edge, with the rows' one corner radius on all four corners, and the rail is clear of it.
    @Test(arguments: Lit.allCases, [GroupTint.palette(.pink), .none])
    func noLitFillRunsUnderTheRail(lit: Lit, tint: GroupTint) throws {
        let targets: [(String, SidebarRowKey)] = [("loose", .workspace(Self.looseID)), ("header", .group(Self.group)),
                                                  ("first", .workspace(Self.members[0])), ("middle", .workspace(Self.members[1])),
                                                  ("last", .workspace(Self.members[2])), ("folded header", .group(Self.foldedGroup))]
        for (name, key) in targets {
            // A header is never the selected row.
            if lit.selects, key.isGroupHeader { continue }
            let label = "\(name) \(lit.rawValue) \(tint.isNone ? "no color" : "pink")"
            let (sidebar, window) = Self.sidebar(tint: tint, lit: lit, target: key)
            defer { window.close() }
            let list = sidebar.list
            let rail = try Self.rail(list)
            let view = try #require(list.rowViews[key], "\(label): no row")
            let loose = try #require(list.rowViews[.workspace(Self.looseID)], "\(label): no loose row")
            // A header draws its bar at rest; a workspace row its fill only when lit.
            if lit != .rest || !key.isGroupHeader { #expect(view.debugFill == (lit != .rest), "\(label): fill \(view.debugFill)") }
            #expect(view.frame.minX == loose.frame.minX && view.frame.maxX == loose.frame.maxX,
                    "\(label): the fill spans \(view.frame.minX)...\(view.frame.maxX), a loose row's \(loose.frame.minX)...\(loose.frame.maxX)")
            #expect(!view.frame.intersects(rail), "\(label): the rail \(rail) runs over the fill \(view.frame)")
            #expect(rail.maxX <= view.frame.minX - SidebarStyle.groupRailInset, "\(label): the rail ends at \(rail.maxX), the fill starts at \(view.frame.minX)")
            let layer = try #require(view.layer, "\(label): no layer")
            let radius = DesignSettings.shared.tabShape.fillCornerRadius(SidebarStyle.rowCornerRadius, height: view.bounds.height, tabHeight: Metrics.tabHeight)
            #expect(layer.cornerRadius == radius, "\(label): corner radius \(layer.cornerRadius), want \(radius)")
            #expect(layer.maskedCorners == [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner],
                    "\(label): the fill squares a corner")
        }
    }

    /// Nested groups: each level's rail in the lane left of its own rows' pill edge, clear of every row at every level.
    @Test(arguments: SidebarDensity.allCases, [SidebarNestedFixture.Scenario.after, .deep])
    func aNestedGroupsRailKeepsItsLane(density: SidebarDensity, scenario: SidebarNestedFixture.Scenario) throws {
        try Self.withDensity(density) {
            let (list, window) = SidebarGroupRailAlignmentTests.list(SidebarNestedFixture(scenario: scenario))
            defer { window.close() }
            let lines = list.groupLines(list.displayed)
            #expect(!lines.isEmpty, "\(density.rawValue) \(scenario.rawValue): no rails drawn")
            for line in lines {
                let rail = try #require(line.isBlock ? line.blockRailLine?.frame : line.frame, "\(line.group.rawValue): no rail")
                let header = try #require(list.displayed.row(for: .group(line.group)), "\(line.group.rawValue) has no header")
                #expect(rail.maxX == list.frame(for: header).minX - SidebarStyle.groupRailInset,
                        "\(density.rawValue) \(scenario.rawValue) level \(line.level): the rail ends at \(rail.maxX), its rows start at \(list.frame(for: header).minX)")
                for row in list.displayed.rows where row.key.isGroupHeader || row.group != nil {
                    #expect(!list.frame(for: row).intersects(rail),
                            "\(density.rawValue) \(scenario.rawValue) level \(line.level): the rail \(rail) runs over \(list.frame(for: row))")
                }
            }
        }
    }

    /// A row inset smaller than the lane (`appearance.metrics.sidebarRowInset`): the rail stays on the list, at its edge.
    @Test func aRailNeverLeavesTheList() {
        for inset in [0, 1, 2, 3, 4, 8] as [CGFloat] {
            let head = CGRect(x: inset, y: 0, width: 200, height: 24)
            let x = SidebarGroupLine.railX(head, .edge)
            #expect(x >= 0, "inset \(inset): the rail starts at \(x)")
            if inset >= SidebarStyle.groupRailReach - SidebarStyle.groupRailInset {
                #expect(x + SidebarStyle.groupBarWidth == inset - SidebarStyle.groupRailInset, "inset \(inset): the rail starts at \(x)")
            }
        }
    }
}
