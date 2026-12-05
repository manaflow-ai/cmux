import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Cmd-W on a pane that no surviving pane of the window's focus history can replace (close-focus.md, the pane rule):
/// the focus goes to the closed pane's split sibling, taken from the tree of the closed pane's own row (a split screen's
/// one tree, a column row's own tree); a pane alone in its row has none, and the focus goes to the previous pane of
/// the column. Driven through the real content controller, its focus coordinator and the daemon store's trees: the
/// panes beside the closed pane come from trees that no focus followed (a script's splits).
@Suite(.closesItsWindows)
@MainActor struct CloseSiblingFocusTests {
    static func down(_ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
        .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: a, b: b)
    }

    static func right(_ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
        .split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: a, b: b)
    }

    /// The daemon's split screen with `layout` (the same tabs as the first tree's), as its echo or a script's split brings it.
    @MainActor static func echo(_ layout: LayoutNode, in shown: PaneCloseControllerTests.Shown) {
        shown.services.daemon.store.apply(snapshot: PaneCloseControllerTests.splitTree(layout))
        shown.content.applyCurrent()
    }

    static func rows(_ rows: [(UInt64, Int, LayoutNode)]) -> [ColumnSnapshot] {
        [PaneCloseControllerTests.column(10, width: 1, rows: rows.map { PaneCloseControllerTests.row($0.0, $0.1, $0.2) })]
    }

    /// Where pane 1 closes, the only pane this window focused. The close rule gives `successor`: the split sibling in
    /// pane 1's own row tree, else the previous pane of the column. `other` is the pane the other candidate names.
    enum Shape: String, CaseIterable, Sendable {
        /// A split screen: `split(X, split(A, S))`, X = 2, A = 1, S = 3.
        case splitScreen
        /// A column of two rows, `[P | Q]` over `[R]`: P = 2, Q = 3, R = 1. R is alone in its row: no sibling, so Q, the
        /// previous pane of the column, not P (the compat chain `split(split(P, Q), R)` would name P).
        case loneRowUnderASplitRow
        /// A column of three rows, `[P]`, `[Q]`, `[R]`: each pane is alone in its row, so Q, the previous pane, not P.
        case threeRows

        private typealias Suite = CloseSiblingFocusTests

        var successor: UInt64 { 3 }
        var other: UInt64 { 2 }

        @MainActor func shown() throws -> PaneCloseControllerTests.Shown {
            switch self {
            case .splitScreen: try PaneCloseControllerTests.Shown(tree: PaneCloseControllerTests.splitTree(.leaf(1)))
            case .loneRowUnderASplitRow, .threeRows: try PaneCloseControllerTests.Shown(Suite.rows([(21, 1000, .leaf(1))]))
            }
        }

        /// The script's splits, as the daemon's tree brings them.
        @MainActor func split(_ shown: PaneCloseControllerTests.Shown) {
            switch self {
            case .splitScreen: Suite.echo(Suite.down(.leaf(2), Suite.down(.leaf(1), .leaf(3))), in: shown)
            case .loneRowUnderASplitRow: shown.echo(Suite.rows([(21, 500, Suite.right(.leaf(2), .leaf(3))), (22, 500, .leaf(1))]))
            case .threeRows: shown.echo(Suite.rows([(21, 300, .leaf(2)), (22, 300, .leaf(3)), (23, 400, .leaf(1))]))
            }
        }

        /// The daemon's tree without pane 1.
        @MainActor func closed(_ shown: PaneCloseControllerTests.Shown) {
            switch self {
            case .splitScreen: Suite.echo(Suite.down(.leaf(2), .leaf(3)), in: shown)
            case .loneRowUnderASplitRow: shown.echo(Suite.rows([(21, 1000, Suite.right(.leaf(2), .leaf(3)))]))
            case .threeRows: shown.echo(Suite.rows([(21, 500, .leaf(2)), (22, 500, .leaf(3))]))
            }
        }
    }

    @Test(arguments: Shape.allCases)
    func cmdWOnAPaneNoOneElseWasFocusedInGoesToItsRowSiblingElseThePreviousPane(_ shape: Shape) throws {
        let shown = try shape.shown()
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        shape.split(shown)
        #expect(shown.content.focus.currentState().pane == (try shown.key(1)), "set-up: the script's splits moved the focus")
        _ = try #require(try shown.controller(1).showPaneClose(), "pane 1 did not close in the key's turn")
        let (successor, other) = (try shown.key(shape.successor), try shown.key(shape.other))
        #expect(shown.content.focus.currentState().pane == successor,
                "focus: \(String(describing: shown.content.focus.state.pane)), the successor is \(successor), the other pane \(other)")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == successor, "the ring is not on the keys' pane")
        shape.closed(shown)
        #expect(shown.content.focus.currentState().pane == successor, "the echo moved the focus")
    }

    /// `split(split(X, Y), split(T, Z))`, T focused and the only pane in the history. Z closes in the background, then T
    /// closes before Z's echo. The held topology drops Z and rewrites the siblings that named Z: T's sibling was Z, and
    /// Z's own was T, so T has none left. T's close then takes the previous pane of the column, Y, not X.
    @Test func aSecondCloseBeforeTheFirstOnesEchoTakesTheSiblingsOfTheHeldTopology() throws {
        let shown = try PaneCloseControllerTests.Shown(tree: PaneCloseControllerTests.splitTree(.leaf(1)))
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        Self.echo(Self.down(Self.right(.leaf(2), .leaf(3)), Self.right(.leaf(1), .leaf(4))), in: shown)
        _ = try #require(try shown.controller(4).showPaneClose(), "Z did not close in its turn")
        #expect(shown.content.focus.currentState().pane == (try shown.key(1)), "the background close moved the focus")
        _ = try #require(try shown.controller(1).showPaneClose(), "T did not close in the key's turn")
        let (x, y) = (try shown.key(2), try shown.key(3))
        #expect(shown.content.focus.currentState().pane == y, "focus: \(String(describing: shown.content.focus.state.pane)), Y is \(y), X \(x)")
        Self.echo(Self.right(.leaf(2), .leaf(3)), in: shown)
        #expect(shown.content.focus.currentState().pane == y, "the echo moved the focus")
    }
}
