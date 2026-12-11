import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextTerminal

extension PaneController {
    /// Target spawn size for a new terminal tab in this pane (`PaneTargetGeometry` + `NewTerminalGrid`).
    var newTerminalSize: CellSize? { paneTerminalSize(self, addingTab: true) }
    /// Target size for an existing terminal tab in this pane (cold attach, restore, guest, remote).
    var existingTerminalSize: CellSize? { paneTerminalSize(self, addingTab: false) }
}

func paneTerminalSize(_ pane: PaneController, addingTab: Bool) -> CellSize? {
    let scale = pane.view.window?.backingScaleFactor ?? pane.view.explicitBackingScale ?? pane.workspace.flatMap { workspaceTargetGeometry($0)?.windowScale } ?? pane.view.targetBackingScale
    guard let targetHostSize = paneTargetTerminalContentSize(pane, addingTab: addingTab), targetHostSize.width >= 1, targetHostSize.height >= 1 else { return nil }
    let host = pane.view.contentHost
    let matchesHost = abs(host.bounds.width - targetHostSize.width) <= 0.5 && abs(host.bounds.height - targetHostSize.height) <= 0.5
    let shown: TerminalGridSize? = matchesHost ? pane.selectedTab.flatMap { pane.guestTerminal?.key == $0.id ? pane.guestTerminal?.entry.session : pane.services.cache.existingTerminal($0.id)?.session }.flatMap { $0.view.superview === host ? $0.gridForNewTerminal : nil } : nil
    return NewTerminalGrid(shownTerminalGrid: shown, hostSize: targetHostSize, scale: scale, cellPixels: pane.services.cache.configuredCellPixelSize(scale: scale), padding: GhosttyRuntime.shared.terminalPadding).grid.map { CellSize(cols: $0.columns, rows: $0.rows) }
}

func paneTargetTerminalChrome(_ pane: PaneController, addingTab: Bool = true) -> PaneTargetGeometry.PaneChrome {
    let nextCount = pane.pane.tabs.count + (addingTab ? 1 : 0), verticalWidth = pane.view.reservedVerticalTabWidth
    let dockHides = pane.daemon.store.pinnedDock(holding: pane.pane.handle)?.hidesTabBar(shownTabs: nextCount) ?? false
    let windowDockHides = !dockHides && LayoutTunables.dockedWorkspaces.value && (pane.workspace.flatMap { pane.services.windowController(showing: pane)?.state.docks.hidesTabBar(of: $0.workspace.id, shownTabs: nextCount) } ?? false)
    return .terminal(hidesStrip: pane.hidesTabBar || pane.isAppPane || dockHides || windowDockHides || verticalWidth > 0, barOnBottom: pane.view.barPosition == .bottom, verticalTabWidth: verticalWidth)
}

func paneTargetTerminalContentSize(_ pane: PaneController, addingTab: Bool = true) -> CGSize? {
    let chrome = paneTargetTerminalChrome(pane, addingTab: addingTab)
    if pane.view.bounds.width >= 1, pane.view.bounds.height >= 1 { return PaneTargetGeometry.contentHostRect(in: pane.view.bounds, chrome: chrome, chromeMetrics: .current, scale: pane.view.targetBackingScale).size }
    return pane.workspace.flatMap { ws in ws.layoutModel.activeScreen.flatMap { workspaceTargetGeometry(ws)?.rects(for: pane.layoutPaneID, in: $0.layout, workspaceID: ws.workspace.id, chrome: chrome)?.contentHost.size } }
}

func paneProjectedSplitTerminalSize(_ pane: PaneController, axis: SplitAxis, ratio: Double = 0.5, insertFirst: Bool = false) -> CellSize? {
    guard let ws = pane.workspace, let layout = ws.layoutModel.activeScreen?.layout else { return pane.newTerminalSize }
    let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: pane.view.barPosition == .bottom, verticalTabWidth: pane.view.reservedVerticalTabWidth)
    return TargetTerminalSizing.splitCellSize(solver: workspaceTargetGeometry(ws), splitting: pane.layoutPaneID, in: layout, axis: axis, ratio: ratio, insertFirst: insertFirst, evenSizing: ws.layoutModel.splitSizing == .even, workspaceID: ws.workspace.id, chrome: chrome) { servicesCellSize(pane.services, hostSize: $0, scale: $1) } ?? pane.newTerminalSize
}

func paneForkTerminalSize(_ pane: PaneController, destination: TerminalForkPlacement, rowHeight: Int) -> CellSize? {
    switch destination {
    case let .split(down, swap): paneProjectedSplitTerminalSize(pane, axis: down ? .vertical : .horizontal, insertFirst: swap)
    case let .column(left): pane.workspace.flatMap { workspaceProjectedNewColumnTerminalSize($0, after: pane.layoutPaneID, left: left) }
    case .row: pane.workspace.flatMap { workspaceProjectedNewRowTerminalSize($0, below: pane.layoutPaneID, height: rowHeight) }
    case .tab: pane.newTerminalSize
    case .workspace: servicesSinglePaneTerminalSize(pane.services)
    }
}

