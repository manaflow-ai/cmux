@testable import CmuxNextSidebar
import Foundation
import Testing

/// hang-watch b802606168 (2026-11-30 11:36Z 2.507 s and 11:39Z 2.709 s): the main thread sat in `memmove` under an
/// array regrowth of `[SidebarGroup]` in the sidebar pass. `filter` was fixed in cmux#69781; `hiding` and `pinnedFirst`
/// run in the same pass and had the same shape: they rebuilt (or flattened) every section and group each pass even
/// when they dropped nothing. Now that case returns the same storage, with the same result as before.
@MainActor @Suite(.serialized) struct SidebarHidingPinnedCostTests {
    /// `hiding` as it was before this fix, the reference for equality and the cost baseline.
    static func hidingBefore(_ sections: [SidebarSection], hidden: Set<String>) -> [SidebarSection] {
        guard !hidden.isEmpty else { return sections }
        return sections.map { section in
            var section = section
            section.nodes = section.nodes.compactMap { node in
                switch node {
                case let .workspace(workspace):
                    return hidden.contains(workspace.id.rawValue) ? nil : node
                case var .group(group):
                    group.workspaces.removeAll { hidden.contains($0.id.rawValue) }
                    return .group(group)
                case .item:
                    return node
                }
            }
            return section
        }
    }

    /// `pinnedFirst`'s no-pin check as it was before this fix: flatten every row, then filter.
    static func pinnedCheckBefore(_ sections: [SidebarSection], pinned: Set<String>) -> Bool {
        !sections.map(\.pinnedGroupsFirst).flatMap(\.workspaces).filter { pinned.contains($0.id.rawValue) }.isEmpty
    }

    static func sameStorage(_ a: [SidebarSection], _ b: [SidebarSection]) -> Bool {
        a.withUnsafeBufferPointer { x in b.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress } }
    }

    /// The same rows as before for every hidden set: none, rows of another window, and random subsets.
    @Test func hidingKeepsWhatTheOldHidingKept() {
        for seed in UInt64(1)...40 {
            let sections = SidebarMembershipFilterCostTests.sections(Int(20 + seed * 7), seed: seed)
            let all = SidebarMembershipFilterCostTests.every(sections)
            var rng = FilterRNG(seed &* 17)
            let elsewhere: Set<String> = ["other-window-a", "other-window-b"]
            let sets: [Set<String>] = [[], elsewhere, all, all.filter { _ in rng.next() % 10 == 0 }, all.filter { _ in rng.next() % 2 == 0 }]
            for hidden in sets {
                #expect(SidebarSection.hiding(sections, workspaces: hidden) == Self.hidingBefore(sections, hidden: hidden),
                        "seed \(seed), \(hidden.count) hidden")
            }
        }
    }

    /// Pinning the same rows as before: none, ids from elsewhere, and random subsets.
    @Test func pinnedFirstKeepsItsOrder() {
        for seed in UInt64(1)...20 {
            let sections = SidebarMembershipFilterCostTests.sections(Int(20 + seed * 7), seed: seed)
            let all = SidebarMembershipFilterCostTests.every(sections)
            var rng = FilterRNG(seed &* 23)
            for pinned in [[], ["elsewhere"], all.filter { _ in rng.next() % 10 == 0 }] as [Set<String>] {
                let after = SidebarSection.pinnedFirst(sections, pinned: pinned)
                #expect(after.contains { $0.id == .pinned } == Self.pinnedCheckBefore(sections, pinned: pinned))
                #expect(Set(after.flatMap(\.workspaces).map(\.id.rawValue)) == all)
            }
        }
    }

    /// Hiding only rows these sections do not list gets the same storage back: the pass allocates nothing.
    @Test func hidingNothingHereReturnsTheSameStorage() {
        let sections = SidebarMembershipFilterCostTests.sections(2000, seed: 3)
        #expect(Self.sameStorage(sections, SidebarSection.hiding(sections, workspaces: ["other-window-a"])))
    }

    /// Before/after in one harness, 11,000 rows, hiding rows of another window (nothing here), by the work done: the
    /// old hiding built every section's nodes again, the pass builds none and makes no row again; `pinnedFirst` with no
    /// pin here hands the same storage back. The times are printed, not asserted (as `filterCostBeforeAndAfter`: a ratio
    /// against the old copies held only while copying a row was expensive).
    @Test func hidingAndPinnedCostBeforeAndAfter() {
        let sections = SidebarMembershipFilterCostTests.sections(11000, seed: 5)
        let elsewhere: Set<String> = Set((0..<16).map { "other-window-\($0)" })
        _ = Self.hidingBefore(sections, hidden: elsewhere); _ = SidebarSection.hiding(sections, workspaces: elsewhere)
        let runs = 20
        let us = SidebarMembershipFilterCostTests.microseconds
        let oldHide = us(runs) { _ = Self.hidingBefore(sections, hidden: elsewhere) }
        let newHide = us(runs) { _ = SidebarSection.hiding(sections, workspaces: elsewhere) }
        let oldPin = us(runs) { _ = Self.pinnedCheckBefore(sections, pinned: elsewhere) }
        let newPin = us(runs) { _ = SidebarSection.pinnedFirst(sections, pinned: elsewhere) }
        let rebuilt = SidebarMembershipFilterCostTests.rebuilt
        let before = rebuilt(sections, Self.hidingBefore(sections, hidden: elsewhere))
        let after = rebuilt(sections, SidebarSection.hiding(sections, workspaces: elsewhere))
        let pinned = rebuilt(sections, SidebarSection.pinnedFirst(sections, pinned: elsewhere))
        print("hiding-cost rows=11000 hide-elsewhere before_us=\(Int(oldHide)) after_us=\(Int(newHide)) pin-none before_us=\(Int(oldPin)) after_us=\(Int(newPin)) "
            + "sections_rebuilt before=\(before.arrays) after=\(after.arrays) pinned=\(pinned.arrays)")
        #expect(before.arrays > 0, "fixture: the old hiding rebuilt no section")
        #expect(after.arrays == 0 && after.rows == 0, "hiding: \(after.arrays) sections rebuilt, \(after.rows) rows made again")
        #expect(pinned.arrays == 0 && pinned.rows == 0, "pinnedFirst: \(pinned.arrays) sections rebuilt, \(pinned.rows) rows made again")
    }
}
