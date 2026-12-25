import AppKit
import CmuxNextActions
import CmuxNextAppCore
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextHomeEngine
import CmuxNextLayout
import CmuxNextPages
import CmuxNextWakeups
import CmuxNextWorkspaceRepair
import Observation

/// The content area of one window for one workspace: a `LayoutRootView`
/// whose leaves are `PaneController`s. Mirrors the daemon split tree and
/// columns into the layout model and turns layout intents into commands.
final class WorkspaceContentController: LayoutPaneContentProvider {
    let workspace: WorkspaceModel
    /// The machine daemon that owns `workspace`; every command goes there.
    let daemon: DaemonService
    let layoutModel = LayoutModel()
    // Built in init in this order (lazy because they hold self; no IUOs).
    // A Command scroll over a Chromium page asks the page first (layout.pagesHandleCommandScroll); hidden screens mount at idle.
    private(set) lazy var layoutView = LayoutRootView(model: layoutModel, contentProvider: self,
                                                      pageCommandScroll: services.cache.cef, hiddenScreens: FrameBatchQueue(owner: "HiddenScreens", budgeted: .background, on: services.mainWork))
    /// Layout plus the bottom screen bar; what the window shows.
    private(set) lazy var contentView = WorkspaceContentView(layoutView: layoutView, bar: screenBar.view)
    private(set) var emptyView: EmptyWorkspaceView?
    private lazy var dockEmptyView = DockEmptyView { [weak self] in self?.newFromEmptyState(terminal: $0) } // a dock's empty page
    /// The next stand-in pane's views (New Column, New Row, Cmd-D), made while this workspace shows and its layout is still, parked hidden in its layout.
    private(set) lazy var paneSpare = IdleSpare(owner: "PaneSpare", on: services.mainWork) { [weak self] in self.map { $0.layoutView.parkingSpare(PaneController.Spare(services: $0.services), view: \.view) } }
    private var paneSpareMotion: LayoutOverlaySyncObservation?
    private(set) lazy var screenBar = ScreenBarController(content: self)
    /// The workspace theme: only this content area, under the window's
    /// room theme.
    let themeScope = ThemeScope(level: .workspace)
    unowned let services: AppServices
    let state: WindowState  // strong: queued content work can run after WindowController.teardown let the state go (#34062)
    private(set) var handles = LayoutHandleMap()
    private(set) var panes: [LayoutPaneID: PaneController] = [:]
    /// Alone on its screen while its page has the whole screen (`LayoutMapping.Result.presenting`, view-only).
    var presentedPane: LayoutPaneID? { didSet { if presentedPane != oldValue { applyCurrent() } } }
    private var retiredPanes: [LayoutPaneID: PaneController] = [:] // closed, kept for their teardown (retainContentView)
    private var observation: Task<Void, Never>?
    private var connectionObservation: Task<Void, Never>?
    private var attentionObservation: Task<Void, Never>?
    private var settlingObservation: Task<Void, Never>?
    /// Republishes `canvasLayout` when this workspace's active screen goes into or out of a canvas.
    private var canvasObservation: Task<Void, Never>?
    /// True while `apply` mounts panes: it sends the topology once at its end,
    /// so a mount inside it does not rebuild the O(N) topology per pane (O(N^2)).
    private(set) var isApplying = false
    private var appliedTree = LayoutAppliedTree()
    /// The window's focus state machine (`WindowState.focus`,
    /// plans/cmux-next/focus.md). Every focus change in this content goes
    /// through it.
    let focus: FocusCoordinator
    var gestureTransactions = GestureTransactionNumbers()
    /// The last key-turn pane create (Cmd-D's split, New Column, New Row) still sending: the next one sends after
    /// it, so one pressed on its stand-in names the daemon's pane (`createInKeysTurn`, `PaneHandlers.split`).
    var pendingCreate: ActionWork?
    /// Kept mounted off screen by its window (a workspace it showed): its panes report hidden, so
    /// their surfaces pause and only the warm set's LRU may destroy one; it sends no focus events,
    /// because the window's focus follows the shown workspace.
    private(set) var isParked = false
    /// Its window showed this workspace as a guest when it was built: another window owns it, so its terminals are
    /// views of this window's own (`PaneController+SharedSpace`). The window builds it again when that changes.
    let isGuestView: Bool
    #if DEBUG
    /// This controller's share of `DebugLayoutCounters.workspaceApplies` and `.topologySends`: the
    /// process-wide counters also count every other workspace (tests run side by side).
    var debugApplies: UInt64 = 0
    var debugTopologySends: UInt64 = 0
    #endif
    /// When its window parked it (`WindowController.mountedContents` order).
    private(set) var parkedSerial: UInt64 = 0
    /// Parked and not on screen beside the shown workspace: it draws nothing, so its panes do no
    /// work for it (PL-script A2). They record what changed and show it once when it draws again
    /// (`PaneController.suspend` / `resume`). A companion on screen beside the shown workspace
    /// (`sidebar.multiView`) is parked but draws, so its panes keep working.
    private(set) var drawsNothing = false
    /// Parked and on no screen (not a `sidebar.multiView` companion beside the shown workspace).
    /// Its tree changes then update the model only: no layout, no view sync, no topology
    /// (CLAUDE.md "Go past Chrome where cmux is scripted").
    private(set) var isOffScreen = false
    /// The latest mapping that came while off screen: applied once, at rest, when it shows.
    private var deferredApply: LayoutMapping.Result?

