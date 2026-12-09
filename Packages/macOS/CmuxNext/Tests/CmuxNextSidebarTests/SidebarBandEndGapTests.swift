import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// The room between the last row of a band of the top region (the pinned range) and the first row under it is the
/// list's row spacing, whatever the two rows are: a pinned workspace (the band's block, or a run under a pinned group)
/// or a pinned group (open, folded, with no member) over a loose workspace or a group (open, folded). A band that
/// ended in a group's rows stood a section gap further from the list than one that ended in a pinned workspace (user
/// 2026-12-08: "a weird extra gap when a pinned group is the at the end of the pinned range and the first row after
/// pinned range is a group too"). A custom section of another region ends as it did: its section gap is a shipped look.
struct SidebarBandEndGapTests {
    typealias Band = SidebarBandOrderLayoutTests

    /// A section gap no row spacing can be taken for.
    static let metrics = SidebarLayoutMetrics(topPadding: 8, bottomPadding: 12, sectionHeaderHeight: 28, sectionSpacing: 12,
                                              rowHeight: 28, rowHeightWithSubtitle: 44, rowSpacing: 2, emptySectionHeight: 28)

    /// What the band ends in.
    enum End: String, CaseIterable {
        /// Pinned workspaces alone: the band's one block.
        case block
        /// A pinned workspace after a pinned group: a run's block.
        case run
        /// A pinned group after the pinned workspaces: open, folded, with no member.
        case openGroup, foldedGroup, emptyGroup
        /// A folded pinned group, two pinned workspaces, a folded pinned group: the list as reported.
        case groupAfterRun
        /// A pinned group and nothing else: the band has no block.
        case groupAlone
    }

    /// What the list under the band starts with.
    enum Start: String, CaseIterable {
        case workspace, openGroup, foldedGroup
    }

    static func group(_ id: String, members: Int, folded: Bool = false) -> SidebarGroup {
        var group = Band.group(id, members: members)
        group.isCollapsed = folded
        return group
    }

    /// The band's pinned workspaces, its groups, and the document's order of both.
    static func shape(_ end: End) -> (items: [String], groups: [SidebarGroup], order: [String]) {
        switch end {
        case .block: return (["p0", "p1"], [], ["p0", "p1"])
        case .run: return (["p0", "p1"], [group("pg", members: 2)], ["p0", "pg", "p1"])
        case .openGroup: return (["p0", "p1"], [group("pg", members: 2)], ["p0", "p1", "pg"])
        case .foldedGroup: return (["p0", "p1"], [group("pg", members: 2, folded: true)], ["p0", "p1", "pg"])
        case .emptyGroup: return (["p0", "p1"], [group("pg", members: 0)], ["p0", "p1", "pg"])
        case .groupAfterRun:
            return (["p0", "p1"], [group("pa", members: 2, folded: true), group("pg", members: 2, folded: true)], ["pa", "p0", "p1", "pg"])
        case .groupAlone: return ([], [group("pg", members: 2)], ["pg"])
        }
    }

