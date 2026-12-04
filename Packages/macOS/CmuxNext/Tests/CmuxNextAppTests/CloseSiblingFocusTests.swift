import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Cmd-W on a pane that no surviving pane of the window's focus history can replace (close-focus.md, the pane rule):
/// the focus goes to the closed pane's close sibling, the first pane of the other side of its split, as the daemon's
/// own active pane does. Before, the app sent the reducer no siblings, so this step never ran in the app and the focus
/// went to the previous pane of the column. Driven through the real content controller, its focus coordinator and the
/// daemon store's trees: the panes beside A come from trees that no focus followed (a script's splits).
@Suite(.closesItsWindows)
@MainActor struct CloseSiblingFocusTests {
    private static func split(_ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
        .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: a, b: b)
    }

    /// The daemon's tree with `layout` (the same tabs as the first tree's), as its echo or a script's split brings it.
    private static func echo(_ layout: LayoutNode, in shown: PaneCloseControllerTests.Shown) {
        shown.services.daemon.store.apply(snapshot: PaneCloseControllerTests.splitTree(layout))
        shown.content.applyCurrent()
    }

    /// One column, X over A over S: `split(X, split(A, S))`. A (pane 1) is the only pane this window focused.
    @Test func cmdWOnAPaneNoOneElseWasFocusedInGoesToItsSplitSibling() throws {
        let shown = try PaneCloseControllerTests.Shown(tree: PaneCloseControllerTests.splitTree(.leaf(1)))
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        Self.echo(Self.split(.leaf(2), Self.split(.leaf(1), .leaf(3))), in: shown)
        #expect(shown.content.focus.currentState().pane == (try shown.key(1)), "set-up: the script's splits moved the focus")
        _ = try #require(try shown.controller(1).showPaneClose(), "A did not close in the key's turn")
        let (sibling, previous) = (try shown.key(3), try shown.key(2))
        #expect(shown.content.focus.currentState().pane == sibling,
                "focus: \(String(describing: shown.content.focus.state.pane)), S (the sibling) is \(sibling), X (the previous pane) \(previous)")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(3)), "the ring is not on the keys' pane")
        Self.echo(Self.split(.leaf(2), .leaf(3)), in: shown)
        #expect(shown.content.focus.currentState().pane == (try shown.key(3)), "the echo moved the focus")
    }
}