    /// Parks this content before its window shows another workspace. Its attention rings draw
    /// nothing while parked, so it stops following them (a global change wakes no parked workspace),
    /// and its layout changes wait until it shows (``apply(_:force:_:_:)``).
    func park(serial: UInt64) {
        parkedSerial = serial
        isParked = true
        isOffScreen = true
        attentionObservation?.cancel(); layoutView.dropAttentionHold() // parked before it showed: its pending release does nothing
        setDrawsNothing(true)
        paneSpare.isWanted = false // a spare made stays hidden in this hidden workspace: a switch moves no view out of the window
    }

    /// Shows this parked content again, in this frame: the tree changes it skipped while off screen
    /// apply now in one step to their final state (its layout view is not live yet, so nothing
    /// animates a change nobody saw); then each pane maps its strip once and shows its selection
    /// (`PaneController.resume`), and the attention rings are read now and followed again.
    func unpark() {
        isParked = false
        layoutView.holdAttention(); AfterFrameCommit().run { [weak self] in self?.refillPaneSpare() } // its rings draw (and a read one blinks) once the window shows it (cmux#46908, cmux#59901)
        comeOnScreen()
        setDrawsNothing(false)
        observeAttention()
    }

    /// Parked but on screen beside the shown workspace (`sidebar.multiView`): it lays out what changed
    /// while it was off screen, its panes work again, and its attention rings draw, so it follows them.
    func followAttention() {
        comeOnScreen()
        setDrawsNothing(false)
        observeAttention()
    }

    private func comeOnScreen() {
        guard isOffScreen else { return }
        isOffScreen = false
        if let pending = deferredApply {
            deferredApply = nil
            apply(pending, force: true)
        }
    }

    /// Suspends or resumes every pane's strip and content work (`drawsNothing`).
    private func setDrawsNothing(_ value: Bool) {
        guard drawsNothing != value else { return }
        drawsNothing = value
        for controller in panes.values {
            if value { controller.suspend() } else { controller.resume() }
        }
    }

    /// Installed: one topology (the coordinator restores its pane), whose ring draws in this frame.
    func didShow() {
        sendTopology()
        layoutView.syncWithModel()
        repairIfEmpty() // a new empty workspace opens its composer once a window shows it
    }

