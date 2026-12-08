@testable import CmuxNextSidebar
import Foundation
import Testing

/// hang-watch f06f1d232a (a fleet host NIGHTLY b38d70c, 2026-11-30 11:37Z 3.572 s and 11:40Z 3.006 s): the main thread sat
/// in `madvise` under CEF's PartitionAlloc, called from an array regrowth in `SidebarSection.filter`, which every
/// sidebar pass (`SidebarBridge.sections`) runs. The filter copied every group and node of the tree each pass, even
/// when the window lists every workspace it is given. Now that case returns the same storage (no allocation), and a
/// window that lists fewer rebuilds only the sections that lose a row, with the same result as before.
@MainActor @Suite(.serialized) struct SidebarMembershipFilterCostTests {
    /// The filter as it was before this fix (cmux 5c2cd43d117), the reference for equality and the cost baseline.
    static func before(_ sections: [SidebarSection], members: Set<String>) -> [SidebarSection] {
        let groups = sections.flatMap(\.nodes).compactMap { node -> SidebarGroup? in if case let .group(group) = node { group } else { nil } }
        func holding(_ holds: (SidebarGroup) -> Bool) -> Set<GroupID> {
            let parents = Dictionary(groups.map { ($0.id, $0.parent) }, uniquingKeysWith: { first, _ in first })
            var result = Set<GroupID>()
            for group in groups where holds(group) {
                var id: GroupID? = group.id
                while let current = id, result.insert(current).inserted { id = parents[current] ?? nil }
            }
            return result
        }
        let anywhere = holding { !$0.workspaces.isEmpty }
        let here = holding { $0.workspaces.contains { members.contains($0.id.rawValue) } }
        return sections.map { section in
            var section = section
            section.nodes = section.nodes.compactMap { node in
                switch node {
                case let .workspace(workspace):
                    return members.contains(workspace.id.rawValue) ? node : nil
                case var .group(group):
                    guard here.contains(group.id) || !anywhere.contains(group.id) else { return nil }
                    group.workspaces.removeAll { !members.contains($0.id.rawValue) }
                    return .group(group)
                case .item:
                    return node
                }
            }
            return section
        }
    }

    /// `count` workspaces across two machine sections: loose rows, groups of up to 8, nested groups, empty groups
    /// and link items, so every branch of the filter is taken.
    static func sections(_ count: Int, seed: UInt64) -> [SidebarSection] {
        var rng = FilterRNG(seed)
        var nodes: [[SidebarNode]] = [[], []]
        var next = 0
        var lastGroup: [GroupID?] = [nil, nil]
        while next < count {
            let s = Int(rng.next() % 2)
            switch rng.next() % 6 {
            case 0, 1:
                nodes[s].append(.workspace(SidebarWorkspace(id: WorkspaceID("w-\(next)"), title: "w\(next)")))
                next += 1
            case 2:
                nodes[s].append(.group(SidebarGroup(id: GroupID("g-empty-\(next)-\(nodes[s].count)"), name: "e", color: .green, workspaces: [])))
            case 3:
                nodes[s].append(.item(SidebarListItem(id: "i-\(next)-\(nodes[s].count)", ref: .url("https://example.com"), title: "x")))
            default:
                let end = min(count, next + 1 + Int(rng.next() % 8))
                var group = SidebarGroup(id: GroupID("g-\(next)"), name: "g\(next)", color: .green,
                                         workspaces: (next..<end).map { SidebarWorkspace(id: WorkspaceID("w-\($0)"), title: "w\($0)") })
                if rng.next() % 3 == 0, let parent = lastGroup[s] { group.parent = parent }
                lastGroup[s] = group.id
                nodes[s].append(.group(group))
                next = end
            }
        }
        let machines = [SidebarMachine(id: .local, name: "This Mac", kind: .local),
                        SidebarMachine(id: MachineID("other"), name: "Other", kind: .ssh)]
        return zip(machines, nodes).map { SidebarSection(kind: .machine($0), nodes: $1) }
    }

    static func every(_ sections: [SidebarSection]) -> Set<String> {
        Set(sections.flatMap(\.workspaces).map(\.id.rawValue))
    }

    static func microseconds(_ runs: Int, _ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<runs { body() }
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1000 / Double(runs)
    }

