import AppKit
@testable import CmuxNextLayout
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// The column strip's reveal reads a pane inside a scroll area where the area's own camera brings it
/// (plans/cmux-next/scroll-areas-DESIGN.md K2: inner first, so the outer reveal sees the final inner
/// position; column-scroll.md F4): a focus move to an area pane that shows moves nothing, and a focus
/// move to a pane its area still has to bring in shows that pane whole.
@MainActor
@Suite(.closesItsWindows)
struct ScrollAreaStripRevealTests {
    final class Panes: LayoutPaneContentProvider {
        func makeContentView(for pane: PaneID) -> NSView { NSView() }
    }

    /// A half column (`a`), a column as wide as the view whose three panes need more width than it has
    /// (a scroll area), and a second column as wide as the view (`z`). No gap, so the two wide columns
    /// are exactly as wide as the view and the strip reveals their focused pane, not the column (F4).
    final class Screen {
        static let area = SplitID("s1")
        let provider = Panes()
        let model: LayoutModel
        let root: LayoutRootView
        let window: NSWindow

        init() {
            let chain: SplitNode = .split(Self.area, axis: .horizontal, ratio: 1.0 / 3, a: .leaf(PaneID("p1")),
                                          b: .split(SplitID("s2"), axis: .horizontal, ratio: 0.5, a: .leaf(PaneID("p2")), b: .leaf(PaneID("p3"))))
            let columns = [LayoutColumn(id: ColumnID("c0"), width: 0.5, root: .leaf(PaneID("a"))),
                           LayoutColumn(id: ColumnID("c1"), width: 1, root: chain),
                           LayoutColumn(id: ColumnID("c2"), width: 1, root: .leaf(PaneID("z")))]
            model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .columns(columns))],
                                activeScreenID: "s", focusedPane: "a")
            model.followsDesignMetrics = false
            model.baseStyle.columnGap = 0
            model.baseStyle.scrollAreasEnabled = true
            model.baseStyle.minimumPaneContentSize = CGSize(width: 500, height: 64)
            root = LayoutRootView(model: model, contentProvider: provider)
            root.context.reduceMotionOverride = false
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: true)
            window.contentView = root
            root.layoutSubtreeIfNeeded()
            // The test is the clock: the display link never ticks.
            root.driver.isManual = true
        }

        func settle() {
            for _ in 0..<240 { if !root.advanceFrame(1.0 / 120) { break } }
        }
    }

    /// The part of the strip the camera shows at `offset`.
    private static func view(of screen: ScreenContentView, at offset: CGFloat) -> ClosedRange<CGFloat> {
        (offset - 0.5)...(offset + screen.geometry.stripWidth + 0.5)
    }

    @Test func aFocusMoveToAnAreaPaneThatShowsMovesNothing() throws {
        let fixture = Screen()
        defer { fixture.window.closeAfterTest() }
        let screen = try #require(fixture.root.screenViews["s"])
        let mode = fixture.model.centerFocusedColumn
        let column = try #require(screen.baseGeometry.columns[ColumnID("c1")])
        #expect(screen.baseGeometry.scrollAreas[Screen.area] != nil, "the test needs the chain to be a scroll area")
        #expect(column.width >= screen.geometry.stripWidth - 0.5, "the test needs a column as wide as the view")

        screen.syncScroll(focused: "a", source: .keyboard, mode: mode, animated: false)
        let before = screen.scroll.target
        let first = try #require(screen.geometry.panes[PaneID("p1")])
        let shown = Self.view(of: screen, at: before)
        #expect(shown.contains(first.minX) && shown.contains(first.maxX), "the test needs p1 on screen beside a: \(first)")

        screen.syncScroll(focused: "p1", source: .keyboard, mode: mode, animated: true)
        #expect(screen.scroll.target == before, "a pane that shows got focus and the camera moved from \(before) to \(screen.scroll.target)")
        #expect(screen.areaScrolls[Screen.area]?.state.spring.target == 0, "the area moved for its first pane")
    }

    @Test func aFocusMoveToAPaneItsAreaBringsInShowsThatPaneWhole() throws {
        let fixture = Screen()
        defer { fixture.window.closeAfterTest() }
        let screen = try #require(fixture.root.screenViews["s"])
        let mode = fixture.model.centerFocusedColumn
        let column = try #require(screen.baseGeometry.columns[ColumnID("c1")])
        let last = PaneID("p3")

        // `z` has the keys: the camera shows the last column, and none of the area's column.
        screen.syncScroll(focused: "z", source: .keyboard, mode: mode, animated: false)
        #expect(screen.scroll.target >= column.maxX - 0.5, "the test needs the area's column off screen: camera at \(screen.scroll.target)")

        // Focus goes to the area's last pane, which the area hides at its first offset: the area's camera
        // starts toward it (in flight: no frame ran), and the strip's camera goes to where that pane rests.
        screen.syncScroll(focused: last, source: .keyboard, mode: mode, animated: true)
        let inner = try #require(screen.areaScrolls[Screen.area]?.state.spring)
        #expect(inner.target > inner.value + 1, "the test needs the area's camera in flight: \(inner.value) to \(inner.target)")
        let whole = try #require(screen.baseGeometry.panes[last])
        let rest = try #require(screen.baseGeometry.shiftingAreas([Screen.area: inner.target]).panes[last])
        #expect(rest.width >= whole.width - 0.5, "p3 rests whole in its area's window: \(rest.width) of \(whole.width)")
        let shown = Self.view(of: screen, at: screen.scroll.target)
        #expect(shown.contains(rest.minX) && shown.contains(rest.maxX),
                "the camera rests at \(screen.scroll.target) and cuts p3, which rests at \(rest.minX)...\(rest.maxX)")

        fixture.settle()
        let frame = try #require(screen.displayedFrame(of: last))
        #expect(screen.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "p3 rested cut or off screen: \(frame)")
    }
}