    /// `parked`: mounted beside the shown workspace (`sidebar.multiView`), so its first apply sends the window no topology.
    init(workspace: WorkspaceModel, daemon: DaemonService, services: AppServices, state: WindowState, parked: Bool = false, parentThemeScope: ThemeScope? = nil) {
        self.workspace = workspace
        isParked = parked
        isGuestView = services.windows.registry.value.isGuest(workspace.id, in: state.id)
        self.daemon = daemon
        self.services = services
        self.state = state
        focus = state.focus
        layoutModel.intentHandler = { [weak self] intent in self?.handle(intent) }
        layoutModel.sendsNow = { [weak self] intent in self?.handles.sendsNow(intent) ?? false }
        _ = layoutView  // built here, then the bar and the content view, as before
        // A scroll the layout took is timed as the layout's (`key.scroll_frame target=layout`).
        layoutView.onScrollTaken = { [inputDispatch = services.inputDispatch] in inputDispatch.noteLayoutTookScroll() }
        // A link dragged in from another app or a page: the drop zones a dragged tab has (LinkDropPlan).
        layoutView.linkDropHandler = { [weak self] url, target, perform in
            guard let self, let item = LinkDragItem(url, browserEnabled: LinkRouter.shared.routing().browserEnabled),
                  let plan = LinkDropPlan(target, takesTabs: { self.panes[$0]?.stripModel.showsNewTabButton == true }) else { return false }
            return !perform || self.services.linkOpener.drop(item, plan: plan, in: self)
        }
        _ = screenBar
        _ = contentView
        let fallbackCreate = emptyWorkspaceRepair.create
        emptyWorkspaceRepair.createFirst = { [weak services, weak daemon] key in
            guard let services, let daemon, let workspace = daemon.store.workspace(key: key) else { throw DaemonError.notConnected }
            // Another machine's empty workspace gets a terminal: its chats start only when asked (cx-k21v).
            guard services.agentTabs.opensFirstPage(on: daemon) else { return try await fallbackCreate(key) }
            return try await services.agentTabs.openFirstPage(in: workspace, on: daemon, services: services)
        }
        themeScope.root(contentView); if let parentThemeScope { themeScope.setParent(parentThemeScope) }; services.themes.contentDidShow(self)
        contentView.backgroundMenu = { [weak services, weak self] in
            self.flatMap { services?.registry.makeContextMenu(for: .windowBackground, target: ActionTargetRef(kind: .workspace, id: $0.workspace.id)).themeRows(in: $0.themeScope.fullStrength) }
        }
        layoutView.dividerMenu = { [weak services, weak self] split in // the catalog's divider rows (DividerActions), on the split
            self.flatMap { services?.registry.makeContextMenu(for: .divider, target: ActionTargetRef(kind: .workspace, id: $0.workspace.id), arguments: ["split": .string(split.rawValue)], machineID: $0.daemon.machineID).themeRows(in: $0.themeScope.fullStrength) }
        }
        layoutView.frameTiming = services.frameTiming
        contentView.showsBar = screenBar.isVisible
        screenBar.onVisibilityChange = { [weak self] visible in self?.contentView.showsBar = visible }
        // Observation applies the first snapshot synchronously, including the empty-state view.
        observe()
        for pane in panes.values {
            if case .agent(let view)? = pane.currentContent, view.model.newTab != nil, view.pageDrawsOverCovers { view.placeMovedChromiumPage(requiringFrame: true) }
        }
        // A Home with no pane yet stays clear until its page is in its dock (HomeDock.revealWhenDocked), never in pieces.
        if workspace.kind == "home", layoutModel.screens.allSatisfy({ $0.panes.isEmpty }) { services.launchReveal.hold(contentView, until: .home) }
    }

