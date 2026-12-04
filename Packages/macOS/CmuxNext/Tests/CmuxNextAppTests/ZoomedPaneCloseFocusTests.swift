import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

// CmuxNextLayout has its own PaneID; the daemon tree takes the daemon's.
private typealias DaemonPaneID = CmuxNextDaemon.PaneID

/// Cmd-W on a pane that Toggle Pane Zoom shows alone (close-focus.md, `layout.closeFocus`): the focus goes to the pane
/// this window used last on that screen, as it does with no zoom. A zoom hides the screen's other panes; it does not
/// close them, so they stay in the window's focus history. Driven through the real content controller, its focus
/// coordinator and the daemon store's trees, as the running app gets them: the zoom is a tree with `zoomed_pane`, and
/// the close of the zoomed pane is the daemon's tree without it (a zoomed screen shows no close of its own).
@Suite(.closesItsWindows)
@MainActor struct ZoomedPaneCloseFocusTests {
    /// Four columns A B C D (panes 1 to 4), `zoomed` shown alone; `gone` left the tree.
    private static func tree(zoomed: UInt64? = nil, without gone: UInt64? = nil) -> DaemonTree {
        let all = [ColumnSnapshot(id: 11, width: 0.25, layout: .leaf(1)), ColumnSnapshot(id: 12, width: 0.25, layout: .leaf(2)),
                   ColumnSnapshot(id: 13, width: 0.25, layout: .leaf(3)), ColumnSnapshot(id: 14, width: 0.25, layout: .leaf(4))]
        // Typed: compared with the optional `gone`, a bare literal would be inferred as [UInt64?].
        let order: [UInt64] = [1, 2, 3, 4]
        let ids: [UInt64] = order.filter { $0 != gone }
        let columns = zip(order, all).filter { $0.0 != gone }.map(\.1)
        let panes = ids.map { PaneSnapshot(id: DaemonPaneID(rawValue: $0), tabs: [TabSnapshot(surface: SurfaceID(rawValue: $0), title: "~")]) }
        let screen = ScreenSnapshot(id: 1, zoomedPane: zoomed.map { DaemonPaneID(rawValue: $0) }, layout: .leaf(DaemonPaneID(rawValue: ids[0])),
                                    columns: columns, panes: panes)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func show(_ tree: DaemonTree, in shown: PaneCloseControllerTests.Shown) {
        shown.services.daemon.store.apply(snapshot: tree)
        shown.content.applyCurrent()
    }

    /// The keys visit C, B, A, B, C, D, C (the running app's V3 walk), so the pane used last before C is D.
    private static func walked() throws -> PaneCloseControllerTests.Shown {
        let shown = try PaneCloseControllerTests.Shown(tree: tree())
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        for pane: UInt64 in [3, 2, 1, 2, 3, 4, 3] { try shown.focus(pane) }
        return shown
    }

    /// V3 in the running app: zoom C, then Cmd-W. The focus went to A (the first pane), not D.
    @Test func cmdWOnAZoomedPaneGoesToThePaneUsedLast() throws {
        let shown = try Self.walked()
        defer { shown.end() }
        let (c, d) = (try shown.key(3), try shown.key(4))
        Self.show(Self.tree(zoomed: 3), in: shown)
        #expect(shown.content.focus.currentState().pane == c, "set-up: the zoom moved the focus")
        Self.show(Self.tree(without: 3), in: shown)
        #expect(shown.content.focus.currentState().pane == d, "focus: \(String(describing: shown.content.focus.state.pane)), D is \(d)")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == d, "the ring is not on the keys' pane")
    }

    /// A zoom and an unzoom leave the history as it was: Cmd-W on C afterwards still goes to D.
    @Test func cmdWAfterAZoomAndAnUnzoomGoesToThePaneUsedLast() throws {
        let shown = try Self.walked()
        defer { shown.end() }
        let d = try shown.key(4)
        Self.show(Self.tree(zoomed: 3), in: shown)
        Self.show(Self.tree(), in: shown)
        let closer = try shown.controller(3)
        _ = try #require(closer.showPaneClose(), "C did not close in the key's turn")
        #expect(shown.content.focus.currentState().pane == d, "focus: \(String(describing: shown.content.focus.state.pane)), D is \(d)")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == d, "the ring is not on the keys' pane")
        Self.show(Self.tree(without: 3), in: shown)
        #expect(shown.content.focus.currentState().pane == d, "the echo moved the focus")
    }
}
