import CmuxNextBridge
import CoreGraphics
@testable import CmuxNextLayout
import Testing

/// PANE KEYS, splits (plans/cmux-next/pane-keys.md, "One edge" and "The divider follows the arrow"): a key moves the
/// focused pane's edge on its side in the arrow's direction. When that edge is a split's divider, Ctrl-Shift-H moves the
/// divider on the pane's left side left, L the one on its right side right; K / J take the stacked divider above / below.
/// When the pane's edge on the arrow's side is the window's, the divider on its other side moves, still in the arrow's
/// direction (tmux, Ghostty `resize_split`): on a two-pane split H always moves the divider left and L right, whichever
/// pane has the focus. H / L never touch a stacked split and K / J never touch a side-by-side one. A divider at its limit
/// refuses the press: no other edge moves instead.
///
/// Before (2026-12-04, #74432 "One edge" in mega-1205): from the window's edge the pane grew across its other edge, so
/// the divider moved against the arrow: H on the left pane of a split moved its divider right, and H and L did the same
/// thing (Lawrence 2026-12-05: "ctrl shift hjkl behavior in this build feels weird"). Before (2026-11-08, grow / shrink):
/// Ctrl-Shift-H on the right pane of a split moved the divider right. Before (2026-11-11 to 2026-12-03): the nearest
/// divider moved in the arrow's direction from either side, so L on the right pane of a split in a column made it
/// narrower instead of widening the column.
nonisolated struct KeyboardResizeSplitDividerTests {
    static let viewport = CGSize(width: 1200, height: 800)

    static var style: LayoutStyle {
        var style = LayoutStyle()
        style.minimumPaneContentSize = CGSize(width: 120, height: 64)
        style.rowsEnabled = true
        return style
    }

    static func split(_ axis: SplitAxis, _ a: SplitNode, _ b: SplitNode, id: String = "s", ratio: Double = 0.5) -> SplitNode {
        .split(SplitID(id), axis: axis, ratio: ratio, a: a, b: b)
    }

    static func column(_ id: String, _ width: Double, _ root: SplitNode) -> LayoutColumn {
        LayoutColumn(id: ColumnID(id), width: width, root: root)
    }

    static func change(_ pane: PaneID, _ direction: LayoutDirection, _ layout: ScreenLayout) -> PaneResize.Change? {
        let geometry = ScreenGeometry.compute(layout, viewport: viewport, style: style)
        return PaneResize.change(for: pane, direction: direction, in: layout, shown: ShownResizeRange(geometry: geometry, style: style))
    }

    nonisolated struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let layout: ScreenLayout
        let pane: PaneID
        let direction: LayoutDirection
        /// The split whose divider must move, and whether its ratio grows (divider right / down).
        let split: String
        let grows: Bool
        var testDescription: String { name }
    }

    static let pair = split(.horizontal, .leaf("a"), .leaf("b"))
    static let stack = split(.vertical, .leaf("a"), .leaf("b"))

    static let cases: [Case] = [
        // The reported layout: one column holding a side-by-side split, focus in the right pane.
        Case(name: "one column split, right pane, H", layout: .columns([column("c0", 1, pair)]), pane: "b", direction: .left, split: "s", grows: false),
        // L on the right pane: a full-width lone column cannot widen, so the divider on its left moves right.
        Case(name: "one column split, right pane, L", layout: .columns([column("c0", 1, pair)]), pane: "b", direction: .right, split: "s", grows: true),
        // H on the left pane: its left edge is the window's, so the divider on its right moves left.
        Case(name: "one column split, left pane, H", layout: .columns([column("c0", 1, pair)]), pane: "a", direction: .left, split: "s", grows: false),
        Case(name: "one column split, left pane, L", layout: .columns([column("c0", 1, pair)]), pane: "a", direction: .right, split: "s", grows: true),
        Case(name: "split screen, right pane, H", layout: .splits(pair), pane: "b", direction: .left, split: "s", grows: false),
        Case(name: "split screen, right pane, L", layout: .splits(pair), pane: "b", direction: .right, split: "s", grows: true),
        Case(name: "split screen, left pane, H", layout: .splits(pair), pane: "a", direction: .left, split: "s", grows: false),
        Case(name: "split screen, left pane, L", layout: .splits(pair), pane: "a", direction: .right, split: "s", grows: true),
        // A split in a strip column: H on its right pane moves the inner divider (L moves the column's edge instead,
        // ``KeyboardResizeGrowShrinkTests``).
        Case(name: "middle column split, right pane, H",
             layout: .columns([column("c0", 0.4, pair), column("c1", 0.4, .leaf("p1"))]), pane: "b", direction: .left, split: "s", grows: false),
        Case(name: "last column split, right pane, H",
             layout: .columns([column("c0", 0.4, .leaf("p0")), column("c1", 0.6, pair)]), pane: "b", direction: .left, split: "s", grows: false),
        // A side-by-side split inside a stacked column: H / L take the side-by-side one, however deep.
        Case(name: "stack over a pair, right pane, H",
             layout: .columns([column("c0", 1, split(.vertical, .leaf("top"), pair, id: "v"))]), pane: "b", direction: .left, split: "s", grows: false),
        // Middle of three: the divider on the arrow's side, the outer split's on the left, the inner split's on the right.
        Case(name: "middle of three, H", layout: .splits(split(.horizontal, .leaf("a"), split(.horizontal, .leaf("b"), .leaf("c"), id: "t"))),
             pane: "b", direction: .left, split: "s", grows: false),
        Case(name: "middle of three, L", layout: .splits(split(.horizontal, .leaf("a"), split(.horizontal, .leaf("b"), .leaf("c"), id: "t"))),
             pane: "b", direction: .right, split: "t", grows: true),
        // J / K on stacked splits, the same rule: a strip column fills the window's height, so the top and bottom are walls.
        Case(name: "stacked column, bottom pane, K", layout: .columns([column("c0", 1, stack)]), pane: "b", direction: .up, split: "s", grows: false),
        Case(name: "stacked column, bottom pane, J", layout: .columns([column("c0", 1, stack)]), pane: "b", direction: .down, split: "s", grows: true),
        Case(name: "stacked column, top pane, K", layout: .columns([column("c0", 1, stack)]), pane: "a", direction: .up, split: "s", grows: false),
        Case(name: "stacked column, top pane, J", layout: .columns([column("c0", 1, stack)]), pane: "a", direction: .down, split: "s", grows: true),
    ]

    /// The press moves a divider of the pane in the arrow's direction: the one on the arrow's side, or from the window's
    /// edge the one on the other side.
    @Test(arguments: cases)
    func theDividerMovesInTheArrowsDirection(_ row: Case) throws {
        let change = try #require(Self.change(row.pane, row.direction, row.layout), "the press moved nothing")
        guard case let .splitRatio(id, ratio) = change else {
            Issue.record("the press made \(change), not a move of split \(row.split)")
            return
        }
        #expect(id == SplitID(row.split), "the press moved split \(id), not \(row.split)")
        #expect(row.grows ? ratio > 0.5 : ratio < 0.5, "the divider moved to \(ratio), against the arrow")
    }

    /// On a two-pane split H and L never move the divider the same way, whichever pane has the focus: H moves it left,
    /// L right, so the opposite key on the same pane is the press back (mega-1205 moved it right on both keys from the
    /// left pane).
    @Test(arguments: ["a", "b"] as [PaneID])
    func leftAndRightMoveTheDividerOppositeWays(_ pane: PaneID) {
        let layouts: [ScreenLayout] = [.splits(Self.pair), .columns([Self.column("c0", 1, Self.pair)])]
        for layout in layouts {
            guard case let .splitRatio(_, left)? = Self.change(pane, .left, layout),
                  case let .splitRatio(_, right)? = Self.change(pane, .right, layout) else {
                Issue.record("H or L on \(pane) moved no divider in \(layout)")
                continue
            }
            #expect(left < 0.5 && right > 0.5, "on \(pane): H moved the divider to \(left), L to \(right)")
        }
    }

    /// Inside a single stacked column, H / L never touch the column's stacked splits.
    @Test(arguments: [LayoutDirection.left, .right], ["a", "b"] as [PaneID])
    func leftAndRightNeverMoveAStackedSplit(_ direction: LayoutDirection, _ pane: PaneID) {
        let layouts: [ScreenLayout] = [.columns([Self.column("c0", 1, Self.stack)]), .splits(Self.stack),
                                       .columns([Self.column("c0", 0.5, Self.stack), Self.column("c1", 0.5, .leaf("p1"))])]
        for layout in layouts {
            if case .splitRatio(let id, _)? = Self.change(pane, direction, layout) {
                Issue.record("\(direction) on \(pane) moved stacked split \(id) in \(layout)")
            }
        }
    }

    /// A divider at its limit refuses the press: no fallback to the column's edge or another split.
    @Test func aDividerAtItsLimitRefusesThePress() {
        let atRight = Self.split(.horizontal, .leaf("a"), .leaf("b"), ratio: SplitRatio.range.upperBound)
        let layout = ScreenLayout.columns([Self.column("c0", 0.4, atRight), Self.column("c1", 0.4, .leaf("p1"))])
        #expect(Self.change("a", .right, layout) == nil)
        let atLeft = Self.split(.horizontal, .leaf("a"), .leaf("b"), ratio: SplitRatio.range.lowerBound)
        #expect(Self.change("b", .left, .columns([Self.column("c0", 0.4, atLeft), Self.column("c1", 0.4, .leaf("p1"))])) == nil)
    }

    /// Rows (rows-v1) read as stacked splits: the row edge on the arrow's side moves in the arrow's direction; from the
    /// window's edge (Down on the last row, Up on the first) the row edge on the other side moves, in the arrow's direction
    /// too. So Down always moves the edge down and Up always up.
    @Test func rowEdgesMoveInTheArrowsDirection() throws {
        let rows = LayoutColumn(id: "c0", width: 1, root: Self.split(.vertical, .leaf("r1p"), .leaf("r2p"), id: "compat"),
                                rows: [LayoutRow(id: "r1", height: 500, root: .leaf("r1p")), LayoutRow(id: "r2", height: 500, root: .leaf("r2p"))])
        let layout = ScreenLayout.columns([rows])
        for (pane, direction, firstGrows) in [("r1p", LayoutDirection.down, true), ("r2p", .down, true), ("r1p", .up, false), ("r2p", .up, false)]
            as [(PaneID, LayoutDirection, Bool)] {
            guard case let .rowHeights(_, heights)? = Self.change(pane, direction, layout) else {
                Issue.record("\(direction) on \(pane) made no row change")
                continue
            }
            let first = try #require(heights.first).height
            #expect(firstGrows ? first > 500 : first < 500, "\(direction) on \(pane) set the upper row to \(first)")
        }
    }
}
