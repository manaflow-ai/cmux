import AppKit
import CmuxNextAppCore
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextFocusUI
import CmuxNextLayout

/// Keeps a window's app overlays above its content child windows.
///
/// Chromium pages are child `NSWindow`s that the CEF fork orders above the
/// whole parent content, so anything drawn in the parent window (focus
/// ring, inactive dim, drop highlight) disappears behind them. Two rules fix
/// this for every overlay:
///
/// - Visual overlays live in the layout's `OverlayPlane`. While the window
///   has a visible content child window, the plane moves into one
///   click-through overlay panel that is a child window ordered directly
///   above every content child window; otherwise it stays in the root view
///   (no extra window, no extra memory). Items are positioned in the root's
///   coordinates either way, so static rings and animated drop zones take
///   the same path.
/// - Overlays that draw and take the mouse (the screen switcher) stay in
///   the parent and are reported to pages as occlusion rects
///   (`BrowserWindowOcclusionProviding`): the fork masks the page there and
///   routes the mouse to the parent.
/// - Divider hit areas draw nothing over panes, so they do not mask pages:
///   `DividerMouseCatchers` covers them with click-catching panels above
///   the pages that forward the mouse to the parent.
///
/// App panels that are child windows (palette, hover cards, group editor)
/// stay above the overlay panel. Child window z-order is the order of
/// `childWindows` (bottom to top) and `order(_:relativeTo:)` has no effect on
/// child windows, so reordering re-adds windows. The fork re-adds a page
/// window whenever it becomes visible, so the order is checked whenever a
/// child window of this window appears, moves, or becomes key, on every
/// event cycle of the window, and whenever the plane syncs.
@MainActor
final class WindowOverlayLayer {
    enum Placement: String { case inWindow, overlayWindow }
    typealias PageUpdateNeed = WindowOverlayPageUpdateNeed
    typealias LayoutDirty = WindowOverlayLayoutDirty
    typealias Phase = WindowOverlayPhase

    private unowned let window: NSWindow
    /// The window's overlay host: its panel holds the planes (below every
    /// presented overlay) and keeps the order above page windows.
    private var host: WindowOverlayHost { WindowOverlayHost.host(for: window) }
    private var planes: [OverlayPlane] = []
    private(set) var placement: Placement = .inWindow
    /// Interactive overlay rects in window coordinates.
    private(set) var interactiveRects: [CGRect] = []
    /// The layout's divider hit areas in window coordinates (`debug.layers`
    /// `divider_areas_in_window`: pane dividers only, which the perf gate and
    /// live drag scripts grab).
    private(set) var dividerAreas: [LayoutMouseArea] = []
    /// The sidebar's resize band (`setSidebarResizeBand`).
    private(set) var sidebarResizeArea: LayoutMouseArea?
    /// What the catcher panels cover: the divider areas, the sidebar's resize band last.
    private(set) var catcherAreas: [LayoutMouseArea] = []
    static let sidebarResizeAreaID = "sidebar.resize"
    let catchers: DividerMouseCatchers
    private var observers: [any NSObjectProtocol] = []
    private(set) var phase: Phase = .idle
    /// Deferred page update queued by a move/resize outside a layout pass, cleared on teardown or layout completion.
    private var queuedPageUpdate: PageUpdateNeed = .none
    var isEvaluating: Bool { phase.isEvaluating }
    var isTornDown: Bool { phase == .tornDown }
    /// Depth of the window's layout pass (`ShellWindow.layoutIfNeeded`).
    var layoutDepth: Int { phase.layoutDepth }
    /// In-tree pages on: the page child windows that still showed (`debug.layers` `retired_page_windows`).
    private var pageWindowSightings = InTreePageWindowSightings()
    /// In-tree pages on: the last page child windows that showed; must stay empty.
    var retiredPageWindowSightings: [String] { pageWindowSightings.sightings }
    /// Reorders done (for `debug.layers`).
    var reorderCount: Int { WindowOverlayHost.existingHost(for: window)?.reorderCount ?? 0 }

