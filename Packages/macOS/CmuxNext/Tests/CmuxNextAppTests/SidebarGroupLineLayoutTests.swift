import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Leo 2026-10-23, on his sidebar's group line: "The thhin purple liine is the group!!!! The point is why
/// did it get so ovff center ... Plus the shaping on it... What happened to it being pushed to the left!?"
/// The header's rail reach (Lawrence's ab905adeadd0) puts the line at the header bar's left edge; on it, Leo's
/// 2026-10-19 Chrome reference: one color for bar and line, a small cut (about 6 pt) under the header, a 2 pt line,
/// flat ends, and an option that joins the line to the header as one L. Every `sidebar.groupLineLayout` is pinned here.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarGroupLineLayoutTests {
    static let group = GroupID("g-codex-fleet")
    static let closed = GroupID("g-closed")
    static let looseID = WorkspaceID("ws-loose")
    static let members = [WorkspaceID("cx-as"), WorkspaceID("cx-ac"), WorkspaceID("cx-ch")]

    /// Runs `body` with the Debug layout set, then clears it. The store is active without a file, so nothing is written.
    static func withLayout(_ layout: SidebarGroupLineLayout, _ body: () throws -> Void) throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarGroupLineLayout.tunable.key
        defer { TunableStore.shared.set(key, nil) }
        try #require(TunableStore.shared.set(key, layout.tunableValue) == layout.tunableValue, "the layout takes the override")
        try body()
    }

    /// An ungrouped row, then an open purple group of three (the second selected) and a collapsed group.
    static func sidebar(selected: WorkspaceID = members[1]) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let fleet = SidebarGroup(id: group, name: "Agent fleet (build-box)", color: .purple,
                                 workspaces: members.map { SidebarWorkspace(id: $0, title: $0.rawValue) })
        let folded = SidebarGroup(id: closed, name: "Folded", color: .green, isCollapsed: true,
                                  workspaces: [SidebarWorkspace(id: WorkspaceID("ws-folded"), title: "folded")])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(machine), nodes: [.workspace(SidebarWorkspace(id: looseID, title: "scratch")), .group(fleet), .group(folded)]),
        ], activeWorkspaceID: selected)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        sidebar.list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return (sidebar, window)
    }

    /// Compact scales Default's spacing and corners: a 2 pt line, a 5.5 pt cut and a 2 pt item corner.
    @Test func theShapeIsChromesMeasuredOne() {
        #expect(SidebarGroupLineLayout.tunable.defaultValue == .edge, "the line at the header bar's left edge is the default")
        #expect(SidebarStyle.groupBarWidth == 2)
        #expect(SidebarStyle.groupLineCut == 5.5)
        let inset = SidebarStyle.groupLineCornerInset
        #expect(Metrics.itemCornerRadius == 2, "the Compact item corner, two levels inside the 7 pt pane corner")
        #expect(inset == 0, "the line meets the header's edge: \(inset)")
        #expect(inset + SidebarStyle.groupBarWidth == Metrics.itemCornerRadius, "the line's right edge is off the item corner arc's end")
    }

    /// Lawrence 2026-11-17 ("it needs proper even roundness"): the body is a plain bar and the layer's corner clip rounds
    /// both ends by half the bar's width (SidebarGroupRailKatanaTests draws it); a rail joined to its bar keeps its top square.
    @Test func theRailIsAnEvenCapsule() {
        let path = SidebarGroupLineShape.body(width: 2, height: 20)
        for point in [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 1.9, y: 0.1), CGPoint(x: 1.9, y: 19.9), CGPoint(x: 0.1, y: 19.9)] {
            #expect(path.contains(point), "the body is a full bar: \(point)")
        }
        #expect(SidebarGroupLineShape.cornerRadius(width: 2) == 1)
        let all: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        #expect(SidebarGroupLineShape.capCorners(flipped: true) == all && SidebarGroupLineShape.capCorners(flipped: false) == all)
        #expect(SidebarGroupLineShape.capCorners(flipped: true, joined: true) == [.layerMinXMaxYCorner, .layerMaxXMaxYCorner])
        #expect(SidebarGroupLineShape.capCorners(flipped: false, joined: true) == [.layerMinXMinYCorner, .layerMaxXMinYCorner])
    }

    @Test @MainActor func theCutMaskRetainsCoverageWhenARailShrinks() {
        let line = GroupLineView()
        line.frame = NSRect(x: 0, y: 0, width: 2, height: 5000)
        line.layoutSubtreeIfNeeded()
        let initial = line.railShape.frame.height
        line.frame.size.height = 500
        line.layoutSubtreeIfNeeded()
        #expect(initial >= 5000 && line.railShape.frame.height >= initial,
                "the cut shape covers the old presentation height during a shrink")
    }

    /// The line sits `groupRailOffset` in from the pill edge its header and members share, in every layout. Its cut
    /// (joined: none), 2 pt width, flat ends, end at the last member's bottom, its color (the bar's), that it draws over
    /// its members' fills (no fill covers it) and that no member moves.
    @Test(arguments: SidebarGroupLineLayout.allCases)
    func theLineSitsWhereItsLayoutPutsIt(_ layout: SidebarGroupLineLayout) throws {
        try Self.withLayout(layout) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let list = sidebar.list
            let header = try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView)
            let loose = try #require(list.rowViews[.workspace(Self.looseID)])
            let line = try #require(list.groupLineViews.shown[Self.group]?.frame, "\(layout): the open group has no line")
            let view = try #require(GroupPaletteDefaultTests.views(GroupLineView.self, in: sidebar).first { $0.frame == line })
            let head = header.frame
            #expect(line.width == 2, "\(layout): the line is \(line.width) pt")
            view.layoutSubtreeIfNeeded()
            #expect(view.layer?.cornerRadius == 1
                    && view.layer?.maskedCorners == SidebarGroupLineShape.capCorners(flipped: view.layer?.contentsAreFlipped() == true,
                                                                                    joined: GroupLineView.joinsBar)
                    && view.layer?.masksToBounds == true && view.railShape.path != nil,
                    "\(layout): the line is a clipped capsule")
            #expect(view.railShape.frame.width == 2 && view.railShape.frame.height >= 4096,
                    "\(layout): the cut shape covers a rail during its bounds spring")

            #expect(line.minX == loose.frame.minX + SidebarStyle.groupRailOffset(layout), "\(layout): the line left the rail, at \(line.minX)")
            #expect(header.pill.frame.minX == 0 && header.pill.frame.width == head.width, "\(layout): the bar spans \(header.pill.frame)")
            switch layout {
            case .edge:
                // Centred in its lane, left of the bar's edge (Lawrence 2026-11-17: "slight padding on left as well").
                #expect(head.minX - SidebarStyle.groupRailReach + SidebarStyle.groupRailInset == line.minX,
                        "\(layout): the bar starts at \(head.minX), the line at \(line.minX)")
                #expect(line.maxX + SidebarStyle.groupRailInset == head.minX, "\(layout): the line ends at \(line.maxX), the bar starts at \(head.minX)")
            case .joined:
                #expect(head.minX == line.minX, "\(layout): the bar starts at \(head.minX), the line at \(line.minX)")
            case .inside:
                // Chrome's corner: the line sits under the bar's rounded corner.
                #expect(head.minX + SidebarStyle.groupLineCornerInset == line.minX, "inside: the bar starts at \(head.minX), the line at \(line.minX)")
            }
            #expect(head.minX >= 0, "\(layout): the bar runs off the list at \(head.minX)")
            let cut = line.minY - head.maxY
            // The cut is at most the gap down to the first member: the line never starts part way down a row.
            let first = try #require(list.rowViews[.workspace(Self.members[0])])
            let gap = max(0, first.frame.minY - head.maxY)
            #expect(cut == (layout == .joined ? 0 : min(SidebarStyle.groupLineCut, gap)), "\(layout): a \(cut) pt cut, rows \(gap) pt apart")
            let last = try #require(list.rowViews[.workspace(Self.members[2])])
            #expect(line.maxY == last.frame.maxY, "\(layout): the line ends at \(line.maxY), the last member at \(last.frame.maxY)")

            // The members keep the ungrouped rows' left edge, their header's too, and no member's fill covers the line:
            // the line view sits above every member's view.
            #expect(head.minX == loose.frame.minX, "\(layout): the bar starts at \(head.minX), the rows at \(loose.frame.minX)")
            let order = list.subviews
            let lineIndex = try #require(order.firstIndex { $0 === view })
            for id in Self.members {
                let member = try #require(list.rowViews[.workspace(id)])
                #expect(member.frame.minX == loose.frame.minX, "\(layout): \(id.rawValue) starts at \(member.frame.minX)")
                let memberIndex = try #require(order.firstIndex { $0 === member })
                #expect(memberIndex < lineIndex, "\(layout): \(id.rawValue)'s fill covers the line")
            }

            // One color: the line is the solid bar's rest color (on glass it is the pane's vivid tint, `GroupHeaderGlassTests`).
            TunableStore.shared.set(SidebarGroupGlass.tunable.key, SidebarGroupGlass.solid.tunableValue)
            defer { TunableStore.shared.set(SidebarGroupGlass.tunable.key, nil) }
            header.updateLayer()
            view.updateLayer()
            let barColor = try GroupPaletteDefaultTests.rgb(header.pill.backgroundColor)
            let drawn = try GroupPaletteDefaultTests.rgb(view.railShape.fillColor)
            #expect(GroupPaletteDefaultTests.same(barColor, drawn), "\(layout): line \(drawn), bar \(barColor)")
        }
    }

    /// Joined, an open group's bar squares only its bottom-left corner (the line runs out of it); a collapsed one and
    /// every other layout round all four.
    @Test(arguments: SidebarGroupLineLayout.allCases)
    func onlyAnOpenJoinedHeaderSquaresItsBottomLeftCorner(_ layout: SidebarGroupLineLayout) throws {
        try Self.withLayout(layout) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let open = try #require(sidebar.list.rowViews[.group(Self.group)] as? GroupHeaderRowView)
            let folded = try #require(sidebar.list.rowViews[.group(Self.closed)] as? GroupHeaderRowView)
            let all = SidebarGroupLine.barCorners(open: false, flipped: false)
            let bottomLeft: CACornerMask = open.pill.contentsAreFlipped() ? .layerMinXMaxYCorner : .layerMinXMinYCorner
            #expect(all.contains(bottomLeft) && all.contains(.layerMaxXMaxYCorner))
            #expect(open.pill.maskedCorners == (layout == .joined ? all.subtracting(bottomLeft) : all), "\(layout): \(open.pill.maskedCorners)")
            #expect(folded.pill.maskedCorners == all, "\(layout): a collapsed group has no line to join")
        }
    }

    /// The header's bar reaches left over its line in every layout, but its name stays on the ungrouped rows' column.
    @Test(arguments: SidebarGroupLineLayout.allCases)
    func aReachingHeaderKeepsItsNameOnTheRowsColumn(_ layout: SidebarGroupLineLayout) throws {
        try Self.withLayout(layout) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let header = try #require(sidebar.list.rowViews[.group(Self.group)] as? GroupHeaderRowView)
            let row = try #require(sidebar.list.rowViews[.workspace(Self.looseID)] as? WorkspaceRowView)
            let name = sidebar.convert(header.titleFrame, from: header).minX + Metrics.space1
            let column = sidebar.convert(row.icon.frame, from: row).minX
            #expect(abs(name - column) < 0.5, "\(layout): the header's name starts at \(name), the ungrouped rows at \(column)")
        }
    }

    /// Joined, the line runs out of the bar only with the band header; switching `sidebar.groupHeader` live to
    /// another style lays the list out again, so the line drops back to the cut and the corner rounds again.
    @Test func aLiveHeaderStyleSwitchMovesTheJoinedLine() throws {
        try Self.withLayout(.joined) {
            let key = SidebarGroupHeaderStyle.tunable.key
            TunableStore.shared.set(key, SidebarGroupHeaderStyle.band.tunableValue)
            defer { TunableStore.shared.set(key, nil) }
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let head = try #require(sidebar.list.rowViews[.group(Self.group)]).frame
            let joined = try #require(sidebar.list.groupLineViews.shown[Self.group]?.frame)
            #expect(joined.minY == head.maxY, "band: the joined line does not start where the bar ends")
            try #require(TunableStore.shared.set(key, SidebarGroupHeaderStyle.line.tunableValue) == SidebarGroupHeaderStyle.line.tunableValue)
            sidebar.renderNow() // what the sidebar's observation runs on the change
            let bar = try #require(sidebar.list.rowViews[.group(Self.group)]).frame
            let cut = try #require(sidebar.list.groupLineViews.shown[Self.group]?.frame)
            let first = try #require(sidebar.list.rowViews[.workspace(Self.members[0])]).frame
            #expect(cut.minY == min(bar.maxY + SidebarStyle.groupLineCut, max(bar.maxY, first.minY)),
                    "line style: the joined line still starts at \(cut.minY), the header ends at \(bar.maxY)")
        }
    }

    /// Nested groups: in every layout a parent's line runs inside its own members' pill edge and left of every deeper
    /// row beside it, a subgroup's header included, and each line keeps its own group's rail.
    @Test(arguments: SidebarGroupLineLayout.allCases)
    func aParentsLineNeverRunsUnderARow(_ layout: SidebarGroupLineLayout) throws {
        try Self.withLayout(layout) {
            let list = SidebarNestedGroupAlignmentTests.list(SidebarNestedFixture(scenario: .after).sections)
            let lines = list.groupLines(list.displayed)
            #expect(lines.count >= 2, "\(layout): the nested fixture draws \(lines.count) lines")
            for line in lines {
                let member = list.displayed.rows.first { row in
                    guard row.group == line.group else { return false }
                    if case .workspace = row.key { return true }
                    return false
                }
                let header = try #require(list.displayed.row(for: .group(line.group)))
                let edge = list.frame(for: header).minX
                if let member { // a group of subgroups only has no own member to measure the rail from
                    #expect(list.frame(for: member).minX == edge, "\(layout): \(line.group.rawValue)'s members left its header's edge")
                }
                #expect(line.frame.minX == edge + SidebarStyle.groupRailOffset(layout), "\(layout): \(line.group.rawValue) left its rail")
                for row in list.displayed.rows {
                    let frame = list.frame(for: row)
                    guard frame.minY < line.frame.maxY, frame.maxY > line.frame.minY, frame.minX > edge else { continue } // deeper, beside the line
                    #expect(line.frame.maxX <= frame.minX, "\(layout): \(line.group.rawValue)'s line runs under \(row.key)")
                }
            }
        }
    }

    /// A parent with only nested groups still uses its own Chrome corner inset in `inside`; there is no direct
    /// member row from which to derive the rail.
    @Test
    func anInsideParentWithOnlyNestedGroupsKeepsItsCornerInset() throws {
        try Self.withLayout(.inside) {
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let parent = SidebarGroup(id: GroupID("g-parent-only"), name: "Parent", color: .purple, workspaces: [])
            var child = SidebarGroup(id: GroupID("g-child-only"), name: "Child", color: .blue,
                                     workspaces: [SidebarWorkspace(id: WorkspaceID("w-child"), title: "Child member")])
            child.parent = parent.id
            let list = SidebarNestedGroupAlignmentTests.list([
                SidebarSection(kind: .machine(machine), nodes: [.group(parent), .group(child)]),
            ])
            let parentRow = try #require(list.displayed.row(for: .group(parent.id)))
            let line = try #require(list.groupLines(list.displayed).first { $0.group == parent.id })
            let header = list.frame(for: parentRow)
            #expect(line.frame.minX == header.minX + SidebarStyle.groupLineCornerInset,
                    "a parent rail without direct members stays inside its header corner")
        }
    }
}
