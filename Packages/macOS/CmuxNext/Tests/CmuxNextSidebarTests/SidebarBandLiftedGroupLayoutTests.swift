import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A group lifted from a band that mixes groups and pinned workspaces leaves the band's other rows where they are.
/// The lift's base is the band laid out without the group (`SidebarLayoutOptions.excludedGroup`): the rows above
/// the group keep their place, the rows under it rise by the group's own slot, and no row changes its order. A run
/// of pinned workspaces is keyed by the group it follows; with that group lifted the run drew under the band's
/// leading block, above a group that stands before the lifted one, so every row of the band changed place at the
/// lift and went back at the release.
struct SidebarBandLiftedGroupLayoutTests {
    typealias Band = SidebarBandOrderLayoutTests

    /// Two groups and two pinned workspaces: the band's rows in the document's order, in every order below.
    static let ids = ["pg-a", "pg-b", "p0", "p1"]

    /// Every order of `ids`.
    static func orders(_ ids: [String]) -> [[String]] {
        guard ids.count > 1 else { return [ids] }
        return ids.indices.flatMap { index -> [[String]] in
            var rest = ids
            let head = rest.remove(at: index)
            return orders(rest).map { [head] + $0 }
        }
    }

    /// `pg-a` open with two members, `pg-b` folded.
    static func group(_ id: String) -> SidebarGroup {
        var group = Band.group(id, members: 2)
        group.isCollapsed = id == "pg-b"
        return group
    }

    /// The options the list gives the layout for the band in `order`: its runs as the list cuts them, and with
    /// `lines` each run cut into lines, as the list draws a band while a group is dragged.
    static func options(order: [String], lines: Bool) -> SidebarLayoutOptions {
        let pins = order.filter { !$0.hasPrefix("pg-") }
        let groups = Set(order.filter { $0.hasPrefix("pg-") })
        let cut = SidebarBandRuns.cut([Band.layoutSection(pins)], orders: [Band.pinned: order], groups: [Band.pinned: groups])
        guard lines else { return Band.options(cut) }
        let band = (cut.bands[Band.pinned] ?? SidebarBandRuns(section: Band.pinned, items: pins, groups: [], order: [])).lined
        var options = SidebarLayoutOptions()
        for run in band.runs where !run.items.isEmpty { options.blockHeights[run.key] = 30 * CGFloat(run.items.count) }
        options.blockRuns[Band.pinned] = band.laterKeys
        return options
    }

    @Test(arguments: [false, true])
    func aGroupLiftedFromAnyPlaceOfAMixedBandLeavesItsOtherRowsInTheirOrderAndPlaces(lines: Bool) throws {
        var lifts = 0
        for order in Self.orders(Self.ids) {
            let groups = order.filter { $0.hasPrefix("pg-") }.map(Self.group)
            let sections = Band.sections(groups: groups)
            let options = Self.options(order: order, lines: lines)
            let whole = SidebarLayout.make(sections: sections, metrics: .standard, options: options)
            let band = whole.rows.filter { $0.section == Band.band }
            for group in groups {
                lifts += 1
                let name = "\(order) lifting \(group.id.rawValue)\(lines ? ", in lines" : "")"
                let own = Set([SidebarRowKey.group(group.id)] + group.workspaces.map { SidebarRowKey.workspace($0.id) })
                var lifting = options
                lifting.excludedGroup = group.id
                let lifted = SidebarLayout.make(sections: sections, metrics: .standard, options: lifting)
                // The band's other rows, in the order they had.
                let kept = band.filter { !own.contains($0.key) }
                guard Band.bandKeys(lifted) == kept.map(\.key) else {
                    Issue.record("\(name): the band draws \(Band.bandKeys(lifted)), not \(kept.map(\.key))")
                    continue
                }
                // The rows above the group stay; the rows under it rise by the group's slot (its rows and a row gap).
                let header = try #require(whole.row(for: .group(group.id)), "\(name)")
                let slot = (kept.first { $0.y > header.y }?.y ?? header.y) - header.y
                for row in kept {
                    let now = try #require(lifted.row(for: row.key), "\(name): \(row.key)")
                    let place = row.y < header.y ? row.y : row.y - slot
                    #expect(abs(now.y - place) < 0.01, "\(name): \(row.key) at \(now.y), not \(place)")
                    #expect(now.height == row.height, "\(name): \(row.key)")
                }
            }
        }
        #expect(lifts == 48)
    }

    @Test func theSecondGroupLiftedFromABandThatEndsInPinnedWorkspacesLeavesTheFirstGroupAboveThem() {
        // The reported band: a group, a second group, then two pinned workspaces. The second group is lifted: the
        // first one stays on top and the pinned workspaces follow it, each in its own line.
        let order = ["pg-a", "pg-b", "p0", "p1"]
        var options = Self.options(order: order, lines: true)
        options.excludedGroup = GroupID("pg-b")
        let sections = Band.sections(groups: [Self.group("pg-a"), Self.group("pg-b")])
        let lifted = SidebarLayout.make(sections: sections, metrics: .standard, options: options)
        #expect(Band.bandKeys(lifted) == [
            .group(GroupID("pg-a")), .workspace(WorkspaceID("pg-a-w0")), .workspace(WorkspaceID("pg-a-w1")),
            .block(SidebarBandRuns.key(section: Band.pinned, after: "pg-b")),
            .block(SidebarBandRuns.lineKey(section: Band.pinned, item: "p1")),
        ])
        // The runs sit before no node of the band: a group dropped beside them goes after the first group.
        #expect(lifted.row(for: .block(SidebarBandRuns.key(section: Band.pinned, after: "pg-b")))?.siblingIndex == 1)
    }
}
