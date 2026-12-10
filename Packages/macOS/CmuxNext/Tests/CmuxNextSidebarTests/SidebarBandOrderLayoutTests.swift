import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// The list draws a band (Pinned, a custom section) in the document's order: the items that follow a group draw in
/// a block row of their own under that group's rows (`SidebarBandRuns`, `SidebarLayoutOptions.blockRuns`). A band
/// with no group between its items lays out exactly as it did with one block: the same rows, keys and frames, at a
/// long list's size too, since the scroll and switch numbers are measured on those rows.
struct SidebarBandOrderLayoutTests {
    static let pinned = "sec_pinned"
    static let band = SectionID.custom(pinned)

    static func group(_ id: String, members: Int) -> SidebarGroup {
        SidebarGroup(id: GroupID(id), name: id, color: .green,
                     workspaces: (0..<members).map { SidebarWorkspace(id: WorkspaceID("\(id)-w\($0)"), title: "\(id) \($0)") })
    }

    /// Pinned with `groups` as its rows, then one computer with `loose` loose workspaces and `grouped` groups of 25.
    static func sections(groups: [SidebarGroup], loose: Int = 3, grouped: Int = 0) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let rows = (0..<loose).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("loose-\($0)"), title: "loose \($0)")) }
            + (0..<grouped).map { SidebarNode.group(group("list-g\($0)", members: 25)) }
        return [SidebarSection(kind: .custom(SidebarCustomSection(id: pinned, region: .top)), nodes: groups.map { .group($0) }),
                SidebarSection(kind: .machine(machine), nodes: rows)]
    }

    static func layoutSection(_ items: [String]) -> LayoutSection {
        LayoutSection(id: LayoutSectionID(pinned), showsTitle: false, region: .top, items: items.map {
            LayoutItem(id: LayoutItemID($0), ref: LayoutItemRef(kind: LayoutItemRef.workspaceKind, value: $0))
        })
    }

    /// The options the list gives the layout for `cut`: a block height per entry that holds an item, and the runs.
    static func options(_ cut: (sections: [String: LayoutSection], bands: [String: SidebarBandRuns]), height: CGFloat = 30) -> SidebarLayoutOptions {
        var options = SidebarLayoutOptions()
        for (key, section) in cut.sections where !section.items.isEmpty { options.blockHeights[key] = height * CGFloat(section.items.count) }
        options.blockRuns = cut.bands.mapValues(\.laterKeys)
        return options
    }

    static func bandKeys(_ layout: SidebarLayout) -> [SidebarRowKey] {
        layout.rows.filter { $0.section == band }.map(\.key)
    }

    /// Whether `key` is a block row's (the module's own `isBlock` is private to the file that reads it).
    static func isBlock(_ key: SidebarRowKey) -> Bool {
        if case .block = key { true } else { false }
    }

    // MARK: The same rows as with one block

    @Test func aBandWithItsGroupsAfterItsItemsLaysOutAsItDidWithOneBlockAtALongListsSize() {
        // 1,500 workspaces in 60 groups under two pinned groups and six pins.
        let pins = (0..<6).map { "pin-\($0)" }
        let groups = [Self.group("pg-a", members: 4), Self.group("pg-b", members: 3)]
        let sections = Self.sections(groups: groups, loose: 0, grouped: 60)
        let section = Self.layoutSection(pins)
        // Today: one entry under the section's id, and no runs.
        var today = SidebarLayoutOptions()
        today.blockHeights[Self.pinned] = 180
        let before = SidebarLayout.make(sections: sections, metrics: .standard, options: today)

        let cut = SidebarBandRuns.cut([section], orders: [Self.pinned: pins + ["pg-a", "pg-b"]], groups: [Self.pinned: ["pg-a", "pg-b"]])
        #expect(cut.sections == [Self.pinned: section])
        #expect(cut.bands.isEmpty)
        let after = SidebarLayout.make(sections: sections, metrics: .standard, options: Self.options(cut))
        #expect(Self.options(cut) == today)
        #expect(after.rows.count > 1_500)
        #expect(after.rows.map(\.key) == before.rows.map(\.key))
        #expect(after.rows.map(\.y) == before.rows.map(\.y))
        #expect(after.rows.map(\.height) == before.rows.map(\.height))
        #expect(after == before)
        #expect(Self.bandKeys(after).first == .block(Self.pinned))
        #expect(Self.bandKeys(after).filter(Self.isBlock).count == 1)
    }

    @Test func runsTheLayoutIsNotGivenChangeNoRow() {
        // An entry with no later run, and a run with no height (every item of it hidden or lifted): the same rows.
        let sections = Self.sections(groups: [Self.group("pg-a", members: 2)], loose: 4, grouped: 3)
        var today = SidebarLayoutOptions()
        today.blockHeights[Self.pinned] = 90
        let before = SidebarLayout.make(sections: sections, metrics: .standard, options: today)
        var none = today
        none.blockRuns[Self.pinned] = []
        var empty = today
        empty.blockRuns[Self.pinned] = [SidebarBandRuns.key(section: Self.pinned, after: "pg-a")]
        #expect(SidebarLayout.make(sections: sections, metrics: .standard, options: none).rows == before.rows)
        #expect(SidebarLayout.make(sections: sections, metrics: .standard, options: empty).rows == before.rows)
    }

    // MARK: Runs under their groups

    @Test func aRunDrawsUnderTheRowsOfTheGroupItFollows() throws {
        let (a, b) = (Self.group("pg-a", members: 2), Self.group("pg-b", members: 2))
        let sections = Self.sections(groups: [a, b])
        let cut = SidebarBandRuns.cut([Self.layoutSection(["p0", "p1", "p2", "p3"])],
                                      orders: [Self.pinned: ["p0", "pg-a", "p1", "p2", "pg-b", "p3"]], groups: [Self.pinned: ["pg-a", "pg-b"]])
        #expect(cut.bands[Self.pinned]?.runs.map(\.items) == [["p0"], ["p1", "p2"], ["p3"]])
        #expect(cut.sections["sec_pinned|after:pg-a"]?.items.map(\.id.rawValue) == ["p1", "p2"])
        #expect(cut.sections["sec_pinned|after:pg-a"]?.id == LayoutSectionID(Self.pinned))
        let layout = SidebarLayout.make(sections: sections, metrics: .standard, options: Self.options(cut))
        #expect(Self.bandKeys(layout) == [
            .block(Self.pinned),
            .group(a.id), .workspace(WorkspaceID("pg-a-w0")), .workspace(WorkspaceID("pg-a-w1")),
            .block("sec_pinned|after:pg-a"),
            .group(b.id), .workspace(WorkspaceID("pg-b-w0")), .workspace(WorkspaceID("pg-b-w1")),
            .block("sec_pinned|after:pg-b"),
        ])
        // Each row of the band follows the one above it by the row spacing: no row over another, no hole.
        let rows = layout.rows.filter { $0.section == Self.band }
        for (above, below) in zip(rows, rows.dropFirst()) {
            #expect(abs(below.y - (above.maxY + layout.rowSpacing)) < 0.01, "\(above.key) -> \(below.key)")
        }
        #expect(layout.row(for: .block("sec_pinned|after:pg-a"))?.height == 60)
        // A run is no node of its section: its row names the node it sits before, where a group dropped beside it goes.
        #expect(layout.row(for: .block("sec_pinned|after:pg-a"))?.siblingIndex == 1)
        #expect(layout.row(for: .block("sec_pinned|after:pg-b"))?.siblingIndex == 2)
        #expect(layout.row(for: .block(Self.pinned))?.siblingIndex == 0)
        // The list's first row follows the band's last run by the row spacing, as it follows a band's one block.
        let last = try #require(rows.last)
        let first = try #require(layout.rows.first { $0.section != Self.band })
        #expect(abs(first.y - (last.maxY + layout.rowSpacing)) < 0.01)
    }

    @Test func aRunWhoseGroupListsNoRowFollowsTheRunBeforeIt() {
        // `pg-a` lifted by a drag: its run joins the leading block, in the document's order.
        let (a, b) = (Self.group("pg-a", members: 2), Self.group("pg-b", members: 2))
        let cut = SidebarBandRuns.cut([Self.layoutSection(["p0", "p1", "p2"])],
                                      orders: [Self.pinned: ["p0", "pg-a", "p1", "pg-b", "p2"]], groups: [Self.pinned: ["pg-a", "pg-b"]])
        var options = Self.options(cut)
        options.excludedGroup = a.id
        let layout = SidebarLayout.make(sections: Self.sections(groups: [a, b]), metrics: .standard, options: options)
        #expect(Self.bandKeys(layout) == [
            .block(Self.pinned), .block("sec_pinned|after:pg-a"),
            .group(b.id), .workspace(WorkspaceID("pg-b-w0")), .workspace(WorkspaceID("pg-b-w1")),
            .block("sec_pinned|after:pg-b"),
        ])
        // Every group lifted or hidden: the runs still draw, as one band.
        var alone = Self.options(cut)
        alone.excludedGroup = b.id
        let one = SidebarLayout.make(sections: Self.sections(groups: [b]), metrics: .standard, options: alone)
        #expect(Self.bandKeys(one) == [.block(Self.pinned), .block("sec_pinned|after:pg-a"), .block("sec_pinned|after:pg-b")])
    }

    @Test func aFoldedBandShowsItsLeadingBlockAlone() {
        let a = Self.group("pg-a", members: 2)
        let cut = SidebarBandRuns.cut([Self.layoutSection(["p0", "p1"])], orders: [Self.pinned: ["p0", "pg-a", "p1"]], groups: [Self.pinned: ["pg-a"]])
        var options = Self.options(cut)
        options.collapsedDocSections = [Self.pinned]
        let layout = SidebarLayout.make(sections: Self.sections(groups: [a]), metrics: .standard, options: options)
        #expect(Self.bandKeys(layout) == [.block(Self.pinned)])
    }

    @Test func aBandThatLeadsWithAGroupDrawsItsItemsUnderIt() {
        // Nothing before the first group: the leading block has no height and draws no row.
        let a = Self.group("pg-a", members: 2)
        let cut = SidebarBandRuns.cut([Self.layoutSection(["p0", "p1"])], orders: [Self.pinned: ["pg-a", "p0", "p1"]], groups: [Self.pinned: ["pg-a"]])
        let layout = SidebarLayout.make(sections: Self.sections(groups: [a]), metrics: .standard, options: Self.options(cut))
        #expect(Self.bandKeys(layout) == [.group(a.id), .workspace(WorkspaceID("pg-a-w0")), .workspace(WorkspaceID("pg-a-w1")),
                                          .block("sec_pinned|after:pg-a")])
    }

    // MARK: The drop gap

    @Test func aDropRightAfterAGroupOpensItsGapAboveTheRunThatFollowsIt() throws {
        let (a, b) = (Self.group("pg-a", members: 2), Self.group("pg-b", members: 2))
        let cut = SidebarBandRuns.cut([Self.layoutSection(["p0", "p1"])], orders: [Self.pinned: ["p0", "pg-a", "p1", "pg-b"]], groups: [Self.pinned: ["pg-a", "pg-b"]])
        var options = Self.options(cut)
        options.gap = DropPosition(section: Self.band, index: 1)
        options.gapHeight = 28
        // Before `pg-b`: under the run that follows `pg-a`.
        let before = SidebarLayout.make(sections: Self.sections(groups: [a, b]), metrics: .standard, options: options)
        let run = try #require(before.row(for: .block("sec_pinned|after:pg-a")))
        let under = try #require(before.gapY)
        #expect(abs(under - (run.maxY + before.rowSpacing)) < 0.01)
        // Right after `pg-a`: under its last row, above its run.
        options.gapLeadsRuns = true
        let after = SidebarLayout.make(sections: Self.sections(groups: [a, b]), metrics: .standard, options: options)
        let member = try #require(after.row(for: .workspace(WorkspaceID("pg-a-w1"))))
        let above = try #require(after.gapY)
        #expect(abs(above - (member.maxY + after.rowSpacing)) < 0.01)
        let moved = try #require(after.row(for: .block("sec_pinned|after:pg-a")))
        #expect(above + 28 < moved.y)
        // The same rows either way, in the same order.
        #expect(after.rows.map(\.key) == before.rows.map(\.key))
    }
}
