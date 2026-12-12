import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

/// Verifies `PaneTargetGeometry`, `TargetTerminalSizing`, `CEFPaneHost.creationSize`, and
/// `PaneContentView.parkedFrame(of:)` under 1x/2x scale, vertical tabs, chat/browser chrome,
/// 1->2 dock lone-tab bar transitions, 1->2 screen bar transitions, and projected splits/rows/columns.
@MainActor
@Suite(.closesItsWindows)
struct PaneTargetGeometryTests {
    private static let sampleMetrics = PaneChromeMetrics(stripHeight: 32, tabHeight: 24, panePadding: 0)

    private static let cellPixels1x = CGSize(width: 8, height: 16)
    private static let cellPixels2x = CGSize(width: 16, height: 32)

    @Test func singlePaneRectsSnapToExplicitScaleAndDeductScreenBarOnlyWithTwoOrMoreScreens() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let style = LayoutStyle()
        let oneScreen = PaneTargetGeometry(
            windowContentBounds: bounds, windowScale: 2, docks: WindowDocks(),
            dockGap: 4, screenCount: 1, screenBarHeight: 30, style: style, chromeMetrics: Self.sampleMetrics
        )
        let twoScreens = PaneTargetGeometry(
            windowContentBounds: bounds, windowScale: 2, docks: WindowDocks(),
            dockGap: 4, screenCount: 2, screenBarHeight: 30, style: style, chromeMetrics: Self.sampleMetrics
        )

        let r1 = oneScreen.singlePaneRects(chrome: .terminal())
        let r2 = twoScreens.singlePaneRects(chrome: .terminal())

        #expect(r1.layout == bounds)
        #expect(r2.layout.height == bounds.height - 30)
        #expect(abs((r1.contentHost.height - r2.contentHost.height) - 30) <= 1)
        #expect(r1.contentHost.minY == Self.sampleMetrics.stripHeight)
        #expect(r1.contentHost.height == r1.padded.height - Self.sampleMetrics.stripHeight)

