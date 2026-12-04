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
/// - no column that was there changes its width in any frame (columns keep their widths when a column is made).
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

    private static func tree(_ widths: [Double]) -> DaemonTree {
        let ids = widths.indices.map { UInt64($0 + 1) }
        let panes = ids.map { PaneSnapshot(id: DaemonPaneID(rawValue: $0), tabs: [TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: $0), title: "~")]) }
        let columns = zip(ids, widths).map { id, width in
            ColumnSnapshot(id: CmuxNextDaemon.ColumnID(rawValue: 10 + id), width: width, layout: .leaf(DaemonPaneID(rawValue: id)))
        }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(DaemonPaneID(rawValue: 1)), columns: columns, panes: panes)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"new-column-arrives-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: shapes)
    func aNewColumnWithNoContentGrowsInFromTheColumnBeforeIt(_ shape: Shape) throws {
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
        defer { MotionTrace.stop(); withExtendedLifetime((services, state)) { content.teardown(); window.close() } }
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
        func land() { var frames = 0; while frames < 600, root.advanceFrame(PaneCommitMotionTests.dt) { frames += 1 } }
        // The person works in the last column: New Column opens after it.
        let last = try #require(content.handles.paneIDs[DaemonPaneID(rawValue: UInt64(shape.widths.count))])
        content.focus.send(.focusPane(last.rawValue, source: .programmatic))
        land()
        let screen = try #require(root.context.hosts[last]?.superview as? ScreenContentView, "SETUP: the last column's pane does not show")
        try #require(!PaneCommitMotionTests.inFlight(screen), "SETUP: the screen does not rest before the key")
        let widths = content.panes.keys.reduce(into: [LayoutPaneID: CGFloat]()) { $0[$1] = root.context.hosts[$1]?.layer?.frame.width }
        MotionTrace.start()

        // The key's turn of New Column (`WorkspaceContentController.newColumn` -> `createInKeysTurn`), without its send.
        let provisional = ProvisionalPane(columnWidth: content.layoutModel.newColumnWidth(nextTo: last), left: false)
        content.focus.expect(.tab(provisional.tabID), generation: content.beginFocusIntent())
        let anchor = try #require(content.panes[last]?.pane.handle)
        store.intend(.splitPane(pane: anchor, direction: .right, ratio: 0.5, provisional: provisional.opening(in: nil)),
                     transaction: ClientTransactionID.generate())
        content.applyCurrent()

        let made = try #require(content.panes.values.first { $0.pane.handle == provisional.handle }, "the key's turn did not mount the new pane")
        try #require(!made.view.hostsContent, "SETUP: the new pane has content in the key's turn; the key path makes it on a later frame")
        try #require(content.layoutModel.focusedPane == made.layoutPaneID, "SETUP: the focus did not go to the new pane in the key's turn")
        let host = try #require(root.context.hosts[made.layoutPaneID], "the key's turn shows no host for the new pane")
        let layer = try #require(host.layer)
        #expect(made.view.contentHost.waitingGround != nil, "the new pane shows the window's colour, not its terminal's ground, until its surface comes")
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
        func keptWidths(_ when: String) {
            for (pane, width) in widths {
                guard let shown = root.context.hosts[pane]?.layer else { continue }
                let now = shown.presentation()?.frame.width ?? shown.frame.width
                #expect(abs(shown.frame.width - width) < 0.5 && abs(now - width) < 0.5, "\(when): a column that was there is \(now) wide, not \(width)")
            }
        }
        keptWidths("the frame that shows New Column")
        for pane in widths.keys {
            guard let shown = root.context.hosts[pane]?.layer else { continue }
            let kept = PaneCommitMotionTests.move(of: shown)
            #expect(abs(kept.start.width - kept.end.width) < 0.5, "a column that was there changes its width in its move: \(kept.start) -> \(kept.end)")
        }
        var ticks = 0
        while PaneCommitMotionTests.inFlight(screen), ticks < 600 {
            _ = root.advanceFrame(PaneCommitMotionTests.dt)
            keptWidths("frame \(ticks + 1) of the motion")
            ticks += 1
        }
        #expect(ticks > 3, "the new pane's move took \(ticks) frames: it pops in")
        land()
        keptWidths("the end of the motion")
        #expect(abs(layer.frame.width - end.width) < 0.5, "the new column ends \(layer.frame.width) wide, not \(end.width)")
    }
}