    func teardown() {
        if contentView.deferredPastPaintHold({ [self] in teardown() }) { return } // a closed workspace the window still shows: it goes with the swap
        observation?.cancel()
        connectionObservation?.cancel()
        attentionObservation?.cancel()
        settlingObservation?.cancel()
        canvasObservation?.cancel()
        screenBar.teardown()
        (paneSpare.isWanted, paneSpareMotion) = (false, nil)
        for controller in Array(panes.values) + retiredPanes.values { controller.teardown() }
        (panes, retiredPanes) = ([:], [:])
        // A Home closed before its page came stops counting toward `.home`'s wait.
        services.launchReveal.release(contentView)
        contentView.removeFromSuperview()
    }

    private func observe() {
        let workspace = workspace
        // One mapping now (the first frame), tracked; the stream brings the later ones. A trigger:
        // `applyCurrent` applies outside the stream too; `apply` compares with what it applied.
        let (first, later) = ObservationStream.current({ ObservationTrigger(LayoutMapping.shared.map(workspace)) })
        observation = Task { [weak self] in
            for await result in later { self?.apply(result.value) }
        }
        apply(first.value)
        // An empty workspace loaded while disconnected, or drawn from the
        // launch snapshot, is repaired once the daemon is back and its tree
        // is live, even if the tree itself does not change.
        let store = daemon.store
        connectionObservation = Task { [weak self] in
            for await _ in ObservationStream({ (String(describing: store.connectionState), store.isLoaded) }) {
                self?.repairIfEmpty()
            }
        }
        // A first terminal or a close that starts or ends while the
        // workspace is empty decides whether it shows its title; a first
        // terminal that failed adds why (cx-tzlqb).
        let repair = emptyWorkspaceRepair
        settlingObservation = Task { [weak self] in
            for await _ in ObservationStream({ workspace.key.map { "\($0.rawValue):\(repair.isSettling($0)):\(repair.failure($0) ?? "")" } ?? "" }) {
                self?.updateEmptyState()
            }
        }
        observeAttention()
        let layoutModel = layoutModel
        canvasObservation = Task { [weak self] in
            for await _ in ObservationStream({ layoutModel.isCanvasActive }) { self?.services.canvasContextDidChange() }
        }
    }

    /// Panes whose shown tab reads unread (a notification or Mark as Unread) draw the attention
    /// ring; this window's tab selection decides which tab a pane shows.
    private func observeAttention() {
        layoutModel.readsAttentionOnEntry = { [weak self] pane, click in self.map { $0.services.notifications.readOnEntry(pane, click: click, in: $0) } ?? false }
        layoutModel.setAttention(currentAttention(), readByEntry: [])
        attentionObservation?.cancel(); attentionObservation = Task { [weak self] in
            for await marks in ObservationStream({ [weak self] in self?.currentAttention() ?? [:] }) { guard let self else { return }; self.applyAttention(marks) }
        }
    }
    /// A tab click's mouse-up: the rings catch up with its press's selection now, not on the observation's next turn, so going in blinks one out (cmux#46908).
    func refreshAttention() { if attentionObservation?.isCancelled == false { applyAttention(currentAttention()) } }
    private func currentAttention() -> [LayoutPaneID: AttentionMark] { // a pane shows the tab this window's strip selects
        services.notifications.attentionMarks(for: workspace) { [weak self] pane in self?.panes[LayoutPaneID(pane.id)]?.stripModel.selectedID?.rawValue }
    }
    private func applyAttention(_ marks: [LayoutPaneID: AttentionMark]) {
        guard layoutModel.attentionMarks != marks else { return } // a ring read by going into its pane blinks out (classic's dismiss flash); one cleared any other way fades
        layoutModel.setAttention(marks, readByEntry: services.notifications.takeEntryReads(removed: Set(layoutModel.attention.keys).subtracting(marks.keys), in: workspace))
    }

    /// Re-applies the current store state (after a command response that
    /// may trail its own delta).
    func applyCurrent(_ file: StaticString = #fileID, _ line: UInt = #line) {
        apply(LayoutMapping.shared.map(workspace), force: true, file, line) // after a command response that may trail its own delta
    }

