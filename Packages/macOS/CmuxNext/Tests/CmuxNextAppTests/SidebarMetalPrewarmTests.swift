import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// Once the list idles after it mounts, the Metal list draws the first workspace row and group header on screen in their
/// hovered and selected looks, once per process, and gives each template its row's own look back.
///
/// Regression: the first fling over the list drew those looks cold, its fonts, symbols and pictures made in one frame
/// (n50 over-list fling on cmux19, the run's first phase: one row 11.6 ms, main thread CPU p95 old 13.1 ms, Metal 26.6).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalPrewarmTests {
    @Test func theListDrawsTheHoverAndSelectionLooksOnceWhenItIdles() throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        SidebarMetalList.prewarmed = false
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        var turns = 0
        while turns < 80, !SidebarMetalList.prewarmed {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            metal.view.engine.advance(to: CACurrentMediaTime())
            _ = metal.view.surface.renderImage()
            metal.stockSparesWhenIdle()
            turns += 1
        }
        print("METALPREWARM turns=\(turns) rows=\(metal.counters.prewarmRows) ms=\(metal.counters.prewarmMs) "
              + "made=\(metal.templates.made)")
        #expect(SidebarMetalList.prewarmed, "the looks were not drawn after \(turns) idle turns")
        #expect(metal.counters.prewarmRows >= 1, "the prewarm found no row on screen to draw")

        // Each template stands for its row's own look again, and the next frame draws every row.
        let list = subject.list
        for row in list.displayed.rows {
            guard let template = metal.templates.existing(row.key) else { continue }
            let key = row.key
            #expect(template.isHovered == (list.hoveredKey == key), "\(key)'s template kept the hover look")
            #expect(template.isSelected == (list.selectedRowKey == key), "\(key)'s template kept the selected look")
        }
        let before = metal.counters.prewarmRows
        metal.stockSparesWhenIdle()
        #expect(metal.counters.prewarmRows == before, "the looks were drawn a second time")
        _ = metal.view.surface.renderImage()
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing after the prewarm")
    }
}
