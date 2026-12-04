import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

/// New Column through the real key turn (`WorkspaceContentController.createInKeysTurn`): the stand-in pane goes into the
/// store, the workspace applies it and mounts its pane, and the focus goes to it, all in one turn. In that turn the
/// new pane has no content: its terminal's surface is made on a later frame, within the one-new-surface budget
/// (`PaneSelectionPresenter`, "cold"). The pane still arrives as one motion from the frame that shows it:
/// - it shows its terminal's ground from that frame (never the window's colour), and its clip grows from the edge
///   that it shares with the column before it;
/// - with no camera move it grows on the split's spring; when the focus reveals it past the screen's edge in the same
///   turn, it grows on the camera's spring, so the camera and the pane land in one frame;
/// - no column that was there changes its width in any frame (columns keep their widths when a column is made);
/// - the daemon's echo, which gives the stand-in column the daemon's id with every pane in its place, comes during
///   the motion and ends nothing: the pane goes on growing and the camera goes on to the same place.
///
/// `PaneCommitMotionTests+Arrive` gave its new pane a content, so it could not see that the pane that the key makes
/// has none at the commit and did not move. Here the test drives the key's turn, and the pane is the one it makes.
@Suite(.closesItsWindows)
@MainActor struct NewColumnArrivesWithNoContentTests {
    static func hasDisplay() -> Bool { !NSScreen.screens.isEmpty }

    /// Where the new column is when the key's turn shows it: the strip's columns before (viewport fractions), each new
    /// column takes the width of the one before it.
    struct Shape: CustomTestStringConvertible, Sendable {
        let name: String
        let widths: [Double]
        /// The camera moves to show the new column in the key's turn.
        let reveals: Bool
        var testDescription: String { name }
    }

    nonisolated static let shapes = [
        Shape(name: "the new column fits in the view", widths: [0.4], reveals: false),
        Shape(name: "the new column is partly past the view's edge", widths: [0.4, 0.4], reveals: true),
        Shape(name: "the new column is past the view's edge", widths: [1], reveals: true),
    ]

