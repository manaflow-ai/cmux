@testable import CmuxNextSidebar
import Testing

@Suite struct SidebarDocProjectionCacheTests {
    private let a = SidebarDocWorkspaceRef(sessionID: "one", workspaceID: "a")
    private let b = SidebarDocWorkspaceRef(sessionID: "two", workspaceID: "a")
    private let c = SidebarDocWorkspaceRef(sessionID: "one", workspaceID: "c")
    private let d = SidebarDocWorkspaceRef(sessionID: "two", workspaceID: "d")

    private func projection(placed: [SidebarDocWorkspaceRef]) -> SidebarDocProjection {
        let wire = SidebarDocWire.Projection(
            sections: [], machines: [:],
            items: placed.enumerated().map { .init(ref: $0.element, item: "item-\($0.offset)") },
            machineSections: [:], machineOrder: [], unplaced: [], bandGroups: [],
            hostGroups: [], archived: [], groupSorts: [:], pinnedInGroup: []
        )
        return SidebarDocProjection(wire: wire, revision: 7)
    }

    @Test func fullyPlacedReordersPreserveSetAndVersionChecks() {
        let cache = SidebarDocProjectionCache(version: 7, live: [a, b, c], projection: projection(placed: [a, b, c]))
        #expect(cache.answers(version: 7, live: [c, a, b]))
        #expect(!cache.answers(version: 8, live: [c, a, b]))
        #expect(!cache.answers(version: 7, live: [c, a, d]))
        #expect(!cache.answers(version: 7, live: [c, a, a]))
        #expect(!cache.answers(version: 7, live: [a, b]))
    }

    @Test func partiallyPlacedRowsKeepTheirRelativeOrder() {
        let cache = SidebarDocProjectionCache(version: 7, live: [a, b, c, d], projection: projection(placed: [a, b]))
        #expect(cache.answers(version: 7, live: [b, c, a, d]))
        #expect(!cache.answers(version: 7, live: [b, d, a, c]))
    }

    @Test func cacheMatchesTheExistingPredicateIncludingDuplicateRefs() {
        let refs = [a, b, c]
        var arrays: [[SidebarDocWorkspaceRef]] = [[]]
        for count in 1...3 {
            let shorter = arrays.filter { $0.count == count - 1 }
            arrays += shorter.flatMap { prefix in refs.map { prefix + [$0] } }
        }
        for mask in 0..<8 {
            let placed = refs.enumerated().compactMap { offset, ref in mask & (1 << offset) != 0 ? ref : nil }
            let projected = projection(placed: placed)
            for original in arrays {
                let cache = SidebarDocProjectionCache(version: 7, live: original, projection: projected)
                for candidate in arrays {
                    let expected = candidate.count == original.count && Set(candidate) == Set(original)
                        && candidate.filter { projected.items[$0] == nil } == original.filter { projected.items[$0] == nil }
                    #expect(cache.answers(version: 7, live: candidate) == expected)
                }
            }
        }
    }
}
