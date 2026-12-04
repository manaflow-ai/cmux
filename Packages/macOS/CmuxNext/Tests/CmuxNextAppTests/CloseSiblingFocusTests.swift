import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Cmd-W on a pane that no surviving pane of the window's focus history can replace (close-focus.md, the pane rule):
/// the focus goes to the closed pane's close sibling, the pane the daemon's own active pane goes to (`close_sibling`:
/// `sibling_of` on the column's tree, for a column with rows its compat chain). Before, the app sent the reducer no
/// siblings, or siblings of each row's own tree, so the focus went to the previous pane of the column while the
/// daemon's went to the sibling. Driven through the real content controller, its focus coordinator and the daemon
/// store's trees: the panes beside the closed pane come from trees that no focus followed (a script's splits).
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

    /// Where pane 1 closes, the only pane this window focused. The daemon's `close_sibling` gives `sibling`; the
    /// previous pane of the column (what the app gave without the right siblings) is `previous`.
    enum Shape: String, CaseIterable, Sendable {
        /// A split screen: `split(X, split(A, S))`, X = 2, A = 1, S = 3.
        case splitScreen
        /// A column of two rows, `[P | Q]` over `[R]`: P = 2, Q = 3, R = 1. The compat chain is `split(split(P, Q), R)`.
        case loneRowUnderASplitRow
        /// A column of three rows, `[P]`, `[Q]`, `[R]`: the compat chain is `split(split(P, Q), R)`.
        case threeRows

        private typealias Suite = CloseSiblingFocusTests

        var sibling: UInt64 { self == .splitScreen ? 3 : 2 }
        var previous: UInt64 { self == .splitScreen ? 2 : 3 }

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
    func cmdWOnAPaneNoOneElseWasFocusedInGoesToItsSplitSibling(_ shape: Shape) throws {
        let shown = try shape.shown()
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        shape.split(shown)
        #expect(shown.content.focus.currentState().pane == (try shown.key(1)), "set-up: the script's splits moved the focus")
        _ = try #require(try shown.controller(1).showPaneClose(), "pane 1 did not close in the key's turn")
        let (sibling, previous) = (try shown.key(shape.sibling), try shown.key(shape.previous))
        #expect(shown.content.focus.currentState().pane == sibling,
                "focus: \(String(describing: shown.content.focus.state.pane)), the sibling is \(sibling), the previous pane \(previous)")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == sibling, "the ring is not on the keys' pane")
        shape.closed(shown)
        #expect(shown.content.focus.currentState().pane == sibling, "the echo moved the focus")
    }

    /// `split(split(X, Y), split(T, Z))`, T focused and the only pane in the history. Z closes in the background, then T
    /// closes before Z's echo: the daemon's tree is `split(split(X, Y), T)` by then, so its pick for T is X. The siblings
    /// the topology carries must be those of the tree without Z (T's was Z), else the app falls back to Y.
    @Test func aSecondCloseBeforeTheFirstOnesEchoUsesTheSiblingsOfTheTreeWithoutTheFirst() throws {
        let shown = try PaneCloseControllerTests.Shown(tree: PaneCloseControllerTests.splitTree(.leaf(1)))
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        Self.echo(Self.down(Self.right(.leaf(2), .leaf(3)), Self.right(.leaf(1), .leaf(4))), in: shown)
        _ = try #require(try shown.controller(4).showPaneClose(), "Z did not close in its turn")
        #expect(shown.content.focus.currentState().pane == (try shown.key(1)), "the background close moved the focus")
        _ = try #require(try shown.controller(1).showPaneClose(), "T did not close in the key's turn")
        let (x, y) = (try shown.key(2), try shown.key(3))
        #expect(shown.content.focus.currentState().pane == x, "focus: \(String(describing: shown.content.focus.state.pane)), X is \(x), Y \(y)")
        Self.echo(Self.right(.leaf(2), .leaf(3)), in: shown)
        #expect(shown.content.focus.currentState().pane == x, "the echo moved the focus")
    }
}
