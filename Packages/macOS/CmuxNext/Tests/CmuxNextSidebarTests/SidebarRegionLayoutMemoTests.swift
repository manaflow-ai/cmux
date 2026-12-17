import CoreGraphics
@testable import CmuxNextSidebar
import Foundation
import Testing

/// A pinned block's region layout is made once per set of inputs: asking again with the same sections, width, look
/// and metrics answers from the memo, with no new JSON request or Rust call on the main thread (hang caf1d337be,
/// cmuxterm-hq#60141: 2 s encoding the request in `RustSidebarRegion.Metrics.encode`). A changed input lays out again.
@Suite struct SidebarRegionLayoutMemoTests {
    static let metrics = SidebarRegionMetrics(rowHeight: 28, headerHeight: 24, inset: 8, sectionGap: 12, padding: 6,
                                              cardPadding: 4, tileMinWidth: 56, tileHeight: 44, tileGap: 4)

    /// A pinned block of `count` workspaces in one list section (a long session's pinned range).
    static func sections(_ count: Int) -> [LayoutSection] {
        let items = (0..<count).map { LayoutItem(id: LayoutItemID("itm_pin_\($0)"), ref: .workspace("local:ws-\($0)")) }
        return [LayoutSection(id: LayoutSectionID("sec_pins"), region: .top, look: .builtIn, arrangement: .list, items: items)]
    }

    @Test func sameInputsLayOutOnce() {
        let memo = SidebarRegionLayoutMemo(), sections = Self.sections(2_000)
        func make(width: CGFloat) -> SidebarRegionLayout {
            SidebarRegionLayout.make(sections: sections, width: width, look: .lines, collapsed: [], metrics: Self.metrics, memo: memo)
        }
        let clock = ContinuousClock()
        var first = SidebarRegionLayout.empty
        let miss = clock.measure { first = make(width: 240) }
        #expect(first.rows.count >= 2_000)
        var again: [SidebarRegionLayout] = []
        let hits = clock.measure { for _ in 0..<20 { again.append(make(width: 240)) } }
        #expect(again.allSatisfy { $0 == first })
        #expect(memo.misses == 1)
        #expect(memo.hits == 20)
        print("SidebarRegionLayoutMemo 2000 items: first layout \(miss), 20 repeat asks \(hits)")
        // Another width is another layout.
        let wider = make(width: 300)
        #expect(memo.misses == 2)
        #expect(wider.rows.count == first.rows.count)
    }

    @Test func changedItemLaysOutAgain() {
        let memo = SidebarRegionLayoutMemo()
        var sections = Self.sections(3)
        let before = SidebarRegionLayout.make(sections: sections, width: 240, look: .lines, collapsed: [], metrics: Self.metrics, memo: memo)
        sections[0].items.removeLast()
        let after = SidebarRegionLayout.make(sections: sections, width: 240, look: .lines, collapsed: [], metrics: Self.metrics, memo: memo)
        #expect(memo.misses == 2)
        #expect(after.rows.count == before.rows.count - 1)
    }
}