    /// The band over one computer's list: `start`, then two loose workspaces.
    static func sections(_ groups: [SidebarGroup], start: Start, region: SidebarRegion = .top) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var list: [SidebarNode] = []
        switch start {
        case .workspace: break
        case .openGroup: list.append(.group(group("lg", members: 2)))
        case .foldedGroup: list.append(.group(group("lg", members: 2, folded: true)))
        }
        list += (0..<2).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("loose-\($0)"), title: "loose \($0)")) }
        return [SidebarSection(kind: .custom(SidebarCustomSection(id: Band.pinned, region: region)), nodes: groups.map { .group($0) }),
                SidebarSection(kind: .machine(machine), nodes: list)]
    }

    /// The list laid out with the options the list view gives the layout for this band (`SidebarBandRuns.cut`).
    static func layout(_ end: End, _ start: Start, metrics: SidebarLayoutMetrics = SidebarBandEndGapTests.metrics,
                       region: SidebarRegion = .top, change: (inout SidebarLayoutOptions) -> Void = { _ in }) -> SidebarLayout {
        let shape = Self.shape(end)
        let cut = SidebarBandRuns.cut([Band.layoutSection(shape.items)], orders: [Band.pinned: shape.order],
                                      groups: [Band.pinned: Set(shape.groups.map(\.id.rawValue))])
        var options = Band.options(cut)
        change(&options)
        return SidebarLayout.make(sections: sections(shape.groups, start: start, region: region), metrics: metrics, options: options)
    }

    /// The band's last row, the list's first row, and the room between them.
    static func line(_ layout: SidebarLayout) throws -> (last: SidebarRow, first: SidebarRow, gap: CGFloat) {
        let last = try #require(layout.rows.last(where: { $0.section == Band.band }), "the band lists no row")
        let first = try #require(layout.rows.first(where: { $0.section != Band.band }), "the list has no row")
        return (last, first, first.y - last.maxY)
    }

    @Test(arguments: End.allCases, Start.allCases)
    func theListsFirstRowFollowsTheBandsLastRowByTheRowSpacing(_ end: End, _ start: Start) throws {
        let layout = Self.layout(end, start)
        let (last, first, gap) = try Self.line(layout)
        // The pair is the one the case names.
        switch end {
        case .block: #expect(last.key == .block(Band.pinned))
        case .run: #expect(last.key == .block(SidebarBandRuns.key(section: Band.pinned, after: "pg")))
        case .openGroup, .groupAlone: #expect(last.key == .workspace(WorkspaceID("pg-w1")))
        case .foldedGroup, .emptyGroup, .groupAfterRun: #expect(last.key == .group(GroupID("pg")))
        }
        switch start {
        case .workspace: #expect(first.key == .workspace(WorkspaceID("loose-0")))
        case .openGroup, .foldedGroup: #expect(first.key == .group(GroupID("lg")))
        }
        let spacing = Self.metrics.rowSpacing
        #expect(abs(gap - spacing) < 0.01, "\(end.rawValue) over \(start.rawValue): \(gap) pt, the row spacing is \(spacing) pt")
        // No other row moved for it: every row follows the one above it by the row spacing, in the band and the list.
        for (above, below) in zip(layout.rows, layout.rows.dropFirst()) {
            #expect(abs(below.y - above.maxY - spacing) < 0.01, "\(end.rawValue) over \(start.rawValue): \(above.key) -> \(below.key)")
        }
    }

    /// The reported pair and its three neighbours, side by side, at the app's own metrics: one gap.
    @Test func aPinnedGroupOverAGroupStandsAsFarAsAPinnedWorkspaceOverAWorkspace() throws {
        let pairs: [(End, Start)] = [(.block, .workspace), (.block, .foldedGroup), (.foldedGroup, .workspace), (.foldedGroup, .foldedGroup),
                                     (.groupAfterRun, .foldedGroup)]
        for (end, start) in pairs {
            let layout = Self.layout(end, start, metrics: .standard)
            let gap = try Self.line(layout).gap
            #expect(abs(gap - layout.rowSpacing) < 0.01, "\(end.rawValue) over \(start.rawValue): \(gap) pt for \(layout.rowSpacing) pt")
        }
    }

    /// Only the top region's bands end that way. A custom section of another region that ends in a group's rows keeps
    /// the section gap over the next section, and one that ends in a run or in its block is followed by the row spacing,
    /// as both were before.
    @Test(arguments: [SidebarRegion.middle, .bottom])
    func aSectionOfAnotherRegionEndsAsItDid(_ region: SidebarRegion) throws {
        let (row, section) = (Self.metrics.rowSpacing, Self.metrics.sectionSpacing)
        for (end, kept) in [(End.foldedGroup, row + section), (.openGroup, row + section), (.groupAlone, row + section), (.run, row), (.block, row)] {
            let gap = try Self.line(Self.layout(end, .foldedGroup, region: region)).gap
            #expect(abs(gap - kept) < 0.01, "\(region.rawValue), \(end.rawValue): \(gap) pt, it was \(kept) pt")
        }
    }

    /// A drop's gap at the band's end opens right under its last group and moves the list by exactly its shift, as
    /// the drag's hit test assumes.
    @Test func aGapAtTheBandsEndMovesTheListByItsShift() throws {
        let base = Self.layout(.foldedGroup, .foldedGroup)
        let open = Self.layout(.foldedGroup, .foldedGroup) { options in
            options.gap = DropPosition(section: Band.band, index: 1)
            options.gapHeight = 28
        }
        let gapY = try #require(open.gapY, "the gap did not open")
        let last = try Self.line(open).last
        #expect(abs(gapY - (last.maxY + Self.metrics.rowSpacing)) < 0.01)
        let before = try #require(base.row(for: .group(GroupID("lg"))))
        let after = try #require(open.row(for: .group(GroupID("lg"))))
        #expect(abs(after.y - before.y - open.gapShift) < 0.01, "the list moved \(after.y - before.y) pt, the gap's shift is \(open.gapShift) pt")
    }

    /// Group by Status lists its first header under a band's last group by the row spacing too, as under its block.
    @Test func theFirstStatusHeaderUnderAPinnedGroupKeepsTheRowSpacing() throws {
        let layout = Self.layout(.foldedGroup, .workspace) { $0.grouping.setByStatus(true) }
        let last = try Self.line(layout).last
        let header = try #require(layout.rows.first(where: { if case .status = $0.key { true } else { false } }), "no status header")
        let over = header.y - last.maxY - Self.metrics.rowSpacing
        #expect(abs(over) < 0.01, "the band's end adds \(over) pt to the row spacing")
    }
}
