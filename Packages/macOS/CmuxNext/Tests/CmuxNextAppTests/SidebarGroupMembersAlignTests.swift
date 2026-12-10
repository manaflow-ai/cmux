import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Leo 2026-10-21, on a group's rows sitting ~12 pt right of the rows above them, with the selected
/// row's capsule inside that indent: "THE STUPID INDENT, IS THAT CHROME???? WHY IS THERE INDENT ON
/// THIS INDENT FOR WHAT". A top-level group's members now keep an ungrouped row's left edge: the same
/// row frame (so the same hover and selection capsule) and the same leading content x. The group shows
/// by its header and its members' line, which runs in the list's inset beside the rows, never over
/// them or pushing them in (his 2026-10-03 rule: "a thin colored vertical line ties members together,
/// with no extra indent").
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarGroupMembersAlignTests {
    static let group = GroupID("g-coordinator")
    static let looseID = WorkspaceID("ws-loose")
    static let leadID = WorkspaceID("ws-lead")
    static let otherID = WorkspaceID("ws-95")

    static func sidebar(selected: WorkspaceID, tint: GroupTint = .palette(.blue)) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var coordinator = SidebarGroup(id: group, name: "Coordinator", color: .blue, workspaces: [
            SidebarWorkspace(id: leadID, title: "COORDINATOR (claude-sr2) - working view"),
            SidebarWorkspace(id: otherID, title: "workspace-95"),
        ])
        coordinator.tint = tint
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(machine), nodes: [.workspace(SidebarWorkspace(id: looseID, title: "scratch")), .group(coordinator)]),
        ], activeWorkspaceID: selected)
        // The band look (`sidebar.groupHeader.background` Automatic): plain folders indent their members by design.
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
        sidebar.list.reload(animated: false)
        sidebar.list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return (sidebar, window)
    }

    static func row(_ sidebar: SidebarView, _ id: WorkspaceID) throws -> WorkspaceRowView {
        try #require(sidebar.list.rowViews[.workspace(id)] as? WorkspaceRowView, "no row for \(id.rawValue)")
    }

    /// The selected member (Leo's screenshot) and an unselected one, against the ungrouped row.
    @Test(arguments: [true, false])
    func groupMembersKeepTheUngroupedRowsLeftEdgeAndWidth(memberSelected: Bool) throws {
        let (sidebar, window) = Self.sidebar(selected: memberSelected ? Self.leadID : Self.looseID)
        defer { window.close() }
        let list = sidebar.list
        let loose = try Self.row(sidebar, Self.looseID)
        for id in [Self.leadID, Self.otherID] {
            let member = try Self.row(sidebar, id)
            let row = try #require(list.displayed.row(for: .workspace(id)))
            #expect(row.group == Self.group, "\(id.rawValue) is not in the group")
            #expect(member.frame.minX == loose.frame.minX, "\(id.rawValue): row starts at \(member.frame.minX), ungrouped at \(loose.frame.minX)")
            #expect(member.frame.width == loose.frame.width, "\(id.rawValue): row is \(member.frame.width) wide, ungrouped \(loose.frame.width)")
            #expect(list.frame(for: row).minX == list.inset, "\(id.rawValue): the list places it \(list.frame(for: row).minX - list.inset) pt in")
            let memberText = list.convert(member.title.frame, from: member).minX
            let looseText = list.convert(loose.title.frame, from: loose).minX
            #expect(memberText == looseText, "\(id.rawValue): title starts at \(memberText), ungrouped at \(looseText)")
        }
        // The header bar starts on its members' pill edge, the ungrouped rows' too (Lawrence 2026-12-06), its name on
        // their text column; its rail runs in its lane beside that edge (`SidebarGroupRailLaneTests`).
        let header = try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView)
        #expect(header.frame.minX == loose.frame.minX && header.frame.maxX == loose.frame.maxX,
                "header spans \(header.frame.minX)...\(header.frame.maxX), rows \(loose.frame.minX)...\(loose.frame.maxX)")
    }

    /// Lawrence 2026-12-06, a selected member's pill about 10 pt right of its "Priority" header's bar: "76203 is not
    /// left aligned with prioirty (group thing)". Every grouped row's hover and selection pill and its header's bar
    /// share one left edge and one right edge, and the header's name sits on its members' text column, in every header
    /// look, rail layout and density, for a colored group (its rail) and a group with no color (its block). The offset
    /// came in with ab905adeadd0 (2026-10-23), which reached the header's frame left over its members' rail.
    @Test(arguments: SidebarGroupHeaderStyle.allCases, SidebarGroupLineLayout.allCases)
    func aGroupsHeaderAndItsRowsShareOnePillEdge(style: SidebarGroupHeaderStyle, layout: SidebarGroupLineLayout) throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let keys = [SidebarGroupHeaderStyle.tunable.key, SidebarGroupLineLayout.tunable.key]
        let design = DesignSettings.shared
        let saved = design.sidebarSections
        defer {
            keys.forEach { TunableStore.shared.set($0, nil) }
            design.sidebarSections = saved
        }
        try #require(TunableStore.shared.set(keys[0], style.tunableValue) == style.tunableValue)
        try #require(TunableStore.shared.set(keys[1], layout.tunableValue) == layout.tunableValue)
        for density in SidebarDensity.allCases {
            design.sidebarSections.density = density
            for tint in [GroupTint.palette(.blue), .none] {
                let label = "\(style.rawValue) \(layout.rawValue) \(density.rawValue) \(tint.isNone ? "no color" : "blue")"
                let (sidebar, window) = Self.sidebar(selected: Self.leadID, tint: tint)
                defer { window.close() }
                let list = sidebar.list
                list.setHovered(.workspace(Self.otherID))
                let header = try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView, "\(label): no header")
                header.layoutSubtreeIfNeeded()
                let name = list.convert(header.titleFrame, from: header).minX
                for id in [Self.leadID, Self.otherID] { // selected, hovered
                    let member = try Self.row(sidebar, id)
                    #expect(member.frame.minX == header.frame.minX && member.frame.maxX == header.frame.maxX,
                            "\(label): \(id.rawValue)'s pill spans \(member.frame.minX)...\(member.frame.maxX), its header's \(header.frame.minX)...\(header.frame.maxX)")
                    // Both in the label's frame (a workspace title's marquee draws `labelInset` in from it, as a header's name does).
                    let title = list.convert(member.titleFrame, from: member).minX
                    #expect(title == name, "\(label): \(id.rawValue)'s title starts at \(title), its header's name at \(name)")
                }
            }
        }
    }

    /// The members' line stays (the group's mark) and runs in its lane beside the pill edge its rows share with their
    /// header: it never pushes them in, no row's fill is under it (`SidebarGroupRailLaneTests`), and it sits above the
    /// rows, so nothing a row draws covers it.
    @Test(arguments: [GroupTint.palette(.blue), .none])
    func theMembersLineRunsBesideTheRowsEdge(tint: GroupTint) throws {
        let (sidebar, window) = Self.sidebar(selected: Self.leadID, tint: tint)
        defer { window.close() }
        let list = sidebar.list
        let line = try #require(list.groupLineViews.lines.first { $0.group == Self.group }, "the open group has no members' line")
        // A group with no color draws a block under its rows and its rail as a view of its own over them.
        let rail = try #require(line.isBlock ? line.blockRailLine?.frame : line.frame, "\(tint): no rail")
        #expect(rail.minX >= 0, "the rail \(rail) runs off the list")
        let shownView = try #require(list.subviews.first { ($0 as? GroupLineView)?.isBlock == false && $0.frame == rail }, "\(tint): no rail view")
        for id in [Self.leadID, Self.otherID] {
            let member = try Self.row(sidebar, id)
            #expect(rail.minX == member.frame.minX + SidebarStyle.groupRailOffset(), "\(tint): the rail \(rail) left \(id.rawValue)'s edge \(member.frame)")
            #expect(rail.maxX < member.frame.minX, "\(tint): the rail \(rail) runs over \(id.rawValue)'s fill \(member.frame)")
            let order = list.subviews
            #expect(try #require(order.firstIndex { $0 === member }) < #require(order.firstIndex { $0 === shownView }),
                    "\(tint): \(id.rawValue)'s fill covers the rail")
        }
    }

    /// Lifting the group keeps the line beside its rows on the card, which grows over the line's lane: neither the line
    /// nor the rows move sideways and no member's fill covers the line.
    @Test(arguments: [GroupTint.palette(.blue), .none])
    func aLiftedGroupKeepsItsLineBesideItsRows(tint: GroupTint) throws {
        let (sidebar, window) = Self.sidebar(selected: Self.leadID, tint: tint)
        defer { window.close() }
        let list = sidebar.list
        let header = try #require(list.displayed.row(for: .group(Self.group)))
        let line = try #require(SidebarGroupLine.lines(list.displayed.rows, colors: list.groups) { list.frame(for: $0) }.first)
        list.press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        list.beginDrag(try #require(list.press))
        defer {
            list.cancelDrag()
            if let landing = list.landing { list.finishLand(landing, then: nil) }
        }
        let lift = try #require(list.subviews.first { $0 is DragLiftView })
        let rail = line.blockRailLine?.frame ?? line.frame
        let headerX = list.frame(for: header).minX
        #expect(rail.minX == headerX + SidebarStyle.groupRailOffset(), "\(tint): the rail \(rail) left its lane beside the header at \(headerX)")
        #expect(lift.frame.minX == min(rail.minX, headerX),
                "\(tint): the card starts at \(lift.frame.minX), its header at \(headerX), its rail at \(rail.minX)")
        let block = try #require(Self.descendant(of: lift) { $0 is SidebarLiftBlockView })
        let members = block.subviews.compactMap { $0 as? WorkspaceRowView }
        let lines = block.subviews.compactMap { $0 as? GroupLineView }
        #expect(members.count == 2 && lines.count == (line.isBlock ? 2 : 1), "\(tint): card holds \(members.count) members and \(lines.count) lines")
        let order = block.subviews
        for drawn in lines {
            #expect(drawn.frame.minX >= 0, "the card clips the line at \(drawn.frame)")
            for member in members {
                // A rail draws over the members' fills; a block under them.
                let above = try #require(order.firstIndex { $0 === member }) < #require(order.firstIndex { $0 === drawn })
                #expect(above == !drawn.isBlock, "\(tint): on the card \(member.frame)'s fill and the line \(drawn.frame) (block \(drawn.isBlock)) stack wrong")
            }
        }
    }

    /// Letting go (a cancel lands the card back in its slot) puts the card where it lifted from, line included:
    /// no sideways jump when the real rows and line take its place.
    @Test func aCancelledGroupDragLandsWhereItLifted() throws {
        let (sidebar, window) = Self.sidebar(selected: Self.leadID)
        defer { window.close() }
        let list = sidebar.list
        let header = try #require(list.displayed.row(for: .group(Self.group)))
        list.press = SidebarPress(key: header.key, point: NSPoint(x: 80, y: header.y + header.height / 2))
        list.beginDrag(try #require(list.press))
        let lift = try #require(list.subviews.first { $0 is DragLiftView })
        let lifted = lift.frame
        list.cancelDrag()
        #expect(abs(lift.frame.minX - lifted.minX) < 0.5 && abs(lift.frame.width - lifted.width) < 0.5,
                "the card lands at \(lift.frame), it lifted at \(lifted)")
        if let landing = list.landing { list.finishLand(landing, then: nil) }
    }

    static func descendant(of view: NSView, where match: (NSView) -> Bool) -> NSView? {
        for child in view.subviews {
            if match(child) { return child }
            if let found = descendant(of: child, where: match) { return found }
        }
        return nil
    }

    /// Nesting still reads: a nested group's rows step in one gutter per level below the top, and a top-level
    /// group's rows (level 1) not at all.
    @Test func onlyNestedLevelsStepIn() {
        #expect(SidebarStyle.groupOffset(depth: 0) == 0)
        #expect(SidebarStyle.groupOffset(depth: 1) == 0)
        #expect(SidebarStyle.groupOffset(depth: 2) == SidebarStyle.groupGutter)
        #expect(SidebarStyle.groupOffset(depth: 3) == SidebarStyle.groupGutter * 2)
    }
}