    /// The same rows as before for every window: all members, none, and random subsets.
    @Test func filterKeepsWhatTheOldFilterKept() {
        for seed in UInt64(1)...40 {
            let sections = Self.sections(Int(20 + seed * 7), seed: seed)
            let all = Self.every(sections)
            var rng = FilterRNG(seed &* 31)
            let subsets: [Set<String>] = [all, [], all.filter { _ in rng.next() % 2 == 0 }, all.filter { _ in rng.next() % 10 == 0 },
                                          all.filter { _ in rng.next() % 10 != 0 }]
            for members in subsets {
                #expect(SidebarSection.filter(sections, members: members) == Self.before(sections, members: members),
                        "seed \(seed), \(members.count) of \(all.count) members")
            }
        }
    }

    /// A window that lists every workspace it is given gets the same storage back: the pass allocates nothing.
    @Test func everyMemberReturnsTheSameStorage() {
        let sections = Self.sections(2000, seed: 3)
        let filtered = SidebarSection.filter(sections, members: Self.every(sections))
        let same = sections.withUnsafeBufferPointer { a in filtered.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
        #expect(same, "filter copied the sections when every workspace is a member")
        #expect(!SidebarSection.lists(sections, outside: Self.every(sections)))
    }

    /// The node arrays of `result` that are not `sections`' own storage (a section the pass built again), and the
    /// workspace rows of `result` that are not copies of a row of `sections` (a row the pass made again).
    static func rebuilt(_ sections: [SidebarSection], _ result: [SidebarSection]) -> (arrays: Int, rows: Int) {
        var source: [WorkspaceID: SidebarWorkspace] = [:], nodes: [SectionID: [SidebarNode]] = [:]
        for section in sections {
            nodes[section.id] = section.nodes
            for row in section.nodes.flatMap(\.workspaces) where source[row.id] == nil { source[row.id] = row }
        }
        var arrays = 0, rows = 0
        for section in result {
            if nodes[section.id].map({ $0.sharesStorage(with: section.nodes) }) != true { arrays += 1 }
            for row in section.nodes.flatMap(\.workspaces) where source[row.id]?.isSameCopy(as: row) != true { rows += 1 }
        }
        return (arrays, rows)
    }

    /// Before/after in one harness, 11,000 rows: every member (one window) and nine in ten (two windows), by the work
    /// done. The old filter built every section's nodes again for every member; the pass builds none and makes no row
    /// again in either case. The times are printed, not asserted: with a row's fields in shared storage a copy of a
    /// row is one reference, so the old filter's copies are no longer the cost they were (a ratio of the two times
    /// held only while copying a row was expensive).
    @Test func filterCostBeforeAndAfter() {
        let sections = Self.sections(11000, seed: 5)
        let all = Self.every(sections)
        var rng = FilterRNG(9)
        let most = all.filter { _ in rng.next() % 10 != 0 }
        for members in [all, most] { _ = Self.before(sections, members: members); _ = SidebarSection.filter(sections, members: members) }
        let runs = 20
        let oldAll = Self.microseconds(runs) { _ = Self.before(sections, members: all) }
        let newAll = Self.microseconds(runs) { _ = SidebarSection.filter(sections, members: all) }
        let oldMost = Self.microseconds(runs) { _ = Self.before(sections, members: most) }
        let newMost = Self.microseconds(runs) { _ = SidebarSection.filter(sections, members: most) }
        let before = Self.rebuilt(sections, Self.before(sections, members: all))
        let after = Self.rebuilt(sections, SidebarSection.filter(sections, members: all))
        let afterMost = Self.rebuilt(sections, SidebarSection.filter(sections, members: most))
        print("filter-cost rows=11000 every-member before_us=\(Int(oldAll)) after_us=\(Int(newAll)) nine-in-ten before_us=\(Int(oldMost)) after_us=\(Int(newMost)) "
            + "every-member sections_rebuilt before=\(before.arrays) after=\(after.arrays) rows_made_again after=\(after.rows) nine-in-ten rows_made_again=\(afterMost.rows)")
        #expect(before.arrays > 0, "fixture: the old filter rebuilt no section")
        #expect(after.arrays == 0 && after.rows == 0, "every member: \(after.arrays) sections rebuilt, \(after.rows) rows made again")
        #expect(afterMost.rows == 0, "nine in ten: \(afterMost.rows) rows made again")
    }
}

struct FilterRNG {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}