        let oneScale = PaneTargetGeometry(
            windowContentBounds: CGRect(x: 0, y: 0, width: 1001.5, height: 700), windowScale: 1,
            docks: WindowDocks(), dockGap: 4, screenCount: 1, screenBarHeight: 30, style: style, chromeMetrics: Self.sampleMetrics
        ).singlePaneRects(chrome: .terminal())
        #expect(oneScale.scale == 1)
        #expect(oneScale.contentHost.width == oneScale.contentHost.width.rounded())
        #expect(PaneTargetGeometry.resolvedScale(windowScale: 1) == 1)
        #expect(PaneTargetGeometry.resolvedScale(windowScale: 2) == 2)
        #expect(PaneTargetGeometry.resolvedScale(windowScale: 0, fallback: 2) == 2)
    }

    @Test func contentHostDeductsTerminalStripEvenWhenLeavingTabRowChatOrBandBrowser() {
        let paneBounds = CGRect(x: 0, y: 0, width: 900, height: 600)
        let chatChrome = PaneTargetGeometry.PaneChrome(hidesStrip: false, barOnBottom: false, verticalTabWidth: 0, fillsPane: true)
        let browserBandChrome = PaneTargetGeometry.PaneChrome(hidesStrip: false, barOnBottom: false, verticalTabWidth: 0, fillsPane: true)
        let terminalChrome = PaneTargetGeometry.PaneChrome.terminal(hidesStrip: false, barOnBottom: false, verticalTabWidth: 0)
        let bottomBarTerminal = PaneTargetGeometry.PaneChrome.terminal(hidesStrip: false, barOnBottom: true, verticalTabWidth: 0)

        let chatHost = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: chatChrome, chromeMetrics: Self.sampleMetrics, scale: 2)
        let bandHost = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: browserBandChrome, chromeMetrics: Self.sampleMetrics, scale: 2)
        let termHost = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: terminalChrome, chromeMetrics: Self.sampleMetrics, scale: 2)
        let bottomHost = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: bottomBarTerminal, chromeMetrics: Self.sampleMetrics, scale: 2)

        #expect(chatHost == paneBounds)
        #expect(bandHost == paneBounds)
        #expect(termHost.minY == Self.sampleMetrics.stripHeight)
        #expect(termHost.height == paneBounds.height - Self.sampleMetrics.stripHeight)
        #expect(bottomHost.minY == 0)
        #expect(bottomHost.height == paneBounds.height - Self.sampleMetrics.stripHeight)
    }

    @Test func contentHostAndParkedFrameRespectCollapsedAndExpandedVerticalTabs() {
        let paneBounds = CGRect(x: 0, y: 0, width: 900, height: 600)
        let collapsed = PaneTargetGeometry.contentHostRect(
            in: paneBounds,
            chrome: .terminal(hidesStrip: true, verticalTabWidth: VerticalTabListView.collapsedWidth),
            chromeMetrics: Self.sampleMetrics, scale: 2
        )
        let expanded = PaneTargetGeometry.contentHostRect(
            in: paneBounds,
            chrome: .terminal(hidesStrip: true, verticalTabWidth: VerticalTabListView.expandedWidth),
            chromeMetrics: Self.sampleMetrics, scale: 2
        )
        #expect(collapsed.minX == VerticalTabListView.collapsedWidth)
        #expect(collapsed.width == paneBounds.width - VerticalTabListView.collapsedWidth)
        #expect(expanded.minX == VerticalTabListView.expandedWidth)
        #expect(expanded.width == paneBounds.width - VerticalTabListView.expandedWidth)
        #expect(expanded.width < collapsed.width)

        let paneView = PaneContentView(stripModel: TabStripModel())
        paneView.frame = paneBounds
        paneView.showStrip(hidden: false, vertical: PaneVerticalTabs(collapsed: false, expandsOnHover: false))
        paneView.layoutSubtreeIfNeeded()
        #expect(paneView.reservedVerticalTabWidth == VerticalTabListView.expandedWidth)
        #expect(abs(paneView.contentHost.frame.minX - VerticalTabListView.expandedWidth) <= 0.5)
        #expect(abs(paneView.contentHost.frame.width - (paneBounds.width - VerticalTabListView.expandedWidth)) <= 0.5)
    }

    @Test func projectedSplitColumnAndRowRectsComputeTargetTerminalGrids() throws {
        let p1 = LayoutPaneID(rawValue: "p1")
        let layout: ScreenLayout = .splits(.leaf(p1))
        let solver = PaneTargetGeometry(
            windowContentBounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
            windowScale: 2, docks: WindowDocks(), dockGap: 4, screenCount: 1,
            screenBarHeight: 30, style: LayoutStyle(), chromeMetrics: Self.sampleMetrics
        )
        let estimate: TargetTerminalSizing.GridEstimator = { size, scale in
            NewTerminalGrid.estimate(hostSize: size, scale: scale, cellPixels: scale == 2 ? Self.cellPixels2x : Self.cellPixels1x, padding: .ghosttyDefault)
                .map { CellSize(cols: $0.columns, rows: $0.rows) }
        }

        let single = try #require(TargetTerminalSizing.singlePaneCellSize(solver: solver, estimate: estimate))
        let hSplit = try #require(TargetTerminalSizing.splitCellSize(
            solver: solver, splitting: p1, in: layout, axis: .horizontal, evenSizing: true,
            workspaceID: nil, chrome: .terminal(), estimate: estimate
        ))
        let vSplit = try #require(TargetTerminalSizing.splitCellSize(
            solver: solver, splitting: p1, in: layout, axis: .vertical, evenSizing: true,
            workspaceID: nil, chrome: .terminal(), estimate: estimate
        ))
        let twoScreen = try #require(TargetTerminalSizing.singlePaneCellSize(solver: solver, screenCount: 2, estimate: estimate))

        #expect(hSplit.cols < single.cols)
        #expect(abs(hSplit.rows - single.rows) <= 1)
        #expect(vSplit.rows < single.rows)
        #expect(abs(vSplit.cols - single.cols) <= 1)
        #expect(twoScreen.rows < single.rows, "2nd screen bar must reduce target terminal row count")

        let colLayout: ScreenLayout = .columns([LayoutColumn(id: CmuxNextLayout.ColumnID(rawValue: "c1"), width: 1, root: .leaf(p1))])
        let newCol = try #require(TargetTerminalSizing.newColumnCellSize(
            solver: solver, in: colLayout, after: p1, width: 0.5, workspaceID: nil, estimate: estimate
        ))
        let newRow = try #require(TargetTerminalSizing.newRowCellSize(
            solver: solver, below: p1, in: colLayout, heightPermille: 500, workspaceID: nil, estimate: estimate
        ))
        #expect(newCol.cols < single.cols)
        #expect(newRow.rows < single.rows)
    }

    @Test func cefPaneHostCreationSizeUsesTargetSizeInsteadOfDefault1280x800() {
        let explicitTarget = NSSize(width: 940, height: 615)
        let withTarget = CEFPaneHost.creationSize(for: .zero, targetSize: explicitTarget)
        #expect(withTarget == explicitTarget)

        let fallback = CEFPaneHost.creationSize(for: .zero, targetSize: nil)
        #expect(fallback == NSSize(width: 1280, height: 800))
    }

    @Test func dockLoneTabTransitionShowsTabStripWhenAddingSecondTab() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let dock = DockSnapshot(edge: .left, mode: .docked, role: .agentChat, isPinned: true, allowsTabs: true)
        let tab = TabSnapshot(surface: 1, kind: .pty, title: "shell")
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), columns: [ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1), dock: dock)],
                                    panes: [PaneSnapshot(id: 1, tabs: [tab])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "Home", screens: [screen])]))
        let model = try #require(store.workspaces.first?.screens.first?.panes.first)
        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
        let controller = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id),
                                        services: services, state: WindowState(record: record))
        defer { controller.teardown() }

        let existingChrome = paneTargetTerminalChrome(controller, addingTab: false)
        let addingChrome = paneTargetTerminalChrome(controller, addingTab: true)
        #expect(existingChrome.hidesStrip, "lone tab in pinned dock hides tab strip")
        #expect(!addingChrome.hidesStrip, "adding 2nd tab to pinned dock shows tab strip")

        let paneBounds = CGRect(x: 0, y: 0, width: 420, height: 700)
        let oneTab = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: existingChrome, chromeMetrics: Self.sampleMetrics, scale: 2)
        let twoTabs = PaneTargetGeometry.contentHostRect(in: paneBounds, chrome: addingChrome, chromeMetrics: Self.sampleMetrics, scale: 2)
        #expect(oneTab.height == paneBounds.height)
        #expect(twoTabs.height == paneBounds.height - Self.sampleMetrics.stripHeight)
    }
}
