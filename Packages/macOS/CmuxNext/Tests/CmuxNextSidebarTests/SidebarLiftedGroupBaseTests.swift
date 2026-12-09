import CoreGraphics
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A group drag's base (the list without the dragged group) is the shown layout with the group's rows taken out
/// (`SidebarLayout.lifting`). It was a layout of every row of the list at each lift: 2,349 rows laid out to lift a
/// group of 5 from a list of 2,356 (user, 2026-12-08: "an open wrokpascse group (Espeically a large one) takes
/// considerably logner fo rintial darg movement").
///
/// For each list and each group that draws in it: the spliced base is the layout `make` lays out with the group
/// excluded (rows, frames, node counts, height), its key lookups agree with its rows, and no row's content was made
/// for it; or the splice says it cannot (nil), and the list lays out as before. Prints `LIFTED-GROUP-BASE` lines.
@MainActor @Suite struct SidebarLiftedGroupBaseTests {
    typealias Shapes = SidebarDragLookSpliceTests
    static let metrics = SidebarLayoutMetrics.standard

    /// Every group `sections` list, subgroups too, in their order.
    static func groups(_ sections: [SidebarSection]) -> [GroupID] {
        sections.flatMap { section in
            section.nodes.compactMap { node -> GroupID? in
                if case let .group(group) = node { group.id } else { nil }
            }
        }
    }

    /// Lifts each group of one list that draws a row there (`every`: one group in that many, for a long list). Where
    /// the base is spliced it must be the layout `make` lays out with the group excluded. Returns the groups whose
    /// base was spliced and the ones the list lays out for.
    static func check(_ name: String, _ sections: [SidebarSection], options o: SidebarLayoutOptions,
                      every: Int = 1) -> (spliced: [String], laidOut: [String]) {
        let full = SidebarLayout.make(sections: sections, metrics: metrics, options: o)
        var spliced: [String] = [], laidOut: [String] = []
        for (n, group) in groups(sections).enumerated() where n % every == 0 {
            // A group under a collapsed one draws no row: nothing of it can be pressed.
            guard let head = full.groupRow(group) else { continue }
            let id = group.rawValue
            var without = o
            without.excludedGroup = group
            let expected = SidebarLayout.make(sections: sections, metrics: metrics, options: without)
            let contents = o.rowContents.makes
            guard let base = full.lifting(group, headed: head.key, from: sections, options: o) else {
                laidOut.append(id)
                continue
            }
            spliced.append(id)
            #expect(o.rowContents.makes == contents, "\(name), \(id): the splice made a row's content")
            #expect(base.rows.map(\.key) == expected.rows.map(\.key), "\(name), \(id): not the rows of a full layout")
            for (got, want) in zip(base.rows, expected.rows).filter({ $0.0 != $0.1 }).prefix(4) {
                Issue.record("""
                \(name), \(id): row \(got.key) y \(got.y) for \(want.y), node \(got.siblingIndex) for \(want.siblingIndex), \
                parent \(String(describing: got.parentIndex)) for \(String(describing: want.parentIndex)), \
                count \(got.childCount) for \(want.childCount)
                """)
            }
            #expect(base.totalHeight == expected.totalHeight, "\(name), \(id): height \(base.totalHeight) for \(expected.totalHeight)")
            #expect(base == expected, "\(name), \(id): not the layout a full layout makes")
            // The spliced layout's key lookups agree with its rows, and the lifted row has none.
            for (i, row) in base.rows.enumerated() where base.position(of: row.key) != i {
                Issue.record("\(name), \(id): \(row.key) indexed at \(String(describing: base.position(of: row.key))), drawn at \(i)")
            }
            #expect(base.position(of: head.key) == nil, "\(name), \(id): the lifted row is still listed")
        }
        return (spliced, laidOut)
    }

    static func machineSection(_ id: String, _ nodes: [SidebarNode]) -> SidebarSection {
        SidebarSection(kind: .machine(SidebarMachine(id: MachineID(id), name: id, kind: .ssh)), nodes: nodes)
    }

    /// A list of about `count` rows in one machine section: loose workspaces, groups of none to six members (open or
    /// collapsed, some with a subgroup right after them); the same list for the same seed.
    static func randomNodes(_ count: Int, seed: UInt64) -> [SidebarNode] {
        var random = SidebarDragWindowLists.Seeded(state: seed)
        var nodes: [SidebarNode] = []
        var made = 0
        while made < count {
            defer { made += 1 }
            let id = "r\(seed)-\(made)"
            if Int.random(in: 0..<3, using: &random) == 0 {
                nodes.append(.workspace(Shapes.ws(id)))
                continue
            }
            let members = Int.random(in: 0...6, using: &random)
            let collapsed = Int.random(in: 0..<5, using: &random) == 0
            nodes.append(.group(Shapes.group("g-\(id)", (0..<members).map { Shapes.ws("\(id)-\($0)") }, collapsed: collapsed)))
            if Int.random(in: 0..<4, using: &random) == 0 {
                let under = Int.random(in: 1...3, using: &random)
                nodes.append(.group(Shapes.group("g-\(id)-c", (0..<under).map { Shapes.ws("\(id)-c\($0)") }, parent: "g-\(id)", depth: 1)))
            }
            made += members
        }
        return nodes
    }