func workspaceTargetGeometry(_ ws: WorkspaceContentController) -> PaneTargetGeometry? {
    let win = ws.services.windows.controllers.first { $0.content === ws || $0.parked.values.contains { $0 === ws } }
    let bounds = (win?.root.contentHost.bounds).flatMap { $0.width >= 1 && $0.height >= 1 ? $0 : nil } ?? ws.layoutView.bounds
    return TargetTerminalSizing.solver(windowBounds: bounds, windowScale: ws.layoutView.window?.backingScaleFactor ?? win?.window?.backingScaleFactor, docks: win?.state.docks ?? WindowDocks(), dockGap: WindowController.multiViewGap, screenCount: max(1, ws.layoutModel.screens.count), style: ws.layoutModel.style)
}

func workspaceProjectedSplitTerminalSize(_ ws: WorkspaceContentController, splitting pane: LayoutPaneID, axis: SplitAxis, ratio: Double = 0.5, insertFirst: Bool = false) -> CellSize? {
    if let controller = ws.panes[pane] { return paneProjectedSplitTerminalSize(controller, axis: axis, ratio: ratio, insertFirst: insertFirst) }
    guard let layout = ws.layoutModel.activeScreen?.layout else { return nil }
    let chrome = PaneTargetGeometry.PaneChrome.terminal(barOnBottom: DesignSettings.shared.tabBarPosition == .bottom)
    return TargetTerminalSizing.splitCellSize(solver: workspaceTargetGeometry(ws), splitting: pane, in: layout, axis: axis, ratio: ratio, insertFirst: insertFirst, evenSizing: ws.layoutModel.splitSizing == .even, workspaceID: ws.workspace.id, chrome: chrome) { servicesCellSize(ws.services, hostSize: $0, scale: $1) }
}

func workspaceProjectedNewColumnTerminalSize(_ ws: WorkspaceContentController, after pane: LayoutPaneID, left: Bool = false, width: Double? = nil, dock: DockColumn? = nil) -> CellSize? {
    guard let layout = ws.layoutModel.activeScreen?.layout else { return nil }
    return TargetTerminalSizing.newColumnCellSize(solver: workspaceTargetGeometry(ws), in: layout, after: pane, left: left, width: width ?? ws.layoutModel.newColumnWidth(nextTo: pane), dock: dock, workspaceID: ws.workspace.id) { servicesCellSize(ws.services, hostSize: $0, scale: $1) }
}

func workspaceProjectedNewRowTerminalSize(_ ws: WorkspaceContentController, below pane: LayoutPaneID, height: Int? = nil) -> CellSize? {
    guard let layout = ws.layoutModel.activeScreen?.layout else { return nil }
    return TargetTerminalSizing.newRowCellSize(solver: workspaceTargetGeometry(ws), below: pane, in: layout, heightPermille: height, workspaceID: ws.workspace.id) { servicesCellSize(ws.services, hostSize: $0, scale: $1) }
}

func workspaceProjectedNewScreenTerminalSize(_ ws: WorkspaceContentController, nextScreenCount: Int? = nil) -> CellSize? {
    TargetTerminalSizing.singlePaneCellSize(solver: workspaceTargetGeometry(ws), screenCount: max(2, nextScreenCount ?? (ws.layoutModel.screens.count + 1)), workspaceID: ws.workspace.id) { servicesCellSize(ws.services, hostSize: $0, scale: $1) }
}

func windowTargetGeometry(_ controller: WindowController) -> PaneTargetGeometry? {
    TargetTerminalSizing.solver(windowBounds: controller.root.contentHost.bounds, windowScale: controller.window?.backingScaleFactor, docks: controller.state.docks, dockGap: WindowController.multiViewGap, screenCount: 1, style: controller.content?.layoutModel.style ?? LayoutStyle())
}

func windowSinglePaneContentSize(_ controller: WindowController) -> NSSize? {
    TargetTerminalSizing.singlePaneContentSize(solver: windowTargetGeometry(controller))
}

func windowSinglePaneTerminalSize(_ controller: WindowController, screenCount: Int = 1) -> CellSize? {
    TargetTerminalSizing.singlePaneCellSize(solver: windowTargetGeometry(controller), screenCount: screenCount) { servicesCellSize(controller.services, hostSize: $0, scale: $1) }
}

func servicesCellSize(_ services: AppServices, hostSize: CGSize, scale: CGFloat) -> CellSize? {
    NewTerminalGrid.estimate(hostSize: hostSize, scale: scale, cellPixels: services.cache.configuredCellPixelSize(scale: scale), padding: GhosttyRuntime.shared.terminalPadding).map { CellSize(cols: $0.columns, rows: $0.rows) }
}

func servicesSinglePaneTerminalSize(_ services: AppServices, in window: NSWindow? = nil) -> CellSize? {
    let controller = window.flatMap { win in services.windows.controllers.first { $0.window === win } } ?? services.windows.active
    return controller.flatMap { windowSinglePaneTerminalSize($0) }
}
