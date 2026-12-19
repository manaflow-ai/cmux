import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import Testing
import CmuxNextTestSupport

/// Leo 2026-12-09, closing tab after tab in an overflowed browser pane strip: "sometimes this happens which is weird
/// when i close lots of tabs there's a bit of a jolt that happens along there? a layout shift". Closing mode froze the
/// widths but not the scroll: each close shrank the content, the scroll clamp pulled the offset back by a tab, and the
/// tabs left of the pointer slid under it. Closing mode now holds the scroll extent until the pointer leaves.
@MainActor @Suite(.closesItsWindows, .serialized) struct TabStripOverflowCloseScrollTests {
    typealias Harness = TabStripRapidCloseTests.Harness

    /// An overflowed strip scrolled to its end, as Leo's was.
    private func scrolledToEnd(count: Int) async throws -> Harness {
        let harness = Harness(count: count)
        await harness.settle()
        try #require(harness.strip.result.isOverflowing, "\(count) tabs do not overflow the strip")
        harness.strip.reveal(TabID("tab\(count - 1)"), animated: false)
        try #require(harness.strip.scrollOffset > 0, "the strip did not scroll to its end")
        return harness
    }

    @Test func closesInAScrolledStripKeepTheScrollAndBringTheRightNeighbourUnderThePointer() async throws {
        let count = 60
        let harness = try await scrolledToEnd(count: count)
        defer { harness.window.closeAfterTest() }
        let offset = harness.strip.scrollOffset
        let point = try harness.closeButton(TabID("tab\(count - 5)"))
        for _ in 0..<3 {
            harness.click(point)
            await harness.settle()
        }
        #expect(harness.closed.map(\.rawValue) == ["tab\(count - 5)", "tab\(count - 4)", "tab\(count - 3)"],
                "each click closes the tab that slid in from the right, never one scrolled in from the left")
        #expect(harness.selects == 0, "a click meant for a close button selected a tab")
        #expect(abs(harness.strip.scrollOffset - offset) < 0.5, "a close in closing mode scrolled the strip: \(offset) -> \(harness.strip.scrollOffset)")

        // The pointer leaves: the scroll comes back within the content.
        harness.strip.closingWatch.exit()
        let max = TabScrollMath.maxOffset(contentWidth: harness.strip.result.contentWidth, viewportWidth: harness.strip.viewportWidth)
        #expect(harness.strip.closingModeWidth == nil)
        #expect(harness.strip.scrollOffset <= max + 0.5, "the exit left the held room: \(harness.strip.scrollOffset) > \(max)")
    }

    /// Closing the selected tab: the pane selects its next tab in a later sync (its most recent one, here far off at
    /// the start). The strip stays under the pointer and shows that tab once the pointer leaves.
    @Test func aSelectionMovedOffScreenInClosingModeWaitsForTheExit() async throws {
        let count = 60
        let harness = try await scrolledToEnd(count: count)
        defer { harness.window.closeAfterTest() }
        let closing = TabID("tab\(count - 5)")
        harness.model.selectedID = closing
        await harness.settle()
        let offset = harness.strip.scrollOffset
        harness.click(try harness.closeButton(closing))
        await harness.settle()
        harness.model.selectedID = TabID("tab0")
        await harness.settle()
        #expect(harness.closed == [closing])
        #expect(abs(harness.strip.scrollOffset - offset) < 0.5, "the new selection scrolled the strip under the pointer")

        harness.strip.closingWatch.exit()
        #expect(harness.strip.scrollOffset < 0.5, "the exit did not bring the selected first tab into view: \(harness.strip.scrollOffset)")
    }

    @Test func closingTheLastTabBringsItsLeftNeighbourUnderThePointer() async throws {
        let count = 60
        let harness = try await scrolledToEnd(count: count)
        defer { harness.window.closeAfterTest() }
        let point = try harness.closeButton(TabID("tab\(count - 1)"))
        for _ in 0..<2 {
            harness.click(point)
            await harness.settle()
        }
        #expect(harness.closed.map(\.rawValue) == ["tab\(count - 1)", "tab\(count - 2)"])
        #expect(harness.selects == 0, "a click meant for a close button selected a tab")
    }
}
