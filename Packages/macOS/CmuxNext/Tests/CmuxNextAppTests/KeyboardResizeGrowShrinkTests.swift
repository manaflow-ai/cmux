import CmuxNextBridge
import CoreGraphics
@testable import CmuxNextLayout
import Testing

/// PANE KEYS (plans/cmux-next/pane-keys.md, "One edge"; Lawrence 2026-12-04: "like sometimes im in a column in the right
/// split and i do cmd ctrl l and it gets smaller which feels unintuitive, like perhaps if you are on the right most one or
/// left most one, we should make it resize the split and the column at the same time, with same logic extrapolated to
/// rows"): a key moves the focused pane's edge on its side outward, whatever that edge is (a split's divider, a strip
/// column's edge, a row edge, a dock's inner edge). The pane grows, the pane across that edge shrinks, and every other
/// pane keeps its frame: the rightmost pane of a split inside a column widens the column and the split's other pane stays.
/// At the window's edge the pane's other edge follows the arrow ("The divider follows the arrow", 2026-12-06): the pane
/// gets smaller and the pane across that edge grows, so every press moves an edge in the arrow's direction. A lone
/// column's open end has no pane across it and follows the arrow too, so H narrows a lone column.
///
/// Before: in mega-1205 (#74432, 2026-12-04) the pane grew across its other edge at the window's edge, so that edge moved
/// against the arrow (Lawrence 2026-12-05: "ctrl shift hjkl behavior in this build feels weird"). From 2026-11-07 to
/// 2026-12-03 L / J grew the focused strip column or dock and H / K shrank it (niri's column width +/-), while a split's
/// divider followed the arrow, so L on the right pane of a split inside a column shrank that pane. Before that (#34123) a
/// press moved the divider in the arrow's direction everywhere.
nonisolated struct KeyboardResizeGrowShrinkTests {
    static let viewport = CGSize(width: 1200, height: 800)

    static var style: LayoutStyle {
        var style = LayoutStyle()
        style.minimumPaneContentSize = CGSize(width: 120, height: 64)
        style.rowsEnabled = true
        return style
    }

    /// A side of the focused pane.
    nonisolated enum Side: String, Sendable { case right, left, bottom, top }

    /// What one key does to the focused pane.
    nonisolated enum Effect: Sendable {
        /// The pane's `Side` moves outward and the pane grows; `across` (the panes beyond that side) get smaller.
        case grows(Side, across: [PaneID])
        /// The pane's `Side` moves inward, following the arrow from the window's edge; `across` (the panes beyond that side)
        /// get larger. A free edge has no pane across it.
        case shrinks(Side, across: [PaneID])
    }

    nonisolated struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let layout: ScreenLayout
        let pane: PaneID
        let keys: [Key]
        var testDescription: String { name }
    }

    nonisolated struct Key: Sendable {
        let direction: LayoutDirection
        let effect: Effect
        init(_ direction: LayoutDirection, _ effect: Effect) {
            self.direction = direction
            self.effect = effect
        }
    }

    static func split(_ axis: SplitAxis, _ a: SplitNode, _ b: SplitNode, id: String = "s") -> SplitNode {
        .split(SplitID(id), axis: axis, ratio: 0.5, a: a, b: b)
    }

    static func strip(_ columns: [LayoutColumn]) -> ScreenLayout { .columns(columns) }

    static func column(_ id: String, _ width: Double, _ root: SplitNode, dock: DockColumn? = nil, rows: [LayoutRow] = []) -> LayoutColumn {
        LayoutColumn(id: ColumnID(id), width: width, root: root, dock: dock, rows: rows)
    }

    static let three = strip([column("c0", 0.3, .leaf("p0")), column("c1", 0.3, .leaf("p1")), column("c2", 0.3, .leaf("p2"))])
    static let pair = split(.horizontal, .leaf("a"), .leaf("b"))
    static let rows = column("c0", 1, split(.vertical, .leaf("r1p"), .leaf("r2p"), id: "compat"),
                             rows: [LayoutRow(id: "r1", height: 500, root: .leaf("r1p")), LayoutRow(id: "r2", height: 500, root: .leaf("r2p"))])

    static let cases: [Case] = [
        Case(name: "strip, first column", layout: three, pane: "p0",
             keys: [Key(.right, .grows(.right, across: ["p1"])), Key(.left, .shrinks(.right, across: ["p1"]))]),
        Case(name: "strip, middle column", layout: three, pane: "p1",
             keys: [Key(.right, .grows(.right, across: ["p2"])), Key(.left, .grows(.left, across: ["p0"]))]),
        Case(name: "strip, last column", layout: strip([column("c0", 0.5, .leaf("p0")), column("c1", 0.5, .leaf("p1"))]), pane: "p1",
             keys: [Key(.left, .grows(.left, across: ["p0"])), Key(.right, .shrinks(.left, across: ["p0"]))]),
        Case(name: "strip, one column", layout: strip([column("c0", 0.5, .leaf("p0"))]), pane: "p0",
             keys: [Key(.right, .grows(.right, across: [])), Key(.left, .shrinks(.right, across: []))]),
        // The reported layout: L on the right pane of a split in a strip column widens the column; the left pane stays.
        Case(name: "split in a strip column, right pane", layout: strip([column("c0", 0.4, pair), column("c1", 0.4, .leaf("p1"))]), pane: "b",
             keys: [Key(.right, .grows(.right, across: ["p1"])), Key(.left, .grows(.left, across: ["a"]))]),
        Case(name: "split in a middle strip column, left pane",
             layout: strip([column("c0", 0.3, .leaf("p0")), column("c1", 0.4, pair), column("c2", 0.3, .leaf("p2"))]), pane: "a",
             keys: [Key(.left, .grows(.left, across: ["p0"])), Key(.right, .grows(.right, across: ["b"]))]),
        Case(name: "rows, first row", layout: strip([rows]), pane: "r1p",
             keys: [Key(.down, .grows(.bottom, across: ["r2p"])), Key(.up, .shrinks(.bottom, across: ["r2p"]))]),
        Case(name: "rows, last row", layout: strip([rows]), pane: "r2p",
             keys: [Key(.up, .grows(.top, across: ["r1p"])), Key(.down, .shrinks(.top, across: ["r1p"]))]),
        Case(name: "left dock", layout: strip([column("d", 0.3, .leaf("pd"), dock: DockColumn(edge: .left, mode: .docked)), column("c0", 1, .leaf("p0"))]),
             pane: "pd", keys: [Key(.right, .grows(.right, across: ["p0"])), Key(.left, .shrinks(.right, across: ["p0"]))]),
        Case(name: "right dock", layout: strip([column("c0", 1, .leaf("p0")), column("d", 0.3, .leaf("pd"), dock: DockColumn(edge: .right, mode: .docked))]),
             pane: "pd", keys: [Key(.left, .grows(.left, across: ["p0"])), Key(.right, .shrinks(.left, across: ["p0"]))]),
        Case(name: "top dock", layout: strip([column("d", 0.3, .leaf("pd"), dock: DockColumn(edge: .top, mode: .docked)), column("c0", 1, .leaf("p0"))]),
             pane: "pd", keys: [Key(.down, .grows(.bottom, across: ["p0"])), Key(.up, .shrinks(.bottom, across: ["p0"]))]),
        Case(name: "bottom dock", layout: strip([column("c0", 1, .leaf("p0")), column("d", 0.3, .leaf("pd"), dock: DockColumn(edge: .bottom, mode: .docked))]),
             pane: "pd", keys: [Key(.up, .grows(.top, across: ["p0"])), Key(.down, .shrinks(.top, across: ["p0"]))]),
    ]

    static func frames(_ layout: ScreenLayout) -> [PaneID: CGRect] {
        ScreenGeometry.compute(layout, viewport: viewport, style: style).panes
    }

    /// `layout` after one press of `direction` on `pane`, with every value the press sends (``PaneResize/values(for:direction:in:shown:)``);
    /// nil when the press changes nothing.
    static func press(_ pane: PaneID, _ direction: LayoutDirection, _ layout: ScreenLayout) -> ScreenLayout? {
        let shown = ShownResizeRange(geometry: ScreenGeometry.compute(layout, viewport: viewport, style: style), style: style)
        guard let change = PaneResize.change(for: pane, direction: direction, in: layout, shown: shown) else { return nil }
        guard let values = PaneResize.values(for: change, direction: direction, in: layout, shown: shown) else {
            guard case let .rowHeights(column, heights) = change else { return nil }
            return layout.settingRowHeights(heights, for: column)
        }
        return values.reduce(layout) { layout, value in
            switch value {
            case let .ratio(split, ratio): layout.settingRatio(ratio, for: split)
            case let .width(column, width): layout.settingWidth(width, for: column)
            }
        }
    }

    static func extent(_ frame: CGRect, _ axis: SplitAxis) -> CGFloat { axis == .horizontal ? frame.width : frame.height }

    /// How far `side` of a frame moved, and how far the side opposite it moved.
    static func moves(_ side: Side, from before: CGRect, to after: CGRect) -> (side: CGFloat, opposite: CGFloat) {
        switch side {
        case .right: (after.maxX - before.maxX, after.minX - before.minX)
        case .left: (after.minX - before.minX, after.maxX - before.maxX)
        case .bottom: (after.maxY - before.maxY, after.minY - before.minY)
        case .top: (after.minY - before.minY, after.maxY - before.maxY)
        }
    }

    /// Each key moves one side of the pane in the arrow's direction: outward (the pane grows and only the panes across that
    /// side get smaller), or from the window's edge inward (the pane gets smaller and only the panes across that side
    /// grow). The pane's other side and every other pane keep their frames.
    @Test(arguments: cases)
    func eachKeyMovesThePanesEdgeOnItsSideOutward(_ row: Case) throws {
        let start = Self.frames(row.layout)
        let before = try #require(start[row.pane])
        for key in row.keys {
            let after = try #require(Self.press(row.pane, key.direction, row.layout).map { Self.frames($0) }, "\(key.direction) moved nothing")
            let frame = try #require(after[row.pane])
            let (side, across, grows): (Side, [PaneID], Bool) = switch key.effect {
            case let .grows(side, across): (side, across, true)
            case let .shrinks(side, across): (side, across, false)
            }
            let axis: SplitAxis = side == .right || side == .left ? .horizontal : .vertical
            let change = Self.extent(frame, axis) - Self.extent(before, axis)
            #expect(grows ? change > 1 : change < -1, "\(key.direction) changed the pane's extent by \(change)")
            let (moved, opposite) = Self.moves(side, from: before, to: frame)
            let outward = side == .right || side == .bottom ? moved : -moved
            #expect(grows ? outward > 1 : outward < -1, "\(key.direction) moved the pane's \(side) side by \(moved)")
            #expect(abs(opposite) < 0.5, "\(key.direction) moved the side opposite the pane's \(side) side by \(opposite)")
            for (pane, was) in start where pane != row.pane {
                let now = try #require(after[pane])
                if across.contains(pane) {
                    let acrossChange = Self.extent(now, axis) - Self.extent(was, axis)
                    #expect(grows ? acrossChange < -1 : acrossChange > 1, "\(key.direction): \(pane), across the edge, changed by \(acrossChange)")
                } else {
                    #expect(abs(now.minX - was.minX) < 0.5 && abs(now.maxX - was.maxX) < 0.5 && abs(now.minY - was.minY) < 0.5
                            && abs(now.maxY - was.maxY) < 0.5, "\(key.direction): \(pane) \(was) -> \(now)")
                }
            }
        }
    }

    /// A pane alone on a split screen has no edge to move: every key is refused.
    @Test(arguments: [LayoutDirection.left, .right, .up, .down])
    func aLonePaneRefusesEveryKey(_ direction: LayoutDirection) {
        #expect(Self.press("a", direction, .splits(.leaf("a"))) == nil)
    }

    /// A strip column with no rows fills the window's height: Up and Down are refused.
    @Test(arguments: [LayoutDirection.up, .down])
    func aFullHeightColumnRefusesUpAndDown(_ direction: LayoutDirection) {
        let layout = Self.strip([Self.column("c0", 0.5, .leaf("p0")), Self.column("c1", 0.5, .leaf("p1"))])
        #expect(Self.press("p1", direction, layout) == nil)
    }
}