    /// Applies the store's layout when it changed since the last apply (a pane's strip observation calls it first).
    func applyLayoutIfChanged() { apply(LayoutMapping.shared.map(workspace)) }

    private func apply(_ result: LayoutMapping.Result, force: Bool = false, _ file: StaticString = #fileID, _ line: UInt = #line) {
        let result = presentedPane.map { result.presenting($0) } ?? result
        // Commands translate through the current handles even when the tree is unchanged (the
        // daemon's echo of an optimistic split renumbers only the new pane): no apply then.
        let topologyMoved = adoptHandles(result.handles)
        // Off screen: the handles stay current (commands translate through them) and an empty
        // workspace is still repaired; the layout waits for the frame that shows it.
        if isOffScreen {
            deferredApply = result
            repairIfEmpty()
            return
        }
        guard appliedTree.update(result, edgeDocks: daemon.supports(DaemonCapability.edgeDocks.rawValue), rows: daemon.supports(DaemonCapability.rows.rawValue)) || force else {
            if topologyMoved {
                // The one topology of this change (adoptions inside sent none); the focus it lands
                // rings in this frame.
                syncStaleStrips()
                sendTopology()
                layoutView.syncWithModel()
            }
            return
        }
        DebugLayoutCounters.workspaceApplies &+= 1 // counted in every build (one add): `perf.layout_counters` reads it in Release
        #if DEBUG
        debugApplies &+= 1
        DebugLayoutCounters.note(force ? "apply(force)" : "apply", file, line)
        #endif
        let wasApplying = isApplying
        isApplying = true
        defer { isApplying = wasApplying }
        LayoutSizingCoordinator.syncCapabilities(on: layoutModel, daemon: daemon, edgeDocks: appliedTree.edgeDocks, rows: appliedTree.rows)
        layoutModel.apply(screens: result.screens)
        #if DEBUG
        DebugLayoutCounters.notePanes(layoutModel.screens.reduce(0) { $0 + $1.panes.count }, of: self)
        #endif
        updateEmptyState(); repairIfEmpty(); syncStaleStrips()
        // Coalesce layout sync + topology focus so optimistic creates commit once with the new focus landed.
        let hasUnindexed = layoutModel.screens.flatMap(\.panes).contains {
            panes[$0] == nil && handles.panes[$0].map { daemon.store.pane($0) == nil && workspace.pane($0) != nil } == true
        }
        if hasUnindexed {
            layoutView.syncWithModel()
            isApplying = wasApplying; sendTopology(); isApplying = true
            layoutView.syncWithModel()
        } else {
            isApplying = wasApplying; sendTopology(); isApplying = true
            let focused = layoutModel.focusedPane, wasMounted = focused.map { panes[$0] != nil } ?? true
            layoutView.syncWithModel()
            if !isParked, let focused, !wasMounted, panes[focused] != nil {
                isApplying = wasApplying; focus.send(.contentPresented(pane: focused.rawValue)); services.keyRouter.newTabInputCoordinator.flush(in: contentView.window); isApplying = true
            }
        }
        if HomeDock.revealWhenDocked(workspace, reveal: services.launchReveal) { DebugTimings.markLaunch("home.saved_page_shown") }
    }

    /// Adopts `next`'s handles, updating existing controllers in place; returns whether focus topology may have changed.
    private func adoptHandles(_ next: LayoutHandleMap) -> Bool {
        let wasApplying = isApplying
        isApplying = true
        defer { isApplying = wasApplying }
        var moved = false
        if handles != next {
            moved = next.panes.contains { id, handle in panes[id] == nil && handles.panes[id] != handle }
            handles = next
        }
        for (id, controller) in panes {
            guard let handle = handles.panes[id], let model = daemon.store.pane(handle), model !== controller.pane else { continue }
            controller.adopt(model)
            moved = true
        }
        return moved
    }