    init(window: NSWindow) {
        self.window = window
        catchers = DividerMouseCatchers(window: window)
        // Native resize handles also need modal changes before the first
        // page window appears, including when all pages are in-tree.
        host.onBlockingChange = { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.syncCatchers()
        }
        let center = NotificationCenter.default
        // An occluder (the sidebar) moved: pages re-read their occlusion rects.
        // The sidebar reports from WindowRootView.layout(): inside the
        // window's layout pass the pages follow after it.
        WindowOverlayHost.host(for: window).onOccludersChange = { [weak self] in
            guard let self, !self.planes.contains(where: { $0.carriesPageUpdate() }) else { return }
            self.requestPageUpdate()
        }
        observers.append(center.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { // main-proof: observer on queue: .main
                guard let self, !self.isTornDown else { return }
                // Reset any depth left over by an exception AppKit caught mid-pass.
                let dirty = self.phase.resetLayout() ?? LayoutDirty()
                self.windowDidLayoutWork(dirty)
                self.evaluate()
            }
        })
        // Any move or resize source (drag, an Accessibility client such as
        // Rectangle, a display, Space or fullscreen change): the overlay
        // follows, and every Chromium page re-applies its geometry now and
        // once more after the layout pass that the change schedules.
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didEndLiveResizeNotification,
                     NSWindow.didChangeBackingPropertiesNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.parentGeometryDidChange() } // main-proof: observer on queue: .main
            })
        }
        // A page window appears (the fork shows it inactive and adds it as a
        // child), moves, or takes key: check the order at once.
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMoveNotification,
                     NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let child = note.object as? NSWindow
                let moved = note.name == NSWindow.didMoveNotification || note.name == NSWindow.didResizeNotification
                MainActor.assumeIsolated { // main-proof: observer on queue: .main
                    guard let self, let child, child !== self.window, child.parent === self.window else { return }
                    self.evaluate()
                    if moved {
                        self.pageWindowDidChangeFrame(child)
                    }
                }
            })
        }
    }

    func teardown() {
        phase.tearDown(); queuedPageUpdate = .none; sidebarResizeArea = nil
        catchers.teardown()
        observers.forEach(NotificationCenter.default.removeObserver); observers.removeAll()
        for plane in planes { (plane.home as? LayoutRootView)?.returnPlaneHome() }; planes.removeAll()
        (window.contentView as? WindowRootView)?.cornerFlush.returnRimOverlayHome()
        WindowOverlayHost.existingHost(for: window)?.setPlanesWantPanel(false)
    }

    // MARK: Planes

    func adopt(_ plane: OverlayPlane) {
        guard !isTornDown, !planes.contains(where: { $0 === plane }) else { return }
        planes.append(plane); place(plane); updateInteractiveRects(); evaluate()
    }

    func release(_ plane: OverlayPlane) {
        planes.removeAll { $0 === plane }; updateInteractiveRects(); evaluate()
    }

    /// Layout root finished `layout()` outside the window's pass (`layoutSubtreeIfNeeded`).
    func planeDidLayout(_ plane: OverlayPlane) {
        guard layoutDepth == 0, !isTornDown else { return }
        windowDidLayoutWork(LayoutDirty())
    }

    func windowWillLayout() {
        guard !isTornDown else { return }
        let pending = layoutDepth == 0 ? queuedPageUpdate : .none
        if layoutDepth == 0 { queuedPageUpdate = .none }
        phase.beginLayout(initialPageUpdate: pending)
    }

    /// The window's layout pass ended: resync panel planes, then pages and catchers once.
    func windowDidLayout() {
        guard let dirty = phase.endLayout() else { return }
        windowDidLayoutWork(dirty)
    }

    private func windowDidLayoutWork(_ dirty: LayoutDirty) {
        guard !isTornDown else { return }
        var pageUpdate = dirty.pageUpdate
        if dirty.geometry { parentGeometryDidChange() }
        if dirty.evaluate { evaluate() }
        resyncPanelPlanes()
        if dirty.rectsChanged { updateInteractiveRects(); evaluate() }
        #if DEBUG || CMUX_BENCH_HOOKS
        for plane in planes { recordRingLag(plane) }
        #endif
        pageUpdate.merge(queuedPageUpdate); queuedPageUpdate = .none
        guard pageUpdate != .none, !isTornDown else { return }
        for plane in planes { plane.syncFrame() }
        requestPageUpdate(force: pageUpdate == .forced)
    }

    /// Planes in the overlay panel take their frame from their home rect (no-op when unchanged).
    private func resyncPanelPlanes() {
        guard placement == .overlayWindow, !isTornDown else { return }
        for plane in planes where !plane.isHome { (plane.home as? LayoutRootView)?.resyncOverlay() }
        placeCornerFlushRim()
    }

    /// Pane corners or padding changed: pages re-read their clip shape.
    func paneShapesDidChange() { requestPageUpdate() }

    /// `shapesChanged`: a pane's strip clip changed too; the pages hear both in one update (one per overlay sync).
    func interactiveRectsDidChange(shapesChanged: Bool = false) {
        guard !isTornDown else { return }
        // Inside the window's layout pass: pages and catcher panels follow after it (`windowDidLayout`).
        if phase.recordInLayout({ $0.rectsChanged = true; if shapesChanged { $0.pageUpdate.merge(.normal) } }) { return }
        updateInteractiveRects(shapesChanged: shapesChanged); evaluate()
    }

    /// The sidebar's resize band in window coordinates (nil: hidden). It
    /// reaches over the pane beside the sidebar, so over a page it gets a
    /// catcher panel like a divider's hit area; a page with focus holds key
    /// and would take the mouse there (Leo 2026-10-20).
    func setSidebarResizeBand(_ rect: CGRect?) {
        let area = rect.map { LayoutMouseArea(id: Self.sidebarResizeAreaID, rect: $0, resizesColumns: true) }
        guard !isTornDown, area != sidebarResizeArea else { return }
        sidebarResizeArea = area
        interactiveRectsDidChange()
    }

    private func place(_ plane: OverlayPlane) {
        switch placement {
        case .inWindow:
            (plane.home as? LayoutRootView)?.returnPlaneHome()
        case .overlayWindow:
            guard !isTornDown else { return }
            let container = host.panel.planeContainer
            if plane.superview !== container { container.addSubview(plane) }
            plane.syncFrame()
        }
    }

    /// Places `CornerFlushChrome`'s hairline rim overlay above Chromium child windows while pages show.
    private func placeCornerFlushRim() {
        guard let cf = (window.contentView as? WindowRootView)?.cornerFlush else { return }
        if placement == .overlayWindow, !isTornDown { cf.placeRimOverlay(in: host.panel.planeContainer) } else { cf.returnRimOverlayHome() }
    }

    private func updateInteractiveRects(shapesChanged: Bool = false) {
        var rects: [CGRect] = []
        var areas: [LayoutMouseArea] = []
        for plane in planes {
            guard let root = plane.home as? LayoutRootView, root.window === window else { continue }
            rects += root.interactiveOverlayRects.map { root.convert($0, to: nil) }
            areas += root.dividerMouseAreas.map { area in
                var area = area
                area.rect = root.convert(area.rect, to: nil)
                return area
            }
        }
        dividerAreas = areas
        if let sidebarResizeArea { areas.append(sidebarResizeArea) }
        // A spring or a divider drag moves the dividers on every display frame or pointer event: the catcher panels
        // (one window move each) follow once, at the landing or release, which the root reports even when no rect
        // changes then (`isInLayoutMotion`). The pressed panel keeps the drag's events and cursor where it is.
        let springing = planes.contains { ($0.home as? LayoutRootView)?.isInLayoutMotion == true }
        if areas != catcherAreas, !springing {
            catcherAreas = areas
            syncCatchers()
        }
        guard rects != interactiveRects || shapesChanged else { return }
        interactiveRects = rects
        requestPageUpdate(geometryOnly: !shapesChanged) // no clip shape changed: only moved pages work geometry out
    }

    // MARK: Placement and order

    /// Visible child windows that draw content above the parent: every child
    /// that is not one of the app's panels (in practice Chromium pages).
    static func contentChildWindows(of window: NSWindow) -> [NSWindow] {
        (window.childWindows ?? []).filter { isContent($0) && $0.isVisible }
    }

    static func isContent(_ child: NSWindow) -> Bool { WindowOverlayHost.isPageWindow(child) }

    /// Moves the planes to where they draw above content, and restores the
    /// child window order when a page window was added above the overlay.
    func evaluate() {
        guard !isTornDown, !isEvaluating else { return }
        // Defer cross-window mutations raised inside a layout pass until its end (same display cycle).
        if phase.recordInLayout({ $0.evaluate = true }) { return }
        guard phase.beginEvaluating() else { return }
        defer { phase.endEvaluating() }
        let pageWindows = window.isVisible ? InTreePageWindowSightings.shownPageWindows(Self.contentChildWindows(of: window), over: window) : []
        // The placement follows the real windows in both modes: in-window while no page window is on screen, the panel
        // and the catchers while one is. With in-tree pages no page is a window, so this stays in-window; a page window
        // that still shows (a page the fork refused twice, `CEFInTreeHosting.fellBack`) is served as before and counted
        // (`InTreeRetiredGuards.dividerCatchers`, `retiredPageWindowSightings`).
        let wanted: Placement = pageWindows.isEmpty ? .inWindow : .overlayWindow
        pageWindowSightings.note(pageWindows)
        if wanted != placement {
            placement = wanted
            switch wanted {
            case .overlayWindow: showPanel()
            case .inWindow: hidePanel()
            }
            planes.forEach(place)
            placeCornerFlushRim()
            syncCatchers()
        }
        if placement == .overlayWindow { placeCornerFlushRim(); enforceOrder() }
        if catchers.pagesMoved, !planes.contains(where: { ($0.home as? LayoutRootView)?.isInLayoutMotion == true }) { syncCatchers() }
    }

    private func showPanel() {
        guard !isTornDown else { return }
        // A page window on screen: the host's overlays go back to its panel above it, also with in-tree pages on. Only
        // then: with the mode off the panel serves every page anyway, and the flag's own panel sync would run twice.
        if InTreePages.shared.isActive { host.servesPageWindows = true }
        host.setPlanesWantPanel(true)
    }

    private func hidePanel() {
        WindowOverlayHost.existingHost(for: window)?.servesPageWindows = false
        WindowOverlayHost.existingHost(for: window)?.setPlanesWantPanel(false)
    }

    /// Wanted child order, bottom to top: content windows, the host panel,
    /// app panels at its level (`WindowOverlayHost.reassertOrder`).
    private func enforceOrder() {
        WindowOverlayHost.existingHost(for: window)?.reassertOrder()
    }

    private func parentGeometryDidChange() { // perf-hot: 1ms cef-geometry (every window move or resize; posts to every changed page)
        guard !isTornDown else { return }
        if phase.recordInLayout({ $0.geometry = true }) { return }
        if placement == .overlayWindow, let panel = WindowOverlayHost.existingHost(for: window)?.panel,
           panel.parent === window, panel.frame != window.frame {
            panel.setFrame(window.frame, display: false)
        }
        for plane in planes { plane.syncFrame() }
        (window.contentView as? WindowRootView)?.cornerFlush.syncRimOverlayFrame()
        updateInteractiveRects(); syncCatchers(); requestPageUpdate()
        if !isTornDown { queuedPageUpdate.merge(.normal) }
    }

    /// Something other than the fork moved or resized a page window (an
    /// Accessibility client that addressed the page window directly): the
    /// page must stay on its pane, so its host re-places it. A frame the
    /// fork set itself matches a host and changes nothing.
    private func pageWindowDidChangeFrame(_ child: NSWindow) {
        guard Self.isContent(child), child.isVisible, let controller = window.windowController as? WindowController else { return }
        let hosts = ChildPageGeometry.sample(controller).hosts
        guard !hosts.contains(where: { ChildPageGeometry.distance($0.screenRect, child.frame) <= ChildPageGeometry.tolerance }) else { return }
        // The hosts did not move, so only a forced update re-places the page.
        requestPageUpdate(force: true)
    }

    /// Click-catching panels over divider hit areas while pages show.
    private func syncCatchers() { // perf-hot: 1ms cef-geometry (one window move per divider catcher panel)
        if catchers.onHover == nil {
            catchers.isDividerDragging = { [weak self] in
                self?.planes.contains { ($0.home as? LayoutRootView)?.isDividerDragging == true } ?? false
            }
            catchers.onHover = { [weak self] id, hovered in
                if id == Self.sidebarResizeAreaID {
                    (self?.window.contentView as? WindowRootView)?.sidebar.refreshResizeHover()
                    return
                }
                for plane in self?.planes ?? [] { (plane.home as? LayoutRootView)?.setDividerHovered(id, hovered) }
            }
        }
        // A modal or dimming overlay blocks the whole window: no divider takes the mouse under it.
        catchers.update(catcherAreas, active: placement == .overlayWindow && WindowOverlayHost.existingHost(for: window)?.blocksWholeWindow != true)
        // The panels pass hover through to the layout, and moving them under
        // a still pointer sends no event: the layout recomputes now (cx-ww20).
        for plane in planes {
            guard let root = plane.home as? LayoutRootView else { continue }
            root.hoverPassThroughWindows = { [weak catchers] in catchers?.windowNumbers ?? [] }
            root.refreshDividerHover()
        }
        (window.contentView as? WindowRootView)?.sidebar.refreshResizeHover { [weak catchers] in catchers?.windowNumbers ?? [] }
    }

    /// Every Chromium page of this window whose geometry, clip or occlusion
    /// changed since the fork last read it re-applies them (`CEFHostView`
    /// posts the fork's geometry notification; the others have nothing new).
    /// `force`: every page re-applies, changed or not (a page window moved by another app).
    private func requestPageUpdate(force: Bool = false, geometryOnly: Bool = false) {
        guard !isTornDown else { return }
        // Pages move their child windows on this: after the layout pass.
        if phase.recordInLayout({ $0.pageUpdate.merge(force ? .forced : .normal) }) { return }
        NotificationCenter.default.post(name: Notification.Name.browserChildWindowPagesNeedUpdate, object: window,
                                        userInfo: force ? [browserPagesForceUpdateKey: true] : geometryOnly ? [browserPagesGeometryOnlyKey: true] : nil)
    }

    // MARK: Diagnostics

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Layout passes of the root (window resize, sidebar, divider, column
    /// scroll) that ended with a focus ring off its pane, and the last such
    /// mismatch (`debug.layers`). The ring must move in the pass that places
    /// the panes, even while the plane lives in the overlay panel.
    private(set) var ringLayoutPasses = 0
    private(set) var ringLagPasses = 0
    private(set) var lastRingLag: String?

    private func recordRingLag(_ plane: OverlayPlane) {
        guard let root = plane.home as? LayoutRootView else { return }
        ringLayoutPasses += 1
        guard let lag = root.laggingRing else { return }
        ringLagPasses += 1
        lastRingLag = "\(lag.pane): ring \(lag.ringInWindow), content \(lag.contentInWindow), placement \(placement.rawValue)"
    }
    #endif

    /// Whether the overlay is above every visible content child window (or
    /// not needed because there is none).
    var isOverlayAboveContent: Bool {
        guard !Self.contentChildWindows(of: window).isEmpty else { return true }
        return placement == .overlayWindow && WindowOverlayHost.existingHost(for: window)?.isAbovePages == true
    }

    /// The window's agent cursor layer (`WindowOverlayHost.agentCursorLayer`): y-down, content-view coordinates.
    var agentCursorLayer: CALayer { host.agentCursorLayer }
    /// The window's clickable agent cursor tags (`WindowOverlayHost.agentCursorTags`, held weakly).
    func setAgentCursorTags(_ tags: AgentCursorWindowTags) {
        if host.agentCursorTags !== tags { host.agentCursorTags = tags }
    }
    /// The window's agent cursors changed: the overlay takes the mouse over their tags.
    func agentCursorTagsDidChange() { host.agentCursorTagsDidChange() }

    var overlayPanel: NSWindow? { WindowOverlayHost.existingHost(for: window).flatMap { $0.isPanelAttached ? $0.panel : nil } }
    var adoptedPlanes: [OverlayPlane] { planes }
}
