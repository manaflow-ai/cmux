import AppKit
import CmuxNextActions
import CmuxNextBridge
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Foundation
import Testing

/// A column's only pane closing in the key's turn, through the real controller: the workspace's
/// content controller, its pane controllers, its focus coordinator and the daemon store's echoes.
///
/// - The focus a close moves is the focus reducer's pick (`layout.closeFocus`, the window's focus
///   history; close-focus.md), the same pane the daemon's tree without the pane would get.
/// - Overlapping closes under fit-screen: the shown widths are always what the closes still pending
///   leave, whatever order their echoes or refusals come in, and the widths go out once.
@Suite(.closesItsWindows)
@MainActor struct PaneCloseControllerTests {
    private static func pane(_ id: UInt64) -> PaneSnapshot {
        PaneSnapshot(id: DaemonPaneID(rawValue: id), tabs: [TabSnapshot(surface: SurfaceID(rawValue: id), title: "~")])
    }

    private static func tree(_ columns: [ColumnSnapshot]) -> DaemonTree {
        let ids = columns.flatMap { $0.layout.paneIDs }
        let screen = ScreenSnapshot(id: 1, layout: .leaf(ids[0]), columns: columns, panes: ids.map { pane($0.rawValue) })
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    /// A split screen (no columns) with `layout`.
    private static func tree(_ layout: LayoutNode) -> DaemonTree {
        let screen = ScreenSnapshot(id: 1, layout: layout, panes: layout.paneIDs.map { pane($0.rawValue) })
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    /// A split screen whose pane `id` holds `tabs[id]` tabs (one by default), for other suites.
    static func splitTree(_ layout: LayoutNode, tabs: [UInt64: Int] = [:]) -> DaemonTree {
        let panes = layout.paneIDs.map { id in
            PaneSnapshot(id: id, tabs: (0..<(tabs[id.rawValue] ?? 1)).map { TabSnapshot(surface: SurfaceID(rawValue: id.rawValue * 100 + UInt64($0)), title: "~") })
        }
        let screen = ScreenSnapshot(id: 1, layout: layout, panes: panes)
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"pane-close-controller-test","generation":"g1"}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    /// The shown workspace. Its pane controllers hold their services unowned: `end` releases the
    /// controller (and them) while the services live, and the tests keep no controller past it.
    final class Shown {
        let services: AppServices
        /// The content controller holds its window state unowned.
        let state: WindowState
        let window: NSWindow
        private(set) var content: WorkspaceContentController!
        /// Controllers a test closes through, as a close's command holds its controller until the reply.
        var held: [PaneController] = []
        var intents: [LayoutIntent] = []

        convenience init(_ columns: [ColumnSnapshot]) throws {
            try self.init(tree: PaneCloseControllerTests.tree(columns))
        }

        init(tree: DaemonTree) throws {
            _ = NSApplication.shared
            services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.daemon.store
            store.connectionState = .connected(try PaneCloseControllerTests.connected())
            store.apply(snapshot: tree)
            let workspace = try #require(store.workspaces.first)
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
            state = WindowState(record: record)
            window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 1200, height: 700), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content = WorkspaceContentController(workspace: workspace, daemon: services.daemon, services: services, state: state)
            content.contentView.frame = NSRect(x: 0, y: 0, width: 1200, height: 700)
            window.contentView = content.contentView
            window.orderFrontRegardless()
            content.layoutModel.newColumnWidthModeOverride = .fitScreen
            content.layoutModel.splitSizingOverride = .even
            content.applyCurrent()
            content.contentView.layoutSubtreeIfNeeded()
            content.layoutModel.intentHandler = { [weak self] in self?.intents.append($0) }
        }

        func end() {
            withExtendedLifetime((services, state)) {
                held = []
                content.teardown()
                window.close()
                content = nil
            }
        }

        func key(_ pane: UInt64) throws -> String { try #require(content.handles.paneIDs[DaemonPaneID(rawValue: pane)]).rawValue }
        func controller(_ pane: UInt64) throws -> PaneController { try #require(content.paneController(key: try key(pane))) }
        func focus(_ pane: UInt64) throws { content.focus.send(.focusPane(try key(pane), source: .programmatic)) }

        /// The daemon's tree, as its echo brings it.
        func echo(_ columns: [ColumnSnapshot]) {
            services.daemon.store.apply(snapshot: PaneCloseControllerTests.tree(columns))
            content.applyCurrent()
        }

        func echo(_ layout: LayoutNode) {
            services.daemon.store.apply(snapshot: PaneCloseControllerTests.tree(layout))
            content.applyCurrent()
        }

        /// The shown ratio of daemon split `split`.
        func ratio(_ split: UInt64) -> Double? {
            content.layoutModel.screens.first?.layout.ratio(of: LayoutSplitID("split:\(split)"))
        }

        var ratioIntents: [String] {
            intents.compactMap { intent in
                guard case let .setSplitRatio(split, ratio, _, .ended) = intent else { return nil }
                return "\(split.rawValue)=\(String(format: "%.4f", ratio))"
            }
        }

        var layout: ScreenLayout? { content.layoutModel.screens.first?.layout }

        func width(_ column: UInt64) -> Double? {
            content.layoutModel.screens.first?.layout.columns.first { $0.id == LayoutColumnID("column:\(column)") }?.width
        }

        var widthIntents: [String] {
            intents.compactMap { intent in
                guard case let .setColumnWidth(column, _, width, _, .ended) = intent else { return nil }
                return "\(column.rawValue)=\(width)"
            }
        }
    }

    // MARK: Focus

    /// Close-focus.md: the right column's only pane closes, so its focus goes to the nearest column on
    /// the left, entering it at its most recently focused pane (p3), not at its first (p1).
    @Test func theFocusGoesToTheLeftColumnsMostRecentPane() throws {
        let shown = try Shown([ColumnSnapshot(id: 10, width: 0.5, layout: .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(1), b: .leaf(3))),
                               ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(2))])
        defer { shown.end() }
        try shown.focus(3)
        try shown.focus(2)
        _ = try #require(try shown.controller(2).showPaneClose(), "the right column's only pane waited for the daemon's tree")
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "focus: \(String(describing: shown.content.focus.state.pane))")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(3)))
        shown.echo([ColumnSnapshot(id: 10, width: 0.5, layout: .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(1), b: .leaf(3)))])
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "the echo moved the focus")
    }

    /// Issue 38194: with no `layout.closeFocus` set, Cmd-W on the focused pane of a split returns to
    /// the pane the user used last, as cmux classic's Bonsplit does (`SplitViewController.closePane`),
    /// not to the pane before it in layout order. `H(1, V(2, 3))`, focus 1, 3, then 2: closing 2
    /// focuses 3 (classic), not 1 (the previous neighbour).
    @Test func theDefaultCloseFocusIsClassicsMostRecentPane() throws {
        #expect(DesignSettings().closeFocus == .mostRecent)
        let layout = LayoutNode.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(1),
                                      b: .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(2), b: .leaf(3)))
        let shown = try Shown(tree: Self.tree(layout))
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        try shown.focus(3)
        try shown.focus(2)
        _ = try #require(try shown.controller(2).showPaneClose())
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "focus: \(String(describing: shown.content.focus.state.pane))")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(3)))
        shown.echo(.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(1), b: .leaf(3)))
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "the echo moved the focus")
    }

    /// Issue 38194, columns: closing the focused middle column returns to the column used before it
    /// (classic), here the right one, not the left neighbour.
    @Test func theDefaultCloseFocusReturnsToTheLastUsedColumn() throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.34, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.33, layout: .leaf(2)),
                       ColumnSnapshot(id: 12, width: 0.33, layout: .leaf(3))]
        let shown = try Shown(columns)
        defer { shown.end() }
        shown.content.focus.closeFocus = { DesignSettings().closeFocus }
        try shown.focus(1)
        try shown.focus(3)
        try shown.focus(2)
        _ = try #require(try shown.controller(2).showPaneClose())
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "focus: \(String(describing: shown.content.focus.state.pane))")
        shown.echo([columns[0], columns[2]])
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "the echo moved the focus")
    }

    /// `layout.closeFocus`: the previous neighbour or the most recently focused pane (default).
    @Test(arguments: zip([CloseFocusPolicy.previousNeighbor, .mostRecent], [UInt64(1), 3]))
    func theFocusFollowsTheCloseFocusSetting(policy: CloseFocusPolicy, expected: UInt64) throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.34, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.33, layout: .leaf(2)),
                       ColumnSnapshot(id: 12, width: 0.33, layout: .leaf(3))]
        let shown = try Shown(columns)
        defer { shown.end() }
        shown.content.focus.closeFocus = { policy }
        try shown.focus(3)
        try shown.focus(2)
        _ = try #require(try shown.controller(2).showPaneClose())
        #expect(shown.content.focus.state.pane == (try shown.key(expected)), "\(policy): \(String(describing: shown.content.focus.state.pane))")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(expected)))
        shown.echo([columns[0], columns[2]])
        #expect(shown.content.focus.state.pane == (try shown.key(expected)), "the echo moved the focus")
    }

    /// Columns A, B, C with C focused: B closes in the background (a `pane.close` of an unfocused
    /// pane), then C before B's echo. The focus goes to A, which still shows, never to the hidden B,
    /// and the coordinator and the layout agree on it through both echoes.
    @Test func aBackgroundCloseLeavesNoHiddenPaneForTheNextClosesFocus() throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.34, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.33, layout: .leaf(2)),
                       ColumnSnapshot(id: 12, width: 0.33, layout: .leaf(3))]
        let shown = try Shown(columns)
        defer { shown.end() }
        try shown.focus(3)
        _ = try #require(try shown.controller(2).showPaneClose(), "B did not close in the key's turn")
        #expect(shown.content.focus.state.pane == (try shown.key(3)), "a background close moved the focus")
        #expect(!shown.content.focus.state.topology.contains(pane: try shown.key(2)), "the coordinator still holds the hidden B")
        _ = try #require(try shown.controller(3).showPaneClose(), "C did not close in the key's turn")
        #expect(shown.content.focus.state.pane == (try shown.key(1)), "focus: \(String(describing: shown.content.focus.state.pane))")
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(1)),
                "layout focus: \(String(describing: shown.content.layoutModel.focusedPane))")
        shown.echo([columns[0], columns[2]])
        #expect(shown.content.focus.state.pane == (try shown.key(1)))
        shown.echo([columns[0]])
        #expect(shown.content.focus.state.pane == (try shown.key(1)))
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(1)))
    }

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

    // MARK: Overlapping closes

    private static let dock = ColumnSnapshot(id: 10, width: 0.3, layout: .leaf(1), dock: DockSnapshot(edge: .left, mode: .docked))
    private static let third = 1.0 / 3
    private static let strip = [dock, ColumnSnapshot(id: 11, width: third, layout: .leaf(2)), ColumnSnapshot(id: 12, width: third, layout: .leaf(3)),
                                ColumnSnapshot(id: 13, width: third, layout: .leaf(4))]

    /// The chat docked left and three columns at a third: c13, then c12, close before either reply.
    private static func closingTwo() throws -> (Shown, first: PendingPaneClose, second: PendingPaneClose) {
        let shown = try Shown(strip)
        let first = try #require(try shown.controller(4).showPaneClose())
        shown.held = [try shown.controller(3)]
        let second = try #require(shown.held[0].showPaneClose())
        #expect(shown.width(11) == 1, "c11 does not take the viewport: \(String(describing: shown.width(11)))")
        return (shown, first, second)
    }

    @Test func overlappingClosesKeepTheirWidthsThroughOrderedEchoes() throws {
        let (shown, _, _) = try Self.closingTwo()
        defer { shown.end() }
        shown.echo(Array(Self.strip.prefix(3)))
        #expect(shown.width(11) == 1, "the first echo resized c11 to \(String(describing: shown.width(11)))")
        #expect(shown.widthIntents.isEmpty, "sent \(shown.widthIntents) while a close was pending")
        shown.echo(Array(Self.strip.prefix(2)))
        #expect(shown.width(11) == 1)
        #expect(shown.widthIntents == ["column:11=1.0"], "sent \(shown.widthIntents)")
    }

    @Test func overlappingClosesKeepTheirWidthsThroughOutOfOrderEchoes() throws {
        let (shown, _, _) = try Self.closingTwo()
        defer { shown.end() }
        shown.echo([Self.strip[0], Self.strip[1], Self.strip[3]])
        #expect(shown.width(11) == 1, "the second close's echo resized c11 to \(String(describing: shown.width(11)))")
        #expect(shown.widthIntents.isEmpty, "sent \(shown.widthIntents) while a close was pending")
        shown.echo(Array(Self.strip.prefix(2)))
        #expect(shown.width(11) == 1)
        #expect(shown.widthIntents == ["column:11=1.0"], "sent \(shown.widthIntents)")
    }

    /// The second close refused before any reply: c12 comes back at the half the first close leaves.
    @Test func aRefusedSecondCloseBringsBackTheFirstClosesWidths() throws {
        let (shown, _, second) = try Self.closingTwo()
        defer { shown.end() }
        shown.held[0].finishPaneClose(second, failed: true)
        #expect(shown.width(11) == 0.5 && shown.width(12) == 0.5, "c11 \(String(describing: shown.width(11))), c12 \(String(describing: shown.width(12)))")
        #expect(shown.width(13) == nil)
        #expect(shown.widthIntents.isEmpty)
        shown.echo(Array(Self.strip.prefix(3)))
        #expect(shown.width(11) == 0.5 && shown.width(12) == 0.5)
        #expect(shown.widthIntents.sorted() == ["column:11=0.5", "column:12=0.5"], "sent \(shown.widthIntents)")
    }

    /// The first close landed, then the second is refused: the first close's widths go out then.
    @Test func aSecondCloseRefusedAfterTheFirstLandedSendsTheFirstClosesWidths() throws {
        let (shown, _, second) = try Self.closingTwo()
        defer { shown.end() }
        shown.echo(Array(Self.strip.prefix(3)))
        shown.held[0].finishPaneClose(second, failed: true)
        #expect(shown.width(11) == 0.5 && shown.width(12) == 0.5, "c11 \(String(describing: shown.width(11))), c12 \(String(describing: shown.width(12)))")
        #expect(shown.widthIntents.sorted() == ["column:11=0.5", "column:12=0.5"], "sent \(shown.widthIntents)")
    }

    /// c13 closes and its echo lands, so its widths (c11 = c12 = 0.5) go out; before the daemon
    /// acknowledges them c12 closes. c11 takes the viewport in that key's turn, not after the older
    /// widths' reply, and keeps it through the acknowledgement and c12's echo; its width goes once.
    @Test func aCloseBeforeTheLastClosesWidthsAreAcknowledgedOwnsTheWidths() throws {
        let shown = try Shown(Self.strip)
        defer { shown.end() }
        _ = try #require(try shown.controller(4).showPaneClose())
        shown.echo(Array(Self.strip.prefix(3)))
        #expect(shown.width(11) == 0.5 && shown.width(12) == 0.5)
        #expect(shown.widthIntents.sorted() == ["column:11=0.5", "column:12=0.5"], "sent \(shown.widthIntents)")
        shown.held = [try shown.controller(3)]
        _ = try #require(shown.held[0].showPaneClose())
        #expect(shown.width(11) == 1, "c11 waits for the older widths' reply: \(String(describing: shown.width(11)))")
        let half = [Self.dock, ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(2)), ColumnSnapshot(id: 12, width: 0.5, layout: .leaf(3))]
        shown.echo(half)
        #expect(shown.width(11) == 1, "the acknowledgement resized c11 to \(String(describing: shown.width(11)))")
        shown.echo(Array(half.prefix(2)))
        #expect(shown.width(11) == 1)
        #expect(shown.widthIntents.sorted() == ["column:11=0.5", "column:11=1.0", "column:12=0.5"], "sent \(shown.widthIntents)")
    }

    // MARK: Overlapping closes in one split chain

    /// `panes` in one horizontal chain, split `sN` before pane N at `ratios[N-1]`; even by default
    /// (p1 | p2 | p3 | p4: s1 1/4, s2 1/3, s3 1/2). The daemon's tree after a close keeps the
    /// surviving splits' ratios (the closed pane's sibling takes its place).
    private static func chain(_ panes: [UInt64], _ ratios: [Double]? = nil) -> LayoutNode {
        guard panes.count > 1 else { return .leaf(DaemonPaneID(rawValue: panes[0])) }
        let ratio = ratios?.first ?? 1.0 / Double(panes.count)
        return .split(id: DaemonSplitID(rawValue: panes[0]), resourceID: nil, direction: .right, ratio: ratio,
                      a: .leaf(DaemonPaneID(rawValue: panes[0])), b: chain(Array(panes.dropFirst()), ratios.map { Array($0.dropFirst()) }))
    }

    private static func near(_ value: Double?, _ target: Double) -> Bool { value.map { abs($0 - target) < 1e-6 } ?? false }

    /// p4 closes, then p3, before either reply: the chain shows p1 | p2 at halves. p3's close is
    /// refused: p4's close is still pending, so the chain shows its sizes (s1 1/3, s2 1/2), not the
    /// daemon's quarters, until p4's echo; then they go to the daemon once.
    @Test func aRefusedLaterCloseInOneChainKeepsTheEarlierClosesRatios() throws {
        let shown = try Shown(tree: Self.tree(Self.chain([1, 2, 3, 4])))
        defer { shown.end() }
        _ = try #require(try shown.controller(4).showPaneClose())
        #expect(Self.near(shown.ratio(1), 1.0 / 3) && Self.near(shown.ratio(2), 0.5), "s1 \(String(describing: shown.ratio(1))), s2 \(String(describing: shown.ratio(2)))")
        shown.held = [try shown.controller(3)]
        let second = try #require(shown.held[0].showPaneClose())
        #expect(Self.near(shown.ratio(1), 0.5), "s1 \(String(describing: shown.ratio(1)))")
        shown.held[0].finishPaneClose(second, failed: true)
        #expect(Self.near(shown.ratio(1), 1.0 / 3) && Self.near(shown.ratio(2), 0.5),
                "the refusal lost p4's close sizing: s1 \(String(describing: shown.ratio(1))), s2 \(String(describing: shown.ratio(2)))")
        #expect(shown.ratioIntents.isEmpty, "sent \(shown.ratioIntents)")
        shown.echo(Self.chain([1, 2, 3], [0.25, 1.0 / 3]))
        #expect(Self.near(shown.ratio(1), 1.0 / 3) && Self.near(shown.ratio(2), 0.5), "s1 \(String(describing: shown.ratio(1))), s2 \(String(describing: shown.ratio(2)))")
        #expect(shown.ratioIntents.sorted() == ["split:1=0.3333", "split:2=0.5000"], "sent \(shown.ratioIntents)")
    }

    /// The same two closes, both landing in ONE daemon snapshot (each closed pane the other's
    /// sibling): the chain ends even and its ratio goes once.
    @Test func overlappingClosesInOneChainLandingInOneSnapshotEndEven() throws {
        let shown = try Shown(tree: Self.tree(Self.chain([1, 2, 3, 4])))
        defer { shown.end() }
        _ = try #require(try shown.controller(4).showPaneClose())
        _ = try #require(try shown.controller(3).showPaneClose())
        shown.echo(Self.chain([1, 2], [0.25]))
        #expect(Self.near(shown.ratio(1), 0.5), "s1 \(String(describing: shown.ratio(1)))")
        #expect(shown.ratioIntents == ["split:1=0.5000"], "sent \(shown.ratioIntents)")
    }

    /// The same two closes, both accepted, their echoes in order: p1 | p2 stay at halves through
    /// both, and the ratio goes once, after the last echo.
    @Test func overlappingClosesInOneChainKeepTheirRatiosThroughTheirEchoes() throws {
        let shown = try Shown(tree: Self.tree(Self.chain([1, 2, 3, 4])))
        defer { shown.end() }
        _ = try #require(try shown.controller(4).showPaneClose())
        _ = try #require(try shown.controller(3).showPaneClose())
        shown.echo(Self.chain([1, 2, 3], [0.25, 1.0 / 3]))
        #expect(Self.near(shown.ratio(1), 0.5), "the first echo resized s1 to \(String(describing: shown.ratio(1)))")
        #expect(shown.ratioIntents.isEmpty, "sent \(shown.ratioIntents) while a close was pending")
        shown.echo(Self.chain([1, 2], [0.25]))
        #expect(Self.near(shown.ratio(1), 0.5))
        #expect(shown.ratioIntents == ["split:1=0.5000"], "sent \(shown.ratioIntents)")
    }

    // MARK: Rows

    static func row(_ id: UInt64, _ height: Int, _ layout: LayoutNode) -> RowSnapshot {
        RowSnapshot(id: DaemonRowID(rawValue: id), height: height, layout: layout)
    }

    /// A column of `rows` as cmux-tui sends it (`LayoutColumn::normalize_rows`, `fold`): the compat
    /// chain folds rows 2..n into Down splits whose ids are the row ids and whose ratios are the
    /// heights above over the heights through, in f32; one row is a plain column with that row's tree.
    static func column(_ id: UInt64, width: Double, rows: [RowSnapshot]) -> ColumnSnapshot {
        guard rows.count > 1 else { return ColumnSnapshot(id: DaemonColumnID(rawValue: id), width: width, layout: rows[0].layout) }
        var layout = rows[0].layout
        var before = Float(rows[0].height)
        for row in rows.dropFirst() {
            let height = Float(row.height)
            layout = .split(id: DaemonSplitID(rawValue: row.id.rawValue), resourceID: nil, direction: .down,
                            ratio: Double(before / (before + height)), a: layout, b: row.layout)
            before += height
        }
        return ColumnSnapshot(id: DaemonColumnID(rawValue: id), width: width, layout: layout, rows: rows)
    }

    private static func right(_ split: UInt64, _ ratio: Double, _ a: LayoutNode, _ b: LayoutNode) -> LayoutNode {
        .split(id: DaemonSplitID(rawValue: split), resourceID: nil, direction: .right, ratio: ratio, a: a, b: b)
    }

    /// Rows beside c11 (p3): row 21 (p1, 500) over row 22 (p2, 500) in c10.
    private static let rowStrip = [column(10, width: 0.5, rows: [row(21, 500, .leaf(1)), row(22, 500, .leaf(2))]),
                                   ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(3))]

    /// The bottom row's only pane closes: it leaves in the key's turn (it used to wait for the
    /// daemon's tree), c10 is a plain column of p1, and the daemon's echo shows exactly that.
    @Test func aRowsOnlyPaneLeavesInTheKeysTurnAndItsEchoShowsTheSame() throws {
        let shown = try Shown(Self.rowStrip)
        defer { shown.end() }
        let closing = LayoutPaneID(try shown.key(2))
        _ = try #require(try shown.controller(2).showPaneClose(), "the row's pane waited for the daemon's tree")
        let shownLayout = try #require(shown.layout)
        #expect(!shownLayout.contains(closing))
        let column = try #require(shownLayout.columns.first { $0.id == LayoutColumnID("column:10") })
        let kept = LayoutPaneID(try shown.key(1))
        #expect(column.rows.isEmpty && column.root == .leaf(kept), "c10: \(column)")
        shown.echo([ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1)), Self.rowStrip[1]])
        #expect(shown.layout == shownLayout, "the echo moved the layout: \(String(describing: shown.layout)) after \(shownLayout)")
    }

    /// A lone column of three rows: the top row's pane closes (the next row is the top, its id and
    /// height kept; the chain refolds), then, after its echo, the bottom row's: the column is the
    /// screen's split tree again. Each echo shows what the close showed.
    @Test func closingRowsOfALoneColumnShowWhatTheDaemonsTreeShows() throws {
        let middle = Self.right(30, 0.5, .leaf(2), .leaf(3))
        let shown = try Shown([Self.column(10, width: 1, rows: [Self.row(21, 300, .leaf(1)), Self.row(22, 300, middle), Self.row(23, 400, .leaf(4))])])
        defer { shown.end() }
        _ = try #require(try shown.controller(1).showPaneClose(), "the top row's pane waited for the daemon's tree")
        let afterTop = try #require(shown.layout)
        let column = try #require(afterTop.columns.first)
        #expect(column.rows.map(\.id.rawValue) == ["row:22", "row:23"] && column.rows.map(\.height) == [300, 400], "rows: \(column.rows)")
        shown.echo([Self.column(10, width: 1, rows: [Self.row(22, 300, middle), Self.row(23, 400, .leaf(4))])])
        #expect(shown.layout == afterTop, "the echo moved the layout: \(String(describing: shown.layout)) after \(afterTop)")

        _ = try #require(try shown.controller(4).showPaneClose(), "the bottom row's pane waited for the daemon's tree")
        let afterBottom = try #require(shown.layout)
        guard case let .splits(root) = afterBottom else { Issue.record("not a split tree: \(afterBottom)"); return }
        let left = [LayoutPaneID(try shown.key(2)), LayoutPaneID(try shown.key(3))]
        #expect(root.panes == left)
        shown.echo(middle)
        #expect(shown.layout == afterBottom, "the echo moved the layout: \(String(describing: shown.layout)) after \(afterBottom)")
    }

    /// Under even sizing, a pane leaving a row's split chain gives the chain even halves in the
    /// key's turn; the daemon's echo (the old ratio) keeps them, and the ratio goes once.
    @Test func aPaneLeavingARowsChainEvensTheChainThroughItsEcho() throws {
        let chain = Self.right(31, 1.0 / 3, .leaf(1), Self.right(32, 0.5, .leaf(2), .leaf(3)))
        let shown = try Shown([Self.column(10, width: 1, rows: [Self.row(21, 500, chain), Self.row(22, 500, .leaf(4))])])
        defer { shown.end() }
        _ = try #require(try shown.controller(3).showPaneClose())
        #expect(Self.near(shown.ratio(31), 0.5), "s31 \(String(describing: shown.ratio(31)))")
        shown.echo([Self.column(10, width: 1, rows: [Self.row(21, 500, Self.right(31, 1.0 / 3, .leaf(1), .leaf(2))), Self.row(22, 500, .leaf(4))])])
        #expect(Self.near(shown.ratio(31), 0.5), "the echo resized s31 to \(String(describing: shown.ratio(31)))")
        #expect(shown.ratioIntents == ["split:31=0.5000"], "sent \(shown.ratioIntents)")
    }

    /// Close to gone from the shown layout, 20 rounds each: the pane leaving with the daemon's tree
    /// (the echo's apply alone, without the daemon's round trip) against the close in the key's turn.
    @Test func aRowsPaneLeavesFasterThanTheDaemonsTreeBringsIt() throws {
        func millis(_ duration: Duration) -> Double { Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1e3 }
        var echo: [Double] = [], key: [Double] = []
        for _ in 0..<20 {
            let before = try Shown(Self.rowStrip)
            let gone = LayoutPaneID(try before.key(2))
            let start = ContinuousClock.now
            before.echo([ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1)), Self.rowStrip[1]])
            echo.append(millis(ContinuousClock.now - start))
            #expect(before.layout?.contains(gone) == false)
            before.end()

            let after = try Shown(Self.rowStrip)
            let closing = LayoutPaneID(try after.key(2))
            let controller = try after.controller(2)
            let begin = ContinuousClock.now
            _ = controller.showPaneClose()
            key.append(millis(ContinuousClock.now - begin))
            #expect(after.layout?.contains(closing) == false)
            after.end()
        }
        func percentile(_ values: [Double], _ p: Double) -> Double { values.sorted()[min(values.count - 1, Int(Double(values.count) * p))] }
        print(String(format: "pane-close-rows: daemon's tree p50 %.3f ms p95 %.3f ms; key's turn p50 %.3f ms p95 %.3f ms",
                     percentile(echo, 0.5), percentile(echo, 0.95), percentile(key, 0.5), percentile(key, 0.95)))
    }

    /// The first close refused while the second is pending: c13 comes back, and c11 and c13 share.
    @Test func aRefusedFirstCloseLeavesTheSecondClosesWidths() throws {
        let (shown, first, _) = try Self.closingTwo()
        defer { shown.end() }
        shown.content.layoutModel.cancelPaneClose(first)
        #expect(shown.width(11) == 0.5 && shown.width(13) == 0.5 && shown.width(12) == nil,
                "c11 \(String(describing: shown.width(11))), c13 \(String(describing: shown.width(13)))")
        #expect(shown.widthIntents.isEmpty)
    }

    /// A refused close of the focused pane restores focus to it unless the user moved focus meanwhile.
    @Test func aRefusedFocusedCloseRestoresFocusUnlessTheUserMovedElsewhere() throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(2))]
        let shown = try Shown(columns)
        defer { shown.end() }
        try shown.focus(2)
        let closing = try shown.controller(2)
        shown.held = [closing]
        let first = try #require(closing.showPaneClose())
        #expect(shown.content.focus.state.pane == (try shown.key(1)))
        closing.finishPaneClose(first, failed: true)
        #expect(shown.content.focus.state.pane == (try shown.key(2)))
        #expect(shown.content.layoutModel.focusedPane?.rawValue == (try shown.key(2)))

        // If the user explicitly focuses pane 1 while the close is in flight, refusal keeps pane 1.
        let second = try #require(closing.showPaneClose())
        shown.content.focus.send(.focusPane(try shown.key(1), source: .mouse))
        closing.finishPaneClose(second, failed: true)
        #expect(shown.content.focus.state.pane == (try shown.key(1)))
    }

    /// Stand-in close successors from `showPaneClose` and `apply(screens:)` must not fire `enterAttention`
    /// ahead of `FocusCoordinator`'s authoritative `focus(_:notify:false)` pick, and must fire it once when
    /// that pick matches the stand-in.
    @Test func standInCloseFocusDefersEntrySideEffectsUntilAuthoritativeFocus() throws {
        let tree = SplitNode.split("x", axis: .horizontal, ratio: 0.5, a: .leaf("a"),
                                   b: .split("y", axis: .vertical, ratio: 0.5, a: .leaf("b"), b: .leaf("c")))
        let model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .splits(tree))],
                                activeScreenID: "s", focusedPane: "b")
        model.setAttention(["a": AttentionMark(generation: 1), "c": AttentionMark(generation: 2)], readByEntry: [])
        var read: [LayoutPaneID] = []
        model.readsAttentionOnEntry = { pane, _ in read.append(pane); return true }
        let close = try #require(model.showPaneClose("b"))
        #expect(close.successor == "c" && model.focusedPane == "c")
        #expect(read.isEmpty, "stand-in fired enterAttention: \(read)")
        model.focus("a", notify: false)
        #expect(read == ["a"])

        // When the authoritative pick matches `apply(screens:)`'s stand-in, side effects still run once.
        let nonOpt = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .splits(tree))],
                                 activeScreenID: "s", focusedPane: "b")
        nonOpt.setAttention(["a": AttentionMark(generation: 1)], readByEntry: [])
        var nonOptRead: [LayoutPaneID] = []
        nonOpt.readsAttentionOnEntry = { pane, _ in nonOptRead.append(pane); return true }
        nonOpt.apply(screens: [LayoutScreen(id: "s", name: "s", layout: .splits(
            .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("a"), b: .leaf("c"))))])
        #expect(nonOpt.focusedPane == "a" && nonOptRead.isEmpty)
        nonOpt.focus("a", notify: false)
        nonOpt.focus("a", notify: false)
        #expect(nonOptRead == ["a"])
    }

    /// `focusTopology()` populates direct split siblings per row/column tree (never across folded rows).
    @Test func focusTopologyEncodesDirectSplitSiblings() throws {
        let layout = LayoutNode.split(id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(1),
                                      b: .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(2), b: .leaf(3)))
        let shown = try Shown(tree: Self.tree(layout))
        defer { shown.end() }
        let siblings = try #require(shown.content.focusTopology().screens.first?.first?.siblings)
        let (k1, k2, k3) = (try shown.key(1), try shown.key(2), try shown.key(3))
        #expect(siblings == [k1: k2, k2: k3, k3: k2])

        let rows = try Shown([Self.column(10, width: 1, rows: [Self.row(21, 300, .leaf(1)), Self.row(22, 300, .leaf(2)), Self.row(23, 400, .leaf(3))])])
        defer { rows.end() }
        #expect(rows.content.focusTopology().screens.first?.first?.siblings.isEmpty == true)
    }

    /// Handed-off holds rekey their remembered close focus generation so a refusal still restores focus,
    /// settled closes ignore stale transactions and clear once a post-settlement snapshot still contains
    /// the pane, and a refused non-view-changing close keeps `LayoutModel.focusedPane` aligned with `FocusCoordinator`.
    @Test func paneCloseHandoffSettleAndNonViewChangingRefusalStayConsistent() throws {
        let columns = [ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1)), ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(2))]
        let shown = try Shown(columns)
        defer { shown.end() }
        let (k1, k2) = (try shown.key(1), try shown.key(2))
        try shown.focus(2)
        let closing = try shown.controller(2)
        shown.held = [closing]

        // Handoff preserves closedGenerations across the replacement PendingPaneClose.
        let initial = try #require(closing.showPaneClose())
        #expect(shown.content.focus.state.pane == k1)
        shown.content.layoutModel.handOffPaneClose(closing.layoutPaneID)
        let adopted = try #require(closing.showPaneClose())
        // Stale settle from the pre-handoff transaction must not settle the adopted hold.
        shown.content.layoutModel.settlePaneClose(initial)
        shown.echo(columns)
        #expect(shown.content.layoutModel.isClosing(closing.layoutPaneID))
        // Refusing the adopted close restores focus to pane 2.
        closing.finishPaneClose(adopted, failed: true)
        #expect(shown.content.focus.state.pane == k2)
        #expect(shown.content.layoutModel.focusedPane?.rawValue == k2)

        // Settled close clears on the next snapshot even if the daemon kept the pane.
        let settled = try #require(closing.showPaneClose())
        shown.echo(columns)
        #expect(shown.content.layoutModel.isClosing(closing.layoutPaneID), "pre-settlement snapshot dropped hold")
        closing.finishPaneClose(settled, failed: false)
        shown.echo(columns)
        #expect(!shown.content.layoutModel.isClosing(closing.layoutPaneID), "post-settlement snapshot left pane hidden")
        #expect(shown.layout?.contains(closing.layoutPaneID) == true)

        // Refused non-view-changing close (CLI/MCP without focus: true) must not desync layout focus from FocusCoordinator.
        try shown.focus(2)
        let cliClose = try #require(ActionRunScope.carrying(ActionRunScope(origin: .cli, allowsViewChange: false)) {
            closing.showPaneClose()
        })
        #expect(shown.content.focus.state.pane == k1)
        ActionRunScope.carrying(ActionRunScope(origin: .cli, allowsViewChange: false)) {
            closing.finishPaneClose(cliClose, failed: true)
        }
        #expect(shown.content.focus.state.pane == k1)
        #expect(shown.content.layoutModel.focusedPane?.rawValue == k1)
    }
}
