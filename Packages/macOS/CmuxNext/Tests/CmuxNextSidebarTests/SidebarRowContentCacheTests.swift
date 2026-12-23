import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// Leo, 2026-11-29: "cmux is chugging rn". A relayout of the list for one changed row makes that row's content again, not
/// every row's: his 649-machine NIGHTLY spent half of each list layout asking Rust for every row's lines.
struct SidebarRowContentCacheTests {
    private static func sections(_ count: Int, changing changed: Int? = nil) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let rows = (0..<count).map { index in
            SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("rc-\(index)"), title: index == changed ? "renamed \(index)" : "workspace \(index)"))
        }
        return [SidebarSection(kind: .machine(machine), nodes: rows)]
    }

    @Test func aRelayoutForOneChangedRowRemakesOnlyThatRow() {
        var options = SidebarLayoutOptions()
        let cache = options.rowContents
        let first = SidebarLayout.make(sections: Self.sections(650), metrics: .standard, options: options)
        let made = cache.makes
        #expect(made >= 650, "the first layout made \(made) row contents for 650 rows")

        // The same rows again: every content comes from the cache, and the layout is the same.
        let again = SidebarLayout.make(sections: Self.sections(650), metrics: .standard, options: options)
        #expect(cache.makes == made, "an unchanged relayout made \(cache.makes - made) row contents")
        #expect(again == first)

        // One row renamed: one content made, and the layout matches one made with no cache at all.
        let renamed = SidebarLayout.make(sections: Self.sections(650, changing: 7), metrics: .standard, options: options)
        #expect(cache.makes == made + 1, "a one-row change made \(cache.makes - made) row contents")
        options.rowContents = RowContentCache()
        #expect(renamed == SidebarLayout.make(sections: Self.sections(650, changing: 7), metrics: .standard, options: options))
    }

    /// A list longer than the old single generation (4,096): a relayout of the same rows made nearly every row's content
    /// again, since the cache cleared itself partway through each pass. Two generations keep the whole list.
    @Test func aListLongerThanTheOldLimitStaysCachedAcrossPasses() {
        let options = SidebarLayoutOptions()
        let cache = options.rowContents
        cache.keepsTwoGenerations = true
        _ = SidebarLayout.make(sections: Self.sections(5_000), metrics: .standard, options: options)
        let made = cache.makes
        #expect(made >= 5_000)
        _ = SidebarLayout.make(sections: Self.sections(5_000), metrics: .standard, options: options)
        #expect(cache.makes == made, "an unchanged 5,000-row relayout made \(cache.makes - made) row contents")
        _ = SidebarLayout.make(sections: Self.sections(5_000, changing: 4_321), metrics: .standard, options: options)
        #expect(cache.makes == made + 1, "a one-row change in 5,000 rows made \(cache.makes - made) row contents")
    }

    /// What the cache holds stays bounded: past a generation, the oldest one goes.
    @Test func theCacheHoldsAtMostTwoGenerations() {
        let options = SidebarLayoutOptions()
        let cache = options.rowContents
        cache.keepsTwoGenerations = true
        for pass in 0..<3 {
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let rows = (0..<RowContentCache.generationLimit).map { index in
                SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("gen-\(pass)-\(index)"), title: "pass \(pass) row \(index)"))
            }
            _ = SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: rows)], metrics: .standard, options: options)
        }
        #expect(cache.held <= 2 * RowContentCache.generationLimit)
    }

    /// With no Metal list the cache is today's: one generation of `limit`, started over when full (the row views' list
    /// is untouched by the Metal work; verifier pass 1, item 13).
    @Test func withoutAMetalListTheCacheIsOneGenerationAsBefore() {
        let options = SidebarLayoutOptions()
        let cache = options.rowContents
        #expect(!cache.keepsTwoGenerations)
        _ = SidebarLayout.make(sections: Self.sections(5_000), metrics: .standard, options: options)
        #expect(cache.held <= RowContentCache.limit)
        let made = cache.makes
        _ = SidebarLayout.make(sections: Self.sections(5_000), metrics: .standard, options: options)
        #expect(cache.makes > made, "the one-generation cache kept a list longer than its limit")
    }
}