    /// The drag harnesses' list shapes: nested and collapsed groups, a group drawn as its one row, items, folds,
    /// a pinned section. Every shape splices; the two plain ones for every group.
    @Test func everyGroupOfEveryShapeLiftsAsAFullLayoutWithoutIt() {
        for (name, sections, active) in Shapes.shapes() {
            let (spliced, laidOut) = Self.check(name, sections, options: Shapes.lookOptions(active: active))
            print("LIFTED-GROUP-BASE shape=\"\(name)\" spliced=\(spliced) laid out=\(laidOut)")
            #expect(!spliced.isEmpty, "\(name): no group's base was spliced")
            if name == "groups of 10" || name == "loose rows" { #expect(laidOut.isEmpty, "\(name): laid out for \(laidOut)") }
        }
    }

    /// Lists of loose rows, groups and subgroups at three sizes: every group that draws splices, in a list of 4,000
    /// rows as in one of 40 (there, one group in 40 is lifted: each lift is compared with a full layout).
    @Test(arguments: [40, 400, 4000]) func everyGroupOfARandomListSplices(rows: Int) {
        for seed in [UInt64(3), 11] {
            let sections = [Shapes.machineSection(Self.randomNodes(rows, seed: seed))]
            let (spliced, laidOut) = Self.check("random \(rows)/\(seed)", sections, options: Shapes.lookOptions(active: nil),
                                                every: max(1, rows / 100))
            print("LIFTED-GROUP-BASE random rows=\(rows) seed=\(seed) spliced=\(spliced.count) laid out=\(laidOut.count)")
            #expect(!spliced.isEmpty && laidOut.isEmpty, "rows \(rows), seed \(seed): laid out for \(laidOut)")
        }
    }

    /// Under the session tree a session draws under the session that started it, so a later node's row can stand
    /// above the group: it counts one node fewer too.
    @Test func aLaterNodeDrawnAboveTheGroupCountsOneNodeFewer() throws {
        let nodes: [SidebarNode] = [.workspace(Shapes.ws("ta")), .group(Shapes.group("tg", [Shapes.ws("tg0"), Shapes.ws("tg1")])),
                                    .workspace(Shapes.ws("tb")), .workspace(Shapes.ws("tc"))]
        var o = Shapes.lookOptions(active: nil)
        o.sessionTree = SidebarSessionTreeState(parents: [WorkspaceID("tb"): WorkspaceID("ta")])
        let sections = [Shapes.machineSection(nodes)]
        let full = SidebarLayout.make(sections: sections, metrics: Self.metrics, options: o)
        let child = try #require(full.position(of: .workspace(WorkspaceID("tb"))))
        let header = try #require(full.position(of: .group(GroupID("tg"))))
        try #require(child < header, "the started session does not draw above the group: the test's list is wrong")
        let (spliced, _) = Self.check("session tree", sections, options: o)
        #expect(spliced == ["tg"])
        let base = try #require(full.lifting(GroupID("tg"), headed: .group(GroupID("tg")), from: sections, options: o))
        #expect(base.row(for: .workspace(WorkspaceID("tb")))?.siblingIndex == 1, "the row above the group kept its old node index")
        #expect(base.row(for: .workspace(WorkspaceID("tc")))?.siblingIndex == 2)
    }

    /// Two computers under their own headers: the group's section counts one node fewer on its header, and the other
    /// computer's rows only move up.
    @Test func aSectionsHeaderCountsTheNodesThatLeft() throws {
        let first: [SidebarNode] = [.workspace(Shapes.ws("ha")), .group(Shapes.group("hg", [Shapes.ws("hg0"), Shapes.ws("hg1")])),
                                    .group(Shapes.group("hg-c", [Shapes.ws("hc0")], parent: "hg", depth: 1)), .workspace(Shapes.ws("hb"))]
        let second: [SidebarNode] = [.workspace(Shapes.ws("hx")), .group(Shapes.group("hy", [Shapes.ws("hy0")])), .workspace(Shapes.ws("hz"))]
        let sections = [Self.machineSection("one", first), Self.machineSection("two", second)]
        for flat in [false, true] {
            var o = Shapes.lookOptions(active: nil)
            o.flattensMachines = flat
            let (spliced, laidOut) = Self.check(flat ? "one list" : "by computer", sections, options: o)
            #expect(spliced == ["hg", "hg-c", "hy"] && laidOut.isEmpty, "flat \(flat): spliced \(spliced), laid out for \(laidOut)")
            guard !flat else { continue }
            let full = SidebarLayout.make(sections: sections, metrics: Self.metrics, options: o)
            let header = SidebarRowKey.section(sections[0].id)
            let before = try #require(full.row(for: header)).childCount
            let base = try #require(full.lifting(GroupID("hg"), headed: .group(GroupID("hg")), from: sections, options: o))
            #expect(base.row(for: header)?.childCount == before - 2, "the header does not count the group and its subgroup out")
        }
    }

    /// A band whose groups follow its block (no run between them) splices; one with a run under a group lays out,
    /// since the run of a lifted group follows the group before it.
    @Test func aBandSplicesOnlyWithNoRunBetweenItsGroups() {
        let band = "sec_pinned"
        let groups = [Shapes.group("ba", [Shapes.ws("ba0"), Shapes.ws("ba1")]), Shapes.group("bb", [Shapes.ws("bb0")])]
        let sections = [SidebarSection(kind: .custom(SidebarCustomSection(id: band, region: .top)), nodes: groups.map { .group($0) }),
                        Shapes.machineSection([.workspace(Shapes.ws("bl0")), .workspace(Shapes.ws("bl1"))])]
        var o = Shapes.lookOptions(active: nil)
        o.blockHeights[band] = 90
        let oneBlock = Self.check("band, one block", sections, options: o)
        #expect(oneBlock.spliced == ["ba", "bb"] && oneBlock.laidOut.isEmpty, "one block: laid out for \(oneBlock.laidOut)")
        let run = SidebarBandRuns.key(section: band, after: "ba")
        o.blockRuns[band] = [run]
        o.blockHeights[run] = 30
        let runs = Self.check("band, runs", sections, options: o)
        #expect(runs.spliced.isEmpty && runs.laidOut == ["ba", "bb"], "runs: spliced \(runs.spliced)")
    }

    /// What the splice does not take: the list lays out, as it did.
    @Test func aListTheSpliceCannotTakeLaysOut() {
        let pair: [SidebarNode] = [.workspace(Shapes.ws("na")), .group(Shapes.group("ng", [Shapes.ws("ng0"), Shapes.ws("ng1")])),
                                   .workspace(Shapes.ws("nb"))]
        // The groups the list lays out for, with none spliced.
        func refused(_ name: String, _ sections: [SidebarSection], _ change: (inout SidebarLayoutOptions) -> Void) -> [String] {
            var o = Shapes.lookOptions(active: nil)
            change(&o)
            let lifts = Self.check(name, sections, options: o)
            #expect(lifts.spliced.isEmpty, "\(name): spliced \(lifts.spliced)")
            return lifts.laidOut
        }
        let list = [Shapes.machineSection(pair)]
        let filter = refused("filter", list) { $0.filterMatches = [WorkspaceID("ng0"), WorkspaceID("na")] }
        #expect(filter == ["ng"])
        let byFolder = refused("by folder", list) { $0.grouping.by = .folder }
        #expect(byFolder == ["ng"])
        let limit = refused("row limit", list) { $0.rowLimit = 1 }
        #expect(limit == ["ng"])
        // The group is all its section lists: without it the section draws another way (here: not at all).
        let only = SidebarSection(kind: .custom(SidebarCustomSection(id: "sec_alone", region: .top)),
                                  nodes: [.group(Shapes.group("ag", [Shapes.ws("ag0"), Shapes.ws("ag1")]))])
        let under = Shapes.machineSection([.workspace(Shapes.ws("aw0")), .workspace(Shapes.ws("aw1"))])
        let alone = refused("alone in its section", [only, under]) { _ in }
        #expect(alone == ["ag"])
        // A subgroup listed past another node: its rows are not the rows right under its group's. The subgroup's own
        // lift takes only its rows out.
        let apart: [SidebarNode] = [.group(Shapes.group("pg", [Shapes.ws("pg0")])), .workspace(Shapes.ws("pw")),
                                    .group(Shapes.group("pg-c", [Shapes.ws("pc0"), Shapes.ws("pc1")], parent: "pg", depth: 1))]
        let lifts = Self.check("subgroup apart", [Shapes.machineSection(apart)], options: Shapes.lookOptions(active: nil))
        #expect(lifts.laidOut == ["pg"] && lifts.spliced == ["pg-c"], "laid out for \(lifts.laidOut), spliced \(lifts.spliced)")
    }
}
