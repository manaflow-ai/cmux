import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextTabs
import CmuxNextWakeups
import Foundation
import enum CmuxNextLayout.NewChatPlacement

/// Split Right/Down from a browser tab, the New Tab page or an agent chat (cx-jfo7): the new pane
/// opens on the New Tab page instead of a terminal. One daemon commit makes the page in the new pane
/// (`conversation-tab-split-v1`: one gesture, one transaction, one tree delta); an older daemon opens
/// it hidden in the source pane and then moves it to a new split on `edge`, the way a new chat reaches
/// its dock (NewChatPlacement.dock).
extension NewTabPage {
    private static func currentTab(in pane: PaneController) -> (key: String, tab: TabModel?)? {
        guard let key = TabLifecycle.current(pane) ?? pane.currentTabKey ?? (pane.pane.tabs.indices.contains(pane.pane.defaultTabIndex) ? pane.pane.tabs[pane.pane.defaultTabIndex].id : pane.pane.tabs.first?.id) else { return nil }
        return (key, pane.pane.tabs.first { $0.id == key } ?? pane.selectedTab)
    }

    /// Whether a person's split or new column opens the New Tab page (browser, page, chat, Home; terminal stays terminal).
    static func opensPage(for pane: PaneController?, byPerson: Bool) -> Bool {
        guard byPerson, let pane, pane.services.settings?.snapshot.newTabTemplate != .terminal,
              let (key, tab) = currentTab(in: pane) else { return false }
        return tab.map { HomeService.isHomeTab(page: $0.page, app: $0.appTab?.app) } == true || NewTabKind.of(key, tab: tab, services: pane.services, machine: pane.daemon.machineID) != .terminal
    }
    static func splitsToPage(_ pane: PaneController?, direction: PaneDirection, byPerson: Bool) -> Bool { (direction == .right || direction == .down) && opensPage(for: pane, byPerson: byPerson) }

    /// What a person's Split Right or Split Down from `source`'s chat starts its New Tab page as
    /// (``AgentChatStartPick``): the agent and model its page last sent (`chat.startPick`), else the agent its
    /// daemon record names. A page on another machine starts its chat there, so it
    /// names no place. nil when `source` shows no chat (the page starts on the remembered last pick, as Cmd-N).
    static func startAs(from source: PaneController?) -> AgentChatStartPick? {
        guard let source, let (key, tab) = currentTab(in: source) else { return nil }
        let services = source.services
        let recorded = services.agentTabs.isAgentTab(key, machine: source.daemon.machineID)
        guard recorded || tab?.agentSession != nil, !(recorded && services.agentTabs.isNewTabPage(key, machine: source.daemon.machineID)) else { return nil }
        let resolvedKey = tab?.id ?? key
        var pick = AgentChatStartPicks.shared.pick(for: resolvedKey) ?? (resolvedKey != key ? AgentChatStartPicks.shared.pick(for: key) : nil)
        if pick == nil, let harness = tab?.agentSession?.harness, !harness.isEmpty { pick = AgentChatStartPick(harness: harness) }
        if !source.daemon.isLocal {
            pick?.place = nil
            pick?.peer = nil
            pick?.effort = nil
        }
        return pick
    }

