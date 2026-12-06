import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

/// New Column and New Row through the action that the key runs, in a window of the app (`newColumn`, `newRow`, then
/// `WorkspaceContentController.createInKeysTurn`): the stand-in pane goes into the store, the workspace applies it and
/// mounts its pane, and the focus goes to it, all in one turn. The daemon's connection never answers, so no reply
/// comes in that turn (the rig of `PaneVerbsKeyTurnTests`). In
/// that turn the new pane has no content: its terminal's surface is made on a later frame, within the one-new-surface
/// budget (`PaneSelectionPresenter`, "cold"). The pane still arrives as one motion from the frame that shows it:
/// - it waits for its terminal (with its terminal's ground in an opaque window, with none in a see-through one), and
///   its clip grows from the edge that it shares with the pane before it;
/// - it grows on the split's spring, also when the focus reveals it past the screen's edge in the same turn (the
///   strip's camera, or a column's row camera): the camera moves on its own spring;
/// - no pane that was there changes its size (columns and rows keep their sizes when one is made);
/// - the daemon's echo, which gives the stand-in column or row the daemon's id with every pane in its place, comes
///   during the motion and ends nothing: the pane goes on growing, each divider line goes on moving, and the camera
///   goes on to the same place.
///
/// `PaneCommitMotionTests+Arrive` gave its new pane a content, so it could not see that the pane that the key makes
/// has none at the commit and did not move. Here the test drives the key's turn, and the pane is the one it makes.
@Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(2)))
@MainActor struct NewColumnArrivesWithNoContentTests {
    static func hasDisplay() -> Bool { !NSScreen.screens.isEmpty }

    /// The screen when the key's turn runs: its strip's columns (viewport fractions; none: a screen of splits), the
    /// column of the focus, and what the key makes there.
    struct Shape: CustomTestStringConvertible, Sendable {
        let name: String
        let widths: [Double]
        var focus = 0
        /// New Row below the focused pane, else New Column after its column.
        var row = false
        /// A camera moves to show the new pane in the key's turn.
        let reveals: Bool
        /// The window's background opacity is under 1: a terminal paints no ground of its own.
        var seeThrough = false
        /// The echo renames a divider line that draws at rest and moves in the motion.
        var renamesALine = false
        var testDescription: String { name }
    }

    nonisolated static let columns = [
        Shape(name: "the new column fits in the view", widths: [0.4], reveals: false),
        Shape(name: "the new column is partly past the view's edge", widths: [0.4, 0.4], focus: 1, reveals: true),
        Shape(name: "the new column is past the view's edge", widths: [1], reveals: true),
        Shape(name: "the new column comes in the middle of the strip", widths: [0.3, 0.3], reveals: false, renamesALine: true),
        Shape(name: "the new column fits in a see-through window", widths: [0.4], reveals: false, seeThrough: true),
    ]
    nonisolated static let rows = [
        Shape(name: "a new row in a column", widths: [0.5, 0.5], row: true, reveals: true, renamesALine: true),
        Shape(name: "a new row on a screen of splits", widths: [], row: true, reveals: true, renamesALine: true),
    ]
    nonisolated static let shapes = columns + rows

    private static let workspace = "new-pane-arrives"

