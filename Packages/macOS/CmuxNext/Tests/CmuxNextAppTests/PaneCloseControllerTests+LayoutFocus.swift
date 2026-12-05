import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextLayout
import Testing

/// `PaneCloseControllerTests`, the layout's focus at a close: the ring and the camera go to the pane that takes the
/// keys, also when the layout's focus was on the pane that closes and the keys were elsewhere.
extension PaneCloseControllerTests {
    /// Cmd-W regression: the layout's focus (its ring, its camera) was on B while the keys were on C.
    /// B closes: the layout took a pick of its own (A, the column left of B) and the coordinator kept C,
    /// so the ring and the camera went to one pane and the keys to another. The layout shows the
    /// coordinator's pane now, whichever pane it had, and the echo keeps it.
    @Test func aCloseOfTheLayoutsFocusedPaneShowsTheKeysPaneNotAThird() throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.34, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.33, layout: .leaf(2)),
                       ColumnSnapshot(id: 12, width: 0.33, layout: .leaf(3))]
        let shown = try Shown(columns)
        defer { shown.end() }
        try shown.focus(3)
        shown.content.layoutModel.focus(LayoutPaneID(try shown.key(2)), notify: false)
        _ = try #require(try shown.controller(2).showPaneClose(), "B did not close in the key's turn")
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "a close of a pane without the keys moved them")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(3)),
                "layout focus: \(String(describing: shown.content.layoutModel.focusedPane))")
        shown.echo([columns[0], columns[2]])
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(3)))
    }
}
