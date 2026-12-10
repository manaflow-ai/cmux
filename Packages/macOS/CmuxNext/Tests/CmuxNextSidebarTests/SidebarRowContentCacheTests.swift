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
}