    /// The daemon's tree of `shape`'s screen. With `echo`, its reply to the key's create, in the shape that cmux-tui
    /// sends (cmux-tui-core `insert_layout_column_beside`, `insert_layout_row_below`, `resource_screen.rs`
    /// `public_viewport_node`): the new pane under the daemon's pane, tab and column or row ids; widths as 32-bit
    /// floats; a column of 2 or more rows lists them, with the compat chain of Down splits named by the row ids (the
    /// first row of a column that had none is 1000 high, and a screen of splits becomes one column of width 1).
    private static func tree(_ shape: Shape, echo: (pane: ProvisionalPane, size: Double)? = nil) -> DaemonTree {
        let count = max(shape.widths.count, 1), ids = (1...count).map(UInt64.init)
        var panes = ids.map { PaneSnapshot(id: DaemonPaneID(rawValue: $0), tabs: [TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: $0), title: "~")]) }
        func column(_ id: UInt64, _ width: Double, _ pane: UInt64) -> ColumnSnapshot {
            ColumnSnapshot(id: DaemonColumnID(rawValue: 10 + id), width: Double(Float(width)), layout: .leaf(DaemonPaneID(rawValue: pane)))
        }
        var columns = zip(ids, shape.widths).map { column($0, $1, $0) }
        if let echo {
            let id = UInt64(count + 1), focus = UInt64(shape.focus + 1)
            let tab = TabSnapshot(surface: CmuxNextDaemon.SurfaceID(rawValue: id), tabResourceID: ResourceID(rawValue: echo.pane.tabID),
                                  terminalID: TerminalID(rawValue: echo.pane.terminalID), kind: .pty, cwd: nil)
            panes.append(PaneSnapshot(id: DaemonPaneID(rawValue: id), resourceID: ResourceID(rawValue: echo.pane.paneID), tabs: [tab]))
            if !shape.row {
                columns.insert(column(id, echo.size, id), at: shape.focus + 1)
            } else {
                let rows = [RowSnapshot(id: DaemonRowID(rawValue: 21), height: 1000, layout: .leaf(DaemonPaneID(rawValue: focus))),
                            RowSnapshot(id: DaemonRowID(rawValue: 22), height: Int(echo.size), layout: .leaf(DaemonPaneID(rawValue: id)))]
                let chain: LayoutNode = .split(id: DaemonSplitID(rawValue: 22), resourceID: nil, direction: .down,
                                               ratio: Double(Float(1000) / Float(1000 + Int(echo.size))), a: rows[0].layout, b: rows[1].layout)
                let base = shape.widths.isEmpty ? column(id + 10, 1, focus) : columns[shape.focus]
                let placed = ColumnSnapshot(id: base.id, width: base.width, layout: chain, rows: rows)
                if shape.widths.isEmpty { columns = [placed] } else { columns[shape.focus] = placed }
            }
        }
        let screen = ScreenSnapshot(id: 1, active: true, activePane: DaemonPaneID(rawValue: UInt64(shape.focus + 1)), layout: .leaf(1),
                                    columns: columns, panes: panes)
        var tree = DaemonTree(registryID: "s-local", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: workspace), name: "new pane", screens: [screen]),
        ])
        tree.personal = PersonalState(workspaces: [PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: workspace), index: 0)])
        return tree
    }

    struct Turn {
        let services: AppServices, controller: WindowController
        let content: WorkspaceContentController, root: LayoutRootView, screen: ScreenContentView, made: PaneController, layer: CALayer
        /// Each pane that was there, with its frame at rest before the key.
        let frames: [LayoutPaneID: CGRect]
        let anchor: LayoutPaneID, provisional: ProvisionalPane, size: Double, transaction: ClientTransactionID
        let theme: ThemeInput, seeThrough: Bool

        func close() {
            MotionTrace.stop()
            controller.teardown()
            controller.window?.close()
            services.daemon.shutdownConnection()
            if seeThrough { _ = ThemeScope.app.store.apply(theme) }
        }
    }

    /// A window of the app showing `shape`'s screen at rest, the focus in its column, and a daemon connection that
    /// never answers; then the action of the key, New Column (`newColumn`) or New Row (`newRow`), run at that pane.
    private func keyTurn(_ shape: Shape) async throws -> Turn {
        _ = NSApplication.shared
        let theme = ThemeScope.app.store.input
        if shape.seeThrough { _ = ThemeScope.app.store.apply(ThemeBridge.input(WindowBackgroundOpacityTests.ghostty(opacity: 0.6, blur: 0))) }
        // A setup that fails closes its window and puts the theme back: one failure does not hide behind another.
        var opened: (AppServices, WindowController)?
        do {
            let services = AppServices(environment: AppEnvironment.current([:]))
            AppActions.bind(services)
            services.windows.ordersWindowsIn = false
            let capabilities = [DaemonCapability.splitClientKeys, .rowClientKeys, .rows].map(\.rawValue)
            let identity = DaemonIdentity(capabilities: capabilities, generation: DaemonGeneration(rawValue: "new-pane-arrives"))
            let connection = DaemonConnection(endpoint: .init(socketPath: "/tmp/cmux-new-pane-\(UUID().uuidString.prefix(8)).sock"))
            services.daemon.start(first: { .success((connection, identity)) }, makeConnection: { connection })
            await services.daemon.firstConnection()
            let store = services.daemon.store
            store.noteHandshake(identity)
            store.connectionState = .connected(identity)
            store.apply(snapshot: Self.tree(shape))
            let count = max(shape.widths.count, 1)
            let controller = try #require(services.windows.openWindow(workspaces: [Self.workspace], frame: CGRect(x: 200, y: 200, width: 1200, height: 700)))
            opened = (services, controller)
            // test-wait: the window shows the workspace's panes once its content controller builds them.
            for _ in 0..<200 where controller.workspaceContent?.panes.count != count { try await Task.sleep(for: .milliseconds(10)) }
            let content = try #require(controller.workspaceContent)
            try #require(content.panes.count == count, "SETUP: the window never showed the workspace's \(count) panes")
            controller.window?.orderFrontRegardless()
            let root = content.layoutView
            // The panes move at a commit, as with the app's pane animations on; the test is the layout's clock.
            root.context.reduceMotionOverride = false
            root.context.commitMotionOverride = true
            root.driver.isManual = true
            root.driver.detach()
            root.driver.attach(to: root)
            content.layoutModel.newColumnWidthModeOverride = .matchCurrent
            content.layoutModel.rowsEnabledOverride = true
            if shape.renamesALine {
                // A line between panes at rest (`layout.paneSeparation` dividers), whatever the Mac's settings say. The
                // strip's column gap is the product's for dividers (`Metrics.stripColumnGap`: none): with a gap, a screen
                // of splits that becomes one column loses it on each side, a style the app never builds for dividers.
                content.layoutModel.followsDesignMetrics = false
                content.layoutModel.baseStyle.showsPaneBorder = false
                content.layoutModel.baseStyle.paneSeparation = .dividers
                content.layoutModel.baseStyle.columnGap = 0
            }
            content.applyCurrent()
            content.contentView.layoutSubtreeIfNeeded()
            let pane = try #require(content.panes.values.first { $0.pane.handle == DaemonPaneID(rawValue: UInt64(shape.focus + 1)) })
            let anchor = pane.layoutPaneID
            PaneHandlers.focus(anchor, in: content)
            Self.land(root)
            try #require(content.layoutModel.focusedPane == anchor, "SETUP: the focus is not in the pane of the key")
            let screen = try #require(root.context.hosts[anchor]?.superview as? ScreenContentView, "SETUP: the focused pane does not show")
            try #require(!PaneCommitMotionTests.inFlight(screen), "SETUP: the screen does not rest before the key")
            let frames = content.panes.keys.reduce(into: [LayoutPaneID: CGRect]()) { $0[$1] = root.context.hosts[$1]?.layer?.frame }
            MotionTrace.start()

            // The key's action, in one turn with no await: the daemon cannot have answered.
            let ran = services.registry.perform(shape.row ? "newRow" : "newColumn",
                                                invocation: ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey), origin: .user))
            try #require(ran, "SETUP: the action was refused")
            let entry = try #require(store.intentLog.entries.last, "SETUP: the action put no intent in the store")
            guard case let .splitPane(_, _, _, provisional) = entry.kind else { throw SetupError.notASplit("\(entry.kind)") }
            let made = try #require(content.panes.values.first { $0.pane.handle == provisional.handle }, "the key's turn did not mount the new pane")
            try #require(!made.view.hostsContent, "SETUP: the new pane has content in the key's turn; the key path makes it on a later frame")
            try #require(content.layoutModel.focusedPane == made.layoutPaneID, "the focus did not go to the new pane in the key's turn")
            try #require(!shape.seeThrough || made.view.contentHost.waitingGround == nil, "SETUP: the window is not see-through: the terminal has a ground")
            let layer = try #require(root.context.hosts[made.layoutPaneID]?.layer, "the key's turn shows no host for the new pane")
            let size = provisional.row.map { Double($0.height) } ?? provisional.column?.width ?? 0
            return Turn(services: services, controller: controller, content: content, root: root, screen: screen, made: made, layer: layer,
                        frames: frames, anchor: anchor, provisional: provisional, size: size, transaction: entry.transaction,
                        theme: theme, seeThrough: shape.seeThrough)
        } catch {
            MotionTrace.stop()
            if let opened { opened.1.teardown(); opened.1.window?.close(); opened.0.daemon.shutdownConnection() }
            if shape.seeThrough { _ = ThemeScope.app.store.apply(theme) }
            throw error
        }
    }

    enum SetupError: Error { case notASplit(String) }

    private static func land(_ root: LayoutRootView) { var frames = 0; while frames < 600, root.advanceFrame(PaneCommitMotionTests.dt) { frames += 1 } }

    /// Panes keep their sizes: each pane that was there has its size from before in its layer's model frame, and its
    /// move (if it has one) starts and ends at that size. A manual clock commits no render, so no presentation is read.
    private static func keptSizes(_ frames: [LayoutPaneID: CGRect], _ root: LayoutRootView, _ when: String) {
        for (pane, rest) in frames {
            guard let layer = root.context.hosts[pane]?.layer else { continue }
            let move = PaneCommitMotionTests.move(of: layer)
            let sizes = [layer.frame.size] + (move.moves ? [move.start.size, move.end.size] : [])
            #expect(sizes.allSatisfy { abs($0.width - rest.width) < 0.5 && abs($0.height - rest.height) < 0.5 },
                    "\(when): a pane that was there has the sizes \(sizes) in its model frame and its move, not \(rest.size)")
        }
    }

    /// The daemon's echo of the key's create, applied as the app applies a reply.
    private static func echo(_ turn: Turn, _ shape: Shape) {
        let store = turn.content.daemon.store
        store.apply(snapshot: tree(shape, echo: (turn.provisional, turn.size)))
        store.settleIntentOnEcho(turn.transaction, needsResync: false, sequence: nil)
        turn.content.applyCurrent()
        turn.content.contentView.layoutSubtreeIfNeeded()
    }

    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: shapes)
    func aNewPaneWithNoContentGrowsInFromThePaneBeforeIt(_ shape: Shape) async throws {
        let turn = try await keyTurn(shape)
        defer { turn.close() }
        let (root, screen, layer) = (turn.root, turn.screen, turn.layer)
        #expect(turn.made.view.contentHost.waitsForContent, "the new pane's area does not say that it waits for its terminal")
        #expect(shape.seeThrough || turn.made.view.contentHost.waitingGround != nil, "the new pane shows the window's colour, not its terminal's ground")
        let notes = MotionTrace.notes.map { $0.text }.filter { $0.hasPrefix("layout.commit") }
        #expect(notes.contains { $0.contains(" comes with no content") }, "no note says that the new pane comes with no content and moves: \(notes)")

        let move = PaneCommitMotionTests.move(of: layer)
        #expect(move.moves, "the new pane has no move on its layer: it shows whole in the frame that shows it. Notes: \(notes)")
        let end = layer.frame, before = try #require(turn.frames[turn.anchor])
        if shape.row {
            let edge = abs(end.minY - before.maxY) < abs(end.maxY - before.minY) ? end.minY : end.maxY
            #expect(abs(move.start.height) < 1 && abs(move.start.minY - edge) < 1 && abs(move.start.width - end.width) < 1,
                    "the new row's move starts at \(move.start): not with no height on the edge \(edge) beside the row before it")
        } else {
            #expect(abs(move.start.width) < 1 && abs(move.start.minX - end.minX) < 1 && abs(move.start.height - end.height) < 1,
                    "the new column's move starts at \(move.start): not with no width on its leading edge \(end.minX), at its height")
        }
        let reveals = PaneCommitMotion.cameraMoves(on: screen)
        #expect(reveals == shape.reveals, "a camera moves in the key's turn: \(reveals), expected \(shape.reveals)")
        let time = Motion.panes.spring(.split).settlingTime(within: PaneCommitMotion.rest)
        #expect(move.moves && move.animations.allSatisfy { abs($0.duration - time) < 0.001 },
                "the new pane's move is not on the split spring (\(time) s): \(move.animations.map(\.duration))")

        Self.keptSizes(turn.frames, root, "the frame that shows the new pane")
        var ticks = 0
        while PaneCommitMotionTests.inFlight(screen), ticks < 600 {
            _ = root.advanceFrame(PaneCommitMotionTests.dt)
            Self.keptSizes(turn.frames, root, "frame \(ticks + 1) of the motion")
            ticks += 1
        }
        #expect(ticks > 3, "the new pane's move took \(ticks) frames: it pops in")
        Self.land(root)
        Self.keptSizes(turn.frames, root, "the end of the motion")
        #expect(abs(layer.frame.width - end.width) < 0.5 && abs(layer.frame.height - end.height) < 0.5,
                "the new pane ends at \(layer.frame.size), not at \(end.size)")
    }

    /// The daemon's echo comes two frames into the motion. It gives the stand-in column or row the daemon's id, and
    /// every pane stays where it is: the new pane keeps its move, each divider line that moves keeps its view and its
    /// move (a new view would stand at its rest place while the panes beside it move), the camera keeps its target, and
    /// the motion lands as before.
    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: shapes)
    func theDaemonsEchoDuringTheMotionEndsNothing(_ shape: Shape) async throws {
        let turn = try await keyTurn(shape)
        defer { turn.close() }
        let (content, root, screen, layer) = (turn.content, turn.root, turn.screen, turn.layer)
        let end = layer.frame
        try #require(PaneCommitMotionTests.move(of: layer).moves, "SETUP: the new pane does not move at the key's commit")
        for _ in 0..<2 { _ = root.advanceFrame(PaneCommitMotionTests.dt) }
        try #require(PaneCommitMotionTests.inFlight(screen), "SETUP: the motion ended before the echo")
        let column = screen.layout.column(containing: turn.made.layoutPaneID)
        let camera = (value: screen.scroll.value, target: screen.scroll.target)
        let views = screen.dividerViews.map { (kind: $0.key, view: $0.value) }
        let lines = views.filter { $0.view.layer.map { PaneCommitMotionTests.move(of: $0).moves } == true }
        let slots = screen.layout

        Self.echo(turn, shape)
        let pane = try #require(content.panes.first { $0.value.pane.resourceID?.rawValue == turn.provisional.paneID }?.key,
                                "SETUP: the echo does not show the new pane")
        try #require(pane == turn.made.layoutPaneID, "SETUP: the echo shows the new pane under another layout id")
        let renamed = screen.layout.column(containing: pane)
        let ids = shape.row ? renamed?.row(containing: pane)?.id.rawValue : renamed?.id.rawValue
        let before = shape.row ? column?.row(containing: pane)?.id.rawValue : column?.id.rawValue
        try #require(ids != nil && ids != before, "SETUP: the echo did not give the new column or row the daemon's id (\(String(describing: ids)))")
        let notes = MotionTrace.notes.map { $0.text }.filter { $0.hasPrefix("layout.commit") }
        #expect(!notes.contains { $0.contains("ends early") }, "the echo ended the motion in flight: \(notes)")
        // The motion lets an echo pass when each column and row keeps its panes in the same shape (only its id changes).
        // The test builds this echo itself, so the line checks the test's setup; the expectations around it check the motion.
        try #require(slots.hasSamePaneSlots(as: screen.layout), "SETUP: the echo changes more than the ids of the columns and rows: \(notes)")
        #expect(PaneCommitMotionTests.inFlight(screen), "the motion is not in flight after the echo")
        #expect(PaneCommitMotionTests.move(of: layer).moves, "the new pane lost its move at the echo: it shows whole from the echo's frame")
        for (kind, view) in lines {
            #expect(screen.dividerViews.values.contains { $0 === view }, "the line of \(kind) has a new view at the echo: it stands at its rest place")
            #expect(view.layer.map { PaneCommitMotionTests.move(of: $0).moves } == true, "the line of \(kind) lost its move at the echo")
        }
        // A line on the edge that the new pane opens from does not move (a new row's top line): a renamed line keeps its
        // view whether it moves or not.
        if shape.renamesALine {
            #expect(views.contains { $0.kind != $0.view.kind && $0.view.isLineVisible && screen.dividerViews[$0.view.kind] === $0.view },
                    "no line that draws at rest was renamed with its view: \(views.map(\.kind)) -> \(Array(screen.dividerViews.keys))")
        }
        #expect(abs(screen.scroll.target - camera.target) < 0.5 && abs(screen.scroll.value - camera.value) < 0.5,
                "the camera jumped at the echo: \(camera) -> (\(screen.scroll.value), \(screen.scroll.target))")
        Self.keptSizes(turn.frames, root, "the frame of the echo")
        Self.land(root)
        Self.keptSizes(turn.frames, root, "the end of the motion")
        #expect(abs(layer.frame.width - end.width) < 0.5 && abs(layer.frame.height - end.height) < 0.5, "the new pane ends at \(layer.frame), not at \(end)")
    }

    /// New Row reveals the new row with its column's row camera. The echo renames the rows (and, on a screen of splits,
    /// the column that the key made): the camera keeps its anchor, value and target, and the new row lands inside the
    /// screen.
    @Test(.enabled("needs a display for pane geometry") { await Self.hasDisplay() }, arguments: rows)
    func theDaemonsEchoOfANewRowKeepsTheRowCamera(_ shape: Shape) async throws {
        let turn = try await keyTurn(shape)
        defer { turn.close() }
        let (root, screen) = (turn.root, turn.screen)
        for _ in 0..<2 { _ = root.advanceFrame(PaneCommitMotionTests.dt) }
        let column = try #require(screen.layout.column(containing: turn.made.layoutPaneID)?.id)
        let before = try #require(screen.rowScrolls[column]?.state.spring, "SETUP: the new row does not overflow its column: no row camera")
        try #require(before.value != before.target, "SETUP: the row camera does not move to reveal the new row")

        Self.echo(turn, shape)
        let renamed = try #require(screen.layout.column(containing: turn.made.layoutPaneID)?.id)
        let after = screen.rowScrolls[renamed]?.state.spring
        #expect(after != nil, "the column has no row camera after the echo: it starts again at the top")
        #expect(after.map { abs($0.value - before.value) < 0.5 && abs($0.target - before.target) < 0.5 } == true,
                "the row camera jumped at the echo: (\(before.value), \(before.target)) -> \(String(describing: after))")
        Self.land(root)
        let shown = try #require(screen.displayedFrame(of: turn.made.layoutPaneID))
        #expect(screen.bounds.insetBy(dx: -0.5, dy: -0.5).contains(shown), "the new row lands at \(shown), not inside the screen \(screen.bounds)")
    }
}