    /// Shows the blank empty page only when no pane exists and empty-workspace repair is not settling.
    private func updateEmptyState() {
        let isEmpty = layoutModel.screens.allSatisfy { $0.panes.isEmpty }
        let shows = isEmpty && !(workspace.key.map { emptyWorkspaceRepair.isSettling($0) } ?? false)
        if shows, let window = services.windows.controller(for: state.id), window.holdsDock(workspace.id) {
            dockEmptyView.hideShortcut = services.registry.effectiveShortcut(for: "window.toggleDockRight")?.displayString
            let edge = window.dockState.pending[workspace.id]?.edge ?? state.docks.edge(of: workspace.id)
            dockEmptyView.configureChief(title: edge == .right && daemon.isLocal ? HomeStrings.chiefName : nil,
                conversation: { [weak services] in services.flatMap { TopHomePageView.chief($0.home) } },
                open: { [weak self] in self?.newFromEmptyState(conversation: $0) })
            return contentView.showEmpty(dockEmptyView)
        }
        if shows, emptyView == nil { emptyView = EmptyWorkspaceView(onNew: { [weak self] in self?.newFromEmptyState() }) } // made the first time it shows
        emptyView?.failure = workspace.key.flatMap { emptyWorkspaceRepair.failure($0) }
        contentView.showEmpty(shows ? emptyView : nil)
    }

    private func newFromEmptyState(terminal: Bool = false, conversation: String? = nil) {
        guard let key = workspace.key else { services.windows.newWorkspace(in: state); return }
        emptyWorkspaceRepair.createFirstTab(key, terminal: terminal, conversation: conversation, created: firstTabCreated)
    }

    private var firstTabCreated: @MainActor (SurfaceID) -> Void {
        { [weak self] surface in self?.expectFocus(on: surface); self?.applyCurrent() }
    }

    /// A lost terminal gets one replacement, focused when it lands. A new empty workspace a window shows opens the New
    /// Tab composer on this Mac, what Return opens there; another machine's keeps the blank page (cx-k21v).
    private func repairIfEmpty() {
        emptyWorkspaceRepair.check(workspace, opensFirstTab: contentView.window != nil && !contentView.isHiddenOrHasHiddenAncestor && services.agentTabs.opensFirstPage(on: daemon), created: firstTabCreated)
    }

    /// The local daemon's repair, or the owning Cloud machine's.
    private var emptyWorkspaceRepair: EmptyWorkspaceRepair {
        services.machines.emptyWorkspaceRepair(daemon.machineID, local: services.emptyWorkspaces)
    }

    // MARK: Focus

    /// The coordinator's focused pane, else the first pane in layout order
    /// (deterministic; never dictionary order).
    var focusedPane: PaneController? {
        if let id = focus.state.pane, let controller = panes[LayoutPaneID(id)] { return controller }
        return layoutModel.screens.flatMap(\.panes).lazy.compactMap { self.panes[$0] }.first
    }

    /// The controller of the pane with daemon id `key`.
    func paneController(key: String) -> PaneController? { panes[LayoutPaneID(key)] }

    func pane(for handle: DaemonPaneID) -> PaneController? {
        handles.paneIDs[handle].flatMap { panes[$0] }
    }

    // MARK: LayoutPaneContentProvider