    /// `focusesPage` false (a tab dropped on its own pane's edge, #22287): the page neither takes the
    /// keys nor focus; the dropped tab keeps them. `swapsBack`: once the page's pane is placed on `edge`,
    /// the two panes swap, so the page ends across from `edge` (as Split Left splits right, then swaps).
    /// Returns whether the page was started.
    /// `placed` (New ▸ New Tab Page at a column, row, workspace or window): the page opens hidden in
    /// `source` and `placed` gets its key to move it there, instead of a split on `edge`.
    @discardableResult
    static func split(_ source: PaneController, edge: PaneEdge, focusesPage: Bool = true, swapsBack: Bool = false,
                      insertion: DividerInsertion? = nil, placed: (@MainActor (String) -> Void)? = nil,
                      startAs: AgentChatStartPick? = nil) -> Bool {
        let start = ContinuousClock.now, services = source.services, machineID = source.daemon.machineID
        var page = Self.page(services, selected: source.selectedTab, window: source.view.window, pane: source, paletteActions: false)
        page.startAs = startAs; let cwd = page.cwd
        // Keys typed after the split wait for the new page's field, in order (cx-kql5h): the page
        // is made, moved to the new pane and shown before it can take them.
        let input = services.keyRouter.newTabInputCoordinator, keys = focusesPage ? input.beginIncoming(in: source.view.window) : nil
        page.inputToken = keys
        if let keys { input.attachIncoming(keys) }
        // The page moves to the new pane: its choices act in the pane that shows it now.
        // A split from a Cloud tab (a Cloud chat, or a machine terminal or machine browser of one): the page's Terminal
        // and Browser picks open on that machine, in the page's pane, as a New Tab page opened there does (cmux#57249).
        let cloud = CloudChatFocus.cloudChat(shownBy: source.selectedTab, services: services)
        var handler = Self.handler(services, cwd: cwd) { [weak services] key, request in
            guard let services, let pane = Self.hosting(key, services, onMachine: machineID) else { return }
            if let cloud, Self.opensOnCloud(request, chat: cloud, in: pane, services: services, close: closingPage(key, in: pane)) { return }
            Self.replace(key, with: request, cwd: request.cwd ?? cwd, in: pane)
        }
        handler.inputReady = { [weak input] key, token in input?.pageReady(token, key: key) }
        let split: SplitDirection? = placed != nil || !source.daemon.supports(DaemonCapability.conversationTabSplit.rawValue) ? nil
            : edge == .right ? .right : edge == .bottom ? .down : nil
        // Read the target before showing the split's ratio overrides. Its cached cover was rendered at this size.
        let targetSize = insertion.flatMap { NewTabSparePool.dividerContentSize(in: source, insertion: $0) } ?? split.flatMap { NewTabSparePool.splitContentSize(in: source, zone: $0 == .right ? .right : .bottom) }
        let still: AgentPaneSpareRefiller.Still = { [weak layout = source.workspace?.layoutView, weak mainWork = services.mainWork] work in if let layout, let mainWork { layout.whenStill("newTab.split.refill", on: FrameBatchQueue(owner: "NewTabSplitRefill", budgeted: .background, on: mainWork), work) } else { work() } }
        let idle = split != nil && source.daemon.isLocal ? services.agentTabs.idlePage() : nil; let taken = split != nil && source.daemon.isLocal && idle == nil ? BenchSpans.measure("newTab.take") { services.newTabSpares.take(for: source.view.window, size: targetSize, still: still) } : nil
        let layoutModel = source.workspace?.layoutModel, sizingPolicy = split != nil && insertion == nil ? LayoutSizingCoordinator.splitPolicy(daemon: source.daemon, layoutModel: layoutModel) : nil
        let sizing = sizingPolicy != nil ? [] : (split.flatMap { insertion?.sizing ?? layoutModel?.splitSizingChanges(splitting: source.layoutPaneID, axis: $0 == .right ? .horizontal : .vertical) } ?? [])
        let shownSizing = split == nil || sizing.isEmpty ? nil : layoutModel?.showSplitSizing(sizing)
        // A refused or cancelled page: the split's sizing goes, and the held keys go now, not at the hold's own limit.
        let release = { [weak input] in
            if let shownSizing { layoutModel?.cancelSplitSizing(shownSizing) }
            input?.endIncoming(keys, pageMade: false)
        }
        let started = services.agentTabs.openTab(in: source, newTab: (page, handler), spare: taken?.view, select: false, hidden: split == nil, split: split,
                                                 around: split == nil ? nil : insertion?.around, sizing: sizingPolicy, focuses: focusesPage) { [weak source] key in
            guard let source else { release(); return }
            if let placed {
                placed(key)
                input.flushAll()
                return
            }
            guard let split else { return Self.moveToSplit(key, from: source, edge: swapsBack ? edge.opposite : edge, keys: keys, focuses: focusesPage) }
            // Ensure the workspace's handle map has adopted the daemon's real pane handle before committing
            // split sizing, so `gestureSizeValues` never sees a stale stand-in handle (`PaneNotReady`).
            source.workspace?.applyLayoutIfChanged()
            if let shownSizing { layoutModel?.commitSplitSizing(shownSizing) }
            if swapsBack {
                source.daemon.send("swap-pane") { [handle = source.pane.handle, store = source.daemon.store] connection in
                    let target = try await store.daemonTarget(handle)
                    try await connection.swapPane(target, with: .direction(split == .right ? .right : .down))
                }
            }
            input.flushAll() // the page shows in its pane: a field that reported ready may take the keys now
        } failed: { release() }
        if !started { release() }
        // The split's provisional pane lays out in the key's turn; flush ready keys and record spare telemetry now.
        if started, split != nil { BenchSpans.measure("split.layout") { source.workspace?.applyCurrent() }; input.flushAll(); services.newTabSpares.record(.init(spare: taken != nil, idle: taken == nil && idle != nil && services.agentTabs.idlePage() !== idle, crossWindow: taken?.crossWindow == true, milliseconds: NewTabSparePool.milliseconds(since: start), refit: taken?.refit == true)) }
        if started { fillPaletteActions(services) }
        return started
    }

    /// The pane that shows page `key` now (it may have moved since it opened).
    static func hosting(_ key: String, _ services: AppServices, onMachine machineID: String) -> PaneController? {
        services.locateTab(key, onMachine: machineID).flatMap { services.paneController(for: $0.1) }
    }

    /// Moves the hidden page `key` to a new pane on `edge` of its pane once the store lists it,
    /// then shows it there and focuses it. A failed move shows it where it is.
    private static func moveToSplit(_ key: String, from source: PaneController, edge: PaneEdge, keys: String?, focuses: Bool) {
        let services = source.services, machineID = source.daemon.machineID, content = source.workspace, previous = content?.pendingCreate
        let work: ActionWork = Task { @MainActor [weak source] in
            _ = await previous?.value
            guard !Task.isCancelled, source != nil, await LayoutSizingCoordinator.waitUntil(timeout: .seconds(15), owner: "NewTabPage.moveToSplit", { source == nil || services.locateTab(key, onMachine: machineID) != nil }), // timeout: split relocation yields if the source tab never appears
                  source != nil, case let (tab, pane)? = services.locateTab(key, onMachine: machineID) else {
                services.keyRouter.newTabInputCoordinator.endIncoming(keys, pageMade: false); return nil
            }
            TabMoves.toNewSplit(tab, pane: pane, edge: edge, services: services, keepFocus: !focuses) { moved in
                let input = services.keyRouter.newTabInputCoordinator
                // A failed move leaves the page unselected in its pane: the held keys go on now.
                guard let source else { return input.endIncoming(keys, pageMade: false) }
                source.dockFinished(key)
                guard moved, let content = source.workspace else { return input.endIncoming(keys, pageMade: false) }
                if focuses { NewChatPlacement.focusWhenShown(key, in: content, leaving: source.layoutPaneID, services: services) }
                // The page shows in its new pane: a field that reported ready may take the keys now.
                input.flushAll()
            }
            return nil
        }; content?.pendingCreate = work; services.registry.track(work)
    }
}
