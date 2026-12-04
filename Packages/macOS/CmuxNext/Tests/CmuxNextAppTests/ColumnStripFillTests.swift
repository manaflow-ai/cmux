import AppKit
import CmuxNextBridge
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// The column strip always fills the screen's width (Lawrence 2026-12-03, video of the right column's edge dragged
/// left: "non ideal behavior: being able to resize columns so it takes up less than full width of screen"). The rule:
/// - a drag that would leave the strip short gives the room to the dragged column's right neighbor, so the edge moves
///   like a split's divider; the last column's own edge stops at the window's edge;
/// - a strip whose stored widths end short (a preset, a close, a CLI width, another client) shows its last column
///   widened to the window's edge, and a lone column is always full width;
/// - a strip wider than the screen still scrolls (a column widened past the screen pushes the next one out of view).
@MainActor
@Suite(.closesItsWindows)
struct ColumnStripFillTests {
    typealias Screen = DividerModifierDragTests.Screen

    static func columns(_ widths: [Double]) -> ScreenLayout {
        .columns(widths.enumerated().map { index, width in
            LayoutColumn(id: ColumnID("c\(index)"), width: width, root: .leaf(PaneID("p\(index + 1)")))
        })
    }

    /// `layout` placed on `screen`'s strip, as it rests after the change.
    static func placed(_ layout: ScreenLayout, on screen: Screen) -> ScreenGeometry {
        ScreenGeometry.compute(layout, viewport: screen.screen.bounds.size, style: screen.screen.context.style, scale: 2)
    }