    /// The daemon's tree of the columns `widths`, and with `echo` the new pane that the key made, under the daemon's own
    /// pane, tab and column ids, in a last column of `echo.width`.
    private static func tree(_ widths: [Double], echo: (pane: ProvisionalPane, width: Double)? = nil) -> DaemonTree {
        let ids = widths.indices.map { UInt64($0 + 1) }
        var panes = ids.map { PaneSnapshot(id: DaemonPaneID(rawValue: $0), tabs: [TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: $0), title: "~")]) }
        var columns = zip(ids, widths).map { id, width in
            ColumnSnapshot(id: CmuxNextDaemon.ColumnID(rawValue: 10 + id), width: width, layout: .leaf(DaemonPaneID(rawValue: id)))
        }
        if let echo {
            let id = UInt64(widths.count + 1)
            let tab = TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: id), tabResourceID: ResourceID(rawValue: echo.pane.tabID),
                                  terminalID: TerminalID(rawValue: echo.pane.terminalID), kind: .pty, cwd: nil)
            panes.append(PaneSnapshot(id: DaemonPaneID(rawValue: id), resourceID: ResourceID(rawValue: echo.pane.paneID), tabs: [tab]))
            columns.append(ColumnSnapshot(id: CmuxNextDaemon.ColumnID(rawValue: 10 + id), width: echo.width, layout: .leaf(DaemonPaneID(rawValue: id))))
        }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), columns: columns, panes: panes)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-column-arrives-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    /// A window of `shape`'s columns at rest, the focus in the last one, and then the key's turn of New Column
    /// (`WorkspaceContentController.newColumn` -> `createInKeysTurn`), without its send. `close` ends the window.
    private func keyTurn(_ shape: Shape) throws -> (content: WorkspaceContentController, root: LayoutRootView, screen: ScreenContentView,
                                                     made: PaneController, layer: CALayer, widths: [LayoutPaneID: CGFloat],
                                                     provisional: ProvisionalPane, width: Double, transaction: ClientTransactionID,
                                                     close: () -> Void) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        store.connectionState = .connected(try Self.connected())
        store.apply(snapshot: Self.tree(shape.widths))
        let workspace = try #require(store.workspaces.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let state = WindowState(record: record)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 1200, height: 700), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = WorkspaceContentController(workspace: workspace, daemon: services.daemon, services: services, state: state)
        let close = { MotionTrace.stop(); withExtendedLifetime((services, state)) { content.teardown(); window.close() } }
        content.contentView.frame = NSRect(x: 0, y: 0, width: 1200, height: 700)
        window.contentView = content.contentView
        window.orderFrontRegardless()
        let root = content.layoutView
        // The panes move at a commit, as with the app's pane animations on; the test is the layout's clock.
        root.context.reduceMotionOverride = false
        root.context.commitMotionOverride = true
        root.driver.isManual = true
        root.driver.detach()
        root.driver.attach(to: root)
        content.layoutModel.newColumnWidthModeOverride = .matchCurrent
        content.applyCurrent()
        content.contentView.layoutSubtreeIfNeeded()
        // The person works in the last column: New Column opens after it.
        let last = try #require(content.handles.paneIDs[DaemonPaneID(rawValue: UInt64(shape.widths.count))])
        content.focus.send(.focusPane(last.rawValue, source: .programmatic))
        Self.land(root)
        let screen = try #require(root.context.hosts[last]?.superview as? ScreenContentView, "SETUP: the last column's pane does not show")
        try #require(!PaneCommitMotionTests.inFlight(screen), "SETUP: the screen does not rest before the key")
        let widths = content.panes.keys.reduce(into: [LayoutPaneID: CGFloat]()) { $0[$1] = root.context.hosts[$1]?.layer?.frame.width }
        MotionTrace.start()

        let width = content.layoutModel.newColumnWidth(nextTo: last)
        let provisional = ProvisionalPane(columnWidth: width, left: false)
        content.focus.expect(.tab(provisional.tabID), generation: content.beginFocusIntent())
        let anchor = try #require(content.panes[last]?.pane.handle)
        let transaction = ClientTransactionID.generate()
        store.intend(.splitPane(pane: anchor, direction: .right, ratio: 0.5, provisional: provisional.opening(in: nil)), transaction: transaction)
        content.applyCurrent()

        let made = try #require(content.panes.values.first { $0.pane.handle == provisional.handle }, "the key's turn did not mount the new pane")
        try #require(!made.view.hostsContent, "SETUP: the new pane has content in the key's turn; the key path makes it on a later frame")
        try #require(content.layoutModel.focusedPane == made.layoutPaneID, "SETUP: the focus did not go to the new pane in the key's turn")
        let layer = try #require(root.context.hosts[made.layoutPaneID]?.layer, "the key's turn shows no host for the new pane")
        return (content, root, screen, made, layer, widths, provisional, width, transaction, close)
    }

    private static func land(_ root: LayoutRootView) { var frames = 0; while frames < 600, root.advanceFrame(PaneCommitMotionTests.dt) { frames += 1 } }

    /// Columns keep their widths: no pane that was there shows another width, in its model or on screen.
    private static func keptWidths(_ widths: [LayoutPaneID: CGFloat], _ root: LayoutRootView, _ when: String) {
        for (pane, width) in widths {
            guard let shown = root.context.hosts[pane]?.layer else { continue }
            let now = shown.presentation()?.frame.width ?? shown.frame.width
            #expect(abs(shown.frame.width - width) < 0.5 && abs(now - width) < 0.5, "\(when): a column that was there is \(now) wide, not \(width)")
        }
    }

    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: shapes)
    func aNewColumnWithNoContentGrowsInFromTheColumnBeforeIt(_ shape: Shape) throws {
        let turn = try keyTurn(shape)
        defer { turn.close() }
        let (root, screen, layer) = (turn.root, turn.screen, turn.layer)
        #expect(turn.made.view.contentHost.waitingGround != nil, "the new pane shows the window's colour, not its terminal's ground, until its surface comes")
        #expect(turn.made.view.contentHost.waitsForContent, "the new pane's area does not say that it waits for its terminal")
        let notes = MotionTrace.notes.map { $0.text }.filter { $0.hasPrefix("layout.commit") }
        #expect(notes.contains { $0.contains(" comes with no content") }, "no note says that the new pane comes with no content and moves: \(notes)")

        let move = PaneCommitMotionTests.move(of: layer)
        #expect(move.moves, "the new pane has no move on its layer: it shows whole in the frame that shows New Column. Notes: \(notes)")
        let end = layer.frame
        #expect(abs(move.start.size.width) < 1 && abs(move.start.origin.x - end.minX) < 1 && abs(move.start.height - end.height) < 1,
                "the new column's move starts at \(move.start): not with no width on its leading edge \(end.minX), at its height")
        let reveals = PaneCommitMotion.cameraMoves(on: screen)
        #expect(reveals == shape.reveals, "the camera moves in the key's turn: \(reveals), expected \(shape.reveals)")
        let spring: MotionSpring = shape.reveals ? .scroll : .split
        let time = Motion.panes.spring(spring).settlingTime(within: PaneCommitMotion.rest)
        #expect(move.moves && move.animations.allSatisfy { abs($0.duration - time) < 0.001 },
                "the new pane's move is not on the \(spring) spring (\(time) s): \(move.animations.map(\.duration))")

        // Columns keep their widths: at the commit, in each frame of the motion, and at its end.
        Self.keptWidths(turn.widths, root, "the frame that shows New Column")
        for pane in turn.widths.keys {
            guard let shown = root.context.hosts[pane]?.layer else { continue }
            let kept = PaneCommitMotionTests.move(of: shown)
            #expect(abs(kept.start.width - kept.end.width) < 0.5, "a column that was there changes its width in its move: \(kept.start) -> \(kept.end)")
        }
        var ticks = 0
        while PaneCommitMotionTests.inFlight(screen), ticks < 600 {
            _ = root.advanceFrame(PaneCommitMotionTests.dt)
            Self.keptWidths(turn.widths, root, "frame \(ticks + 1) of the motion")
            ticks += 1
        }
        #expect(ticks > 3, "the new pane's move took \(ticks) frames: it pops in")
        Self.land(root)
        Self.keptWidths(turn.widths, root, "the end of the motion")
        #expect(abs(layer.frame.width - end.width) < 0.5, "the new column ends \(layer.frame.width) wide, not \(end.width)")
    }

    /// The daemon's echo comes two frames into the motion. It gives the stand-in column the daemon's id, and every pane
    /// stays where it is: the new pane keeps its move, the camera keeps its target, and the motion lands as before.
    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: shapes)
    func theDaemonsEchoOfTheNewColumnDuringItsMotionEndsNothing(_ shape: Shape) throws {
        let turn = try keyTurn(shape)
        defer { turn.close() }
        let (content, root, screen, layer) = (turn.content, turn.root, turn.screen, turn.layer)
        let end = layer.frame
        try #require(PaneCommitMotionTests.move(of: layer).moves, "SETUP: the new pane does not move at the key's commit")
        for _ in 0..<2 { _ = root.advanceFrame(PaneCommitMotionTests.dt) }
        try #require(PaneCommitMotionTests.inFlight(screen), "SETUP: the motion ended before the echo")
        let column = screen.layout.column(containing: turn.made.layoutPaneID)?.id
        let camera = (value: screen.scroll.value, target: screen.scroll.target)

        let store = content.daemon.store
        store.apply(snapshot: Self.tree(shape.widths, echo: (turn.provisional, turn.width)))
        store.settleIntentOnEcho(turn.transaction, needsResync: false, sequence: nil)
        content.applyCurrent()
        content.contentView.layoutSubtreeIfNeeded()

        let pane = try #require(content.panes.first { $0.value.pane.resourceID?.rawValue == turn.provisional.paneID }?.key,
                                "SETUP: the echo does not show the new pane")
        try #require(pane == turn.made.layoutPaneID, "SETUP: the echo shows the new pane under another layout id")
        let renamed = screen.layout.column(containing: pane)?.id
        try #require(renamed != nil && renamed != column, "SETUP: the echo did not give the new column the daemon's id (\(String(describing: renamed)))")
        let notes = MotionTrace.notes.map { $0.text }.filter { $0.hasPrefix("layout.commit") }
        #expect(!notes.contains { $0.contains("ends early") }, "the echo ended the motion in flight: \(notes)")
        #expect(PaneCommitMotionTests.inFlight(screen), "the motion is not in flight after the echo")
        #expect(PaneCommitMotionTests.move(of: layer).moves, "the new pane lost its move at the echo: it shows whole from the echo's frame")
        #expect(abs(screen.scroll.target - camera.target) < 0.5 && abs(screen.scroll.value - camera.value) < 0.5,
                "the camera jumped at the echo: \(camera) -> (\(screen.scroll.value), \(screen.scroll.target))")
        Self.keptWidths(turn.widths, root, "the frame of the echo")
        Self.land(root)
        Self.keptWidths(turn.widths, root, "the end of the motion")
        #expect(abs(layer.frame.width - end.width) < 0.5 && abs(layer.frame.minX - end.minX) < 0.5,
                "the new column ends at \(layer.frame), not at \(end)")
    }
}
