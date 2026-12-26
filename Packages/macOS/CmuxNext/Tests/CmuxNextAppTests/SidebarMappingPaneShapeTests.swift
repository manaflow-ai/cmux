import CoreGraphics
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextSidebar
import Testing

/// Sidebar hover preview split proportions: docked columns take a share of the whole viewport while scrolling
/// strip columns share the remaining strip (`1 - leftShare - rightShare`), matching `DockStripGeometry`.
@MainActor
@Suite struct SidebarMappingPaneShapeTests {
    private static func workspace(columns: [ColumnSnapshot], panes: [PaneSnapshot]) -> WorkspaceModel {
        let layout: LayoutNode = panes.first.map { .leaf($0.id) } ?? .unknown
        let screen = ScreenSnapshot(id: 1, layout: layout, columns: columns, panes: panes)
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        return store.workspaces[0]
    }

    private static func pane(_ id: UInt64, kind: TabKind, focusedAt: UInt64 = 1) -> PaneSnapshot {
        PaneSnapshot(id: PaneID(rawValue: id), focusedAt: focusedAt,
                     tabs: [TabSnapshot(surface: SurfaceID(rawValue: id), kind: kind, title: "t\(id)")])
    }

    @Test func dockedLeftChatHalfAndFullWidthStripNewTabSplitFiftyFifty() throws {
        let dock = DockSnapshot(edge: .left, mode: .docked, role: .agentChat)
        let ws = Self.workspace(
            columns: [
                ColumnSnapshot(id: 10, width: 0.5, layout: .leaf(1), dock: dock),
                ColumnSnapshot(id: 11, width: 1.0, layout: .leaf(2)),
            ],
            panes: [Self.pane(1, kind: .conversation, focusedAt: 2), Self.pane(2, kind: .browser, focusedAt: 1)]
        )
        let shape = try #require(SidebarMapping.paneShape(ws))
        let frames = shape.frames(in: CGRect(x: 0, y: 0, width: 202, height: 64), gap: 2)
        #expect(frames.count == 2)
        #expect(abs(frames[0].frame.width - 100) < 0.5, "50% docked chat shrank to \(frames[0].frame.width)")
        #expect(abs(frames[1].frame.width - 100) < 0.5, "50% New Tab stretched to \(frames[1].frame.width)")
    }

    @Test func dockedLeftFortyPercentLeavesSixtyPercentForTwoScrollingColumns() throws {
        let dock = DockSnapshot(edge: .left, mode: .docked, role: .agentChat)
        let ws = Self.workspace(
            columns: [
                ColumnSnapshot(id: 10, width: 0.4, layout: .leaf(1), dock: dock),
                ColumnSnapshot(id: 11, width: 0.5, layout: .leaf(2)),
                ColumnSnapshot(id: 12, width: 0.5, layout: .leaf(3)),
            ],
            panes: [Self.pane(1, kind: .conversation), Self.pane(2, kind: .browser), Self.pane(3, kind: .pty)]
        )
        let shape = try #require(SidebarMapping.paneShape(ws))
        let frames = shape.frames(in: CGRect(x: 0, y: 0, width: 204, height: 64), gap: 2)
        #expect(frames.count == 3)
        #expect(abs(frames[0].frame.width - 80) < 0.5)
        #expect(abs(frames[1].frame.width - 60) < 0.5)
        #expect(abs(frames[2].frame.width - 60) < 0.5)
    }

    @Test func leftAndRightDocksOrderByEdgeAndClampToMaxShareBoth() throws {
        let leftDock = DockSnapshot(edge: .left, mode: .docked)
        let rightDock = DockSnapshot(edge: .right, mode: .docked)
        let ws = Self.workspace(
            // Deliberately out of visual order (right dock before scrolling strip).
            columns: [
                ColumnSnapshot(id: 12, width: 0.6, layout: .leaf(3), dock: rightDock),
                ColumnSnapshot(id: 11, width: 1.0, layout: .leaf(2)),
                ColumnSnapshot(id: 10, width: 0.3, layout: .leaf(1), dock: leftDock),
            ],
            panes: [Self.pane(1, kind: .conversation), Self.pane(2, kind: .browser), Self.pane(3, kind: .pty)]
        )
        let shape = try #require(SidebarMapping.paneShape(ws))
        let frames = shape.frames(in: CGRect(x: 0, y: 0, width: 204, height: 64), gap: 2)
        #expect(frames.count == 3)
        // Left dock 0.30, scrolling strip 1 - 0.30 - 0.40 = 0.30, right dock clamped to maxShareBoth = 0.40.
        #expect(frames.map(\.pane.kind) == [.harness, .browser, .terminal])
        #expect(abs(frames[0].frame.width - 60) < 0.5)
        #expect(abs(frames[1].frame.width - 60) < 0.5)
        #expect(abs(frames[2].frame.width - 80) < 0.5)
    }

    @Test func topAndBottomDockBandsSplitVertically() throws {
        let bottomDock = DockSnapshot(edge: .bottom, mode: .docked)
        let ws = Self.workspace(
            columns: [
                ColumnSnapshot(id: 10, width: 1.0, layout: .leaf(1)),
                ColumnSnapshot(id: 11, width: 0.25, layout: .leaf(2), dock: bottomDock),
            ],
            panes: [Self.pane(1, kind: .browser), Self.pane(2, kind: .pty)]
        )
        let shape = try #require(SidebarMapping.paneShape(ws))
        let frames = shape.frames(in: CGRect(x: 0, y: 0, width: 200, height: 102), gap: 2)
        #expect(frames.count == 2)
        #expect(abs(frames[0].frame.height - 75) < 0.5)
        #expect(abs(frames[1].frame.height - 25) < 0.5)
        #expect(frames[0].frame.width == 200 && frames[1].frame.width == 200)
    }

    @Test func multiRowColumnPreservesRowHeightProportions() throws {
        let column = ColumnSnapshot(
            id: 10, width: 1.0,
            layout: .split(id: nil, resourceID: nil, direction: .down, ratio: 0.5, a: .leaf(1), b: .leaf(2)),
            rows: [
                RowSnapshot(id: RowID(rawValue: 100), height: 300, layout: .leaf(1)),
                RowSnapshot(id: RowID(rawValue: 101), height: 700, layout: .leaf(2)),
            ]
        )
        let ws = Self.workspace(columns: [column], panes: [Self.pane(1, kind: .conversation), Self.pane(2, kind: .pty)])
        let shape = try #require(SidebarMapping.paneShape(ws))
        let frames = shape.frames(in: CGRect(x: 0, y: 0, width: 200, height: 102), gap: 2)
        #expect(frames.count == 2)
        #expect(abs(frames[0].frame.height - 30) < 0.5)
        #expect(abs(frames[1].frame.height - 70) < 0.5)
    }
}