    func makeContentView(for pane: LayoutPaneID) -> NSView {
        guard let handle = handles.panes[pane], let model = daemon.store.pane(handle) ?? workspace.pane(handle) else { return NSView() } // its own model: a reserved one is in no index
        let spare = ProvisionalPane.isStandIn(handle) ? paneSpare.take() : nil // a stand-in pane (a key's create) adopts the views made ahead
        let controller = PaneController(pane: model, daemon: daemon, layoutPaneID: pane, services: services, state: state, workspace: self, spare: spare)
        AfterFrameCommit().run { [weak self] in self?.refillPaneSpare() } // after the key's frame; a motion that started refills when it lands
        controller.view.toolbar = PaneToolbar(pane: controller, view: spare?.toolbarView) // the tab bar's pinned buttons and Exit Zoom
        controller.view.swapDrag = PaneSwapDrag(pane: controller)
        panes[pane] = controller
        services.themes.applyPaneBackground(controller, waitsForTerminal: controller.showsLiveTerminal && !controller.view.hostsContent) // its own background and tint, and the ground of a terminal not made yet (m81), before the first frame at any presence: a key's new pane is committed before the layout reports it, and with this ground it rides its arrival (`paneRidesCommitMotion`)
        services.paneMounts.changed()
        sendTopology()
        // Settings… asked before any window had a pane waits for the first one (R82). It opens
        // its tab after this layout pass, never inside it.
        if panes.count == 1, services.settingsWindow.isWaiting { Task { [settings = services.settingsWindow] in settings.windowDidShowContent() } }
        // So does the App Store (S22: never a window of its own).
        if panes.count == 1, services.apps.isStoreWaiting { Task { [apps = services.apps] in apps.windowDidShowContent() } }
        // So does a link from another app that waited for a workspace made to hold it (#27897):
        // the workspace shows before its first pane mounts. And a Dock menu row picked with no window open.
        if panes.count == 1, !services.externalOpen.pending.isEmpty { Task { [open = services.externalOpen] in open.flush() } }
        if panes.count == 1, services.dockMenu.isWaiting { Task { [dockMenu = services.dockMenu] in dockMenu.windowDidShowContent() } }
        return controller.view
    }

    /// Makes the next pane spare when this workspace shows and its layout is still: a layout motion's start stops a make
    /// already queued (none runs in a spring frame), its landing asks again.
    func refillPaneSpare() {
        guard contentView.window != nil else { return paneSpare.isWanted = false } // torn down, or not shown yet
        if paneSpareMotion == nil { paneSpareMotion = layoutView.observeLayoutMotion { [weak self] moving in
            if moving { self?.paneSpare.isWanted = false } else { AfterFrameCommit().run { [weak self] in self?.refillPaneSpare() } } } }
        paneSpare.isWanted = !isParked && !layoutView.isInLayoutMotion // shown and still
        paneSpare.fill()
    }

    func holdsContentInMotion(for pane: LayoutPaneID) -> Bool {
        guard let content = panes[pane]?.currentContent else { return false }
        if case .agent = content { return true }
        return false
    }

    /// The frame-timing log's `surface` and blank signal (`TransitionFrameLog`): the shown content's kind and whether it presented.
    func transitionSurface(for pane: LayoutPaneID) -> (kind: String, presented: Bool)? {
        guard let content = panes[pane]?.currentContent else { return nil }
        if case .terminal(let entry) = content { return ("terminal", entry.session.showsContent) }
        return (PaneController.kind(of: content), PaneController.pageVisibility(of: content)?.isVisible ?? true)
    }

    func releaseContentView(_ view: NSView, for pane: LayoutPaneID) {
        (panes.removeValue(forKey: pane) ?? retiredPanes.removeValue(forKey: pane))?.teardown()
        services.paneMounts.changed()
    }

    /// A close took `pane` out of the layout; its host goes after the frame that shows the close. It leaves `panes` (what the
    /// window shows) in this update, so no key, focus or lookup finds a closed pane; only its teardown waits. Taken back, it shows again.
    func retainContentView(_ view: NSView, for pane: LayoutPaneID, retired: Bool) {
        if retired { retiredPanes[pane] = panes.removeValue(forKey: pane) } else if let back = retiredPanes.removeValue(forKey: pane) { panes[pane] = back; sendTopology() }
        services.paneMounts.changed()
    }

    func panePresenceDidChange(_ pane: LayoutPaneID, presence: PanePresence) {
        let surfacePresence: SurfacePresence = switch presence {
        case .visible: .visible
        case .keepAlive: .keepAlive
        case .hidden: .hidden
        }
        panes[pane]?.setPresence(surfacePresence)
    }
}