    /// The strip of `geometry` ends at the window's trailing edge (less the gap after its last column): no empty
    /// space after its columns.
    static func expectFills(_ geometry: ScreenGeometry, gap: CGFloat, _ comment: Comment) {
        let last = geometry.columnOrder.last.flatMap { geometry.columns[$0] }
        #expect(abs((last?.maxX ?? 0) + gap - geometry.stripWidth) < 0.01 || (last?.maxX ?? 0) + gap > geometry.stripWidth,
                "\(comment): the last column ends at \(String(describing: last?.maxX)) of \(geometry.stripWidth)")
        #expect(geometry.contentWidth >= geometry.stripWidth - 0.01, "\(comment): content \(geometry.contentWidth)")
    }

    // MARK: Drags

    /// The video: two half columns, the right column's right edge dragged left. The edge holds at the window's edge.
    @Test func draggingTheLastColumnsEdgeLeftNeverLeavesEmptySpace() throws {
        let screen = Screen(Self.columns([0.5, 0.5]), focus: "p2")
        defer { screen.window.closeAfterTest() }
        try screen.drag(.columnEdge("c1"), by: -400)
        let width = try #require(screen.width("c1"))
        #expect(width >= 0.5 - 0.001, "the last column kept its width: \(width)")
        #expect(screen.width("c0") == 0.5)
        Self.expectFills(Self.placed(screen.layout, on: screen), gap: screen.screen.context.style.stripGap, "last edge left")
    }

    /// The edge between two columns that fill the screen moves like a split's divider: the right neighbor takes the
    /// room the left column gives up.
    @Test func draggingAnEdgeLeftGivesTheRoomToTheNextColumn() throws {
        let screen = Screen(Self.columns([0.5, 0.5]))
        defer { screen.window.closeAfterTest() }
        let start = screen.points(0.5)
        try screen.drag(.columnEdge("c0"), by: -300)
        let first = try #require(screen.width("c0")), second = try #require(screen.width("c1"))
        #expect(abs(screen.points(first) - (start - 300)) < 1)
        #expect(abs(screen.points(second) - (start + 300)) < 1)
        Self.expectFills(Self.placed(screen.layout, on: screen), gap: screen.screen.context.style.stripGap, "edge left")
    }

    /// Only the neighbor grows: the columns after it keep their widths.
    @Test func onlyTheNeighborTakesTheRoom() throws {
        let screen = Screen(Self.columns([0.4, 0.3, 0.3]))
        defer { screen.window.closeAfterTest() }
        let start = screen.points(0.3)
        try screen.drag(.columnEdge("c0"), by: -100)
        let second = try #require(screen.width("c1"))
        #expect(abs(screen.points(second) - (start + 100)) < 1)
        #expect(screen.width("c2") == 0.3)
        Self.expectFills(Self.placed(screen.layout, on: screen), gap: screen.screen.context.style.stripGap, "three columns")
    }

    /// A strip that overflows gives nothing until it would end short: a column narrows on its own while the strip is
    /// wider than the screen.
    @Test func anOverflowingStripNarrowsOnlyTheDraggedColumnUntilItFits() throws {
        let screen = Screen(Self.columns([0.6, 0.6]))
        defer { screen.window.closeAfterTest() }
        try screen.drag(.columnEdge("c0"), by: -50)
        #expect(screen.width("c1") == 0.6)
    }

    /// Widening still scrolls: the next column keeps its width and the strip gets wider than the screen.
    @Test func wideningAColumnStillPushesTheNextOneOutOfView() throws {
        let screen = Screen(Self.columns([0.5, 0.5]))
        defer { screen.window.closeAfterTest() }
        try screen.drag(.columnEdge("c0"), by: 200)
        #expect(screen.width("c1") == 0.5)
        #expect(Self.placed(screen.layout, on: screen).maxOffset > 100)
    }

    /// Command gives every column one width: never narrower than the share that fills the screen.
    @Test func commandNeverGivesEveryColumnLessThanItsShareOfTheScreen() throws {
        let screen = Screen(Self.columns([0.5, 0.5]))
        defer { screen.window.closeAfterTest() }
        try screen.drag(.columnEdge("c0"), by: -300, flags: .command)
        let first = try #require(screen.width("c0")), second = try #require(screen.width("c1"))
        #expect(first + second >= 1 - 0.001, "\(first) + \(second)")
        Self.expectFills(Self.placed(screen.layout, on: screen), gap: screen.screen.context.style.stripGap, "command")
    }

    // MARK: Stored widths that end short

    /// Widths a preset, a close or another client left short show the last column widened to the window's edge.
    @Test(arguments: [[0.5, 0.25], [0.3, 0.3, 0.2], [0.4]])
    func storedWidthsThatEndShortStillFillTheScreen(widths: [Double]) {
        let style = LayoutStyle()
        for viewport in [1000.0, 1437.5, 1919.75] as [CGFloat] {
            let geometry = ScreenGeometry.compute(Self.columns(widths), viewport: CGSize(width: viewport, height: 800), style: style, scale: 2)
            Self.expectFills(geometry, gap: style.stripGap, "\(widths) in \(viewport)")
            #expect(geometry.maxOffset < 0.001, "\(widths) in \(viewport): no scroll")
            // Every column but the last keeps the width it was given.
            for (index, width) in widths.enumerated().dropLast() {
                let frame = geometry.columns[ColumnID("c\(index)")]
                let ideal = ColumnStripGeometry.pixelWidth(fraction: width, viewportWidth: viewport, gap: style.stripGap)
                #expect(abs((frame?.width ?? 0) - ideal) <= 1, "column \(index) of \(widths) in \(viewport)")
            }
        }
    }

    // MARK: Keyboard

    /// A lone column is always full width, whatever width it keeps: no key press resizes it (a press that would move
    /// nothing is refused), wider or narrower.
    @Test(arguments: [0.5, 1.0])
    func noKeyResizesALoneColumn(width: Double) {
        let style = LayoutStyle()
        let layout = Self.columns([width])
        for viewport in [1000.0, 1200, 1437.5, 1600] as [CGFloat] {
            let geometry = ScreenGeometry.compute(layout, viewport: CGSize(width: viewport, height: 800), style: style, scale: 2)
            let shown = ShownResizeRange(geometry: geometry, style: style, scale: 2, stripOffset: 0)
            for direction in [LayoutDirection.left, .right] {
                #expect(PaneResize.change(for: "p1", direction: direction, in: layout, shown: shown) == nil, "\(width) \(direction) in \(viewport)")
            }
        }
    }
}
