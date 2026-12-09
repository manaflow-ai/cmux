import CmuxNextAgentLanes
import Foundation
import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextTerminal
import Observation
import CmuxNextFocus
import CmuxNextHibernation
import CmuxNextWakeups

/// Mirrors one daemon pane into a tab strip and shows the selected tab's
/// content. Tab selection is client-local (`WindowState.selection`); every
/// other change is a daemon command (PaneController+Intents).
final class PaneController: SurfacePresenter, PresentablePane {
    let paneKey: String
    let layoutPaneID: LayoutPaneID
    var pane: PaneModel // set only by adopt(_:): a resync's new record of the same pane
    /// The machine daemon that owns `pane`.
    let daemon: DaemonService
    let stripModel: TabStripModel
    let view: PaneContentView
    unowned let services: AppServices
    /// Weak: daemon round trips (`Task`s in the intents) can outlive the
    /// window, and a closed window frees its state.
    weak var state: WindowState?
    weak var workspace: WorkspaceContentController?

    private(set) var currentTabKey: String?
    /// How near the layout reports this pane to the viewport.
    private(set) var presence: SurfacePresence = .hidden
    var isVisible: Bool { presence == .visible }
    var pendingDock = PendingDockChats() // chats bound for a new chat dock, never in this strip (NewChatPlacement)
    /// A tab this app just created or reopened here, selected once the daemon reports it (`selectWhenReported*`).
    var pendingSelect = PendingTabSelect()
    let placements = WorkLine<ActionWorkFailure?>() // this pane's new tabs' moves into their slots, in press order: each reads its slot after the last (NewTabSlot)
    private var observation: Task<Void, Never>?
    lazy var hoverLoad = HoverWakeGate(owner: "PaneHoverLoad") { [weak self] in if case let .tab(key) = $0 { self?.loadOnHover(key) } } // a rest on a strip tab (PaneController+Neighbors)
    /// One observation per daemon tab's strip item and focus kind (`focusPane` reads it; I1, I2).
    private lazy var tabItems = ObservedItems<TabModel, (StripTabItem, FocusTopology.Kind)>(
        item: { [weak self] tab in self.map { ($0.tabItem(tab), FocusTopology.Kind.of(tab)) } },
        same: { $0.0 == $1.0 && $0.1 == $1.1 }, changed: { [weak self] in self?.tabItemChanged() })
    /// The strip's selected tab as last set, unobserved: a tab switch does not re-run `snapshot()` (I2).
    private(set) var stripSelection: String?
    private var sentFocusPane: FocusTopology.Pane? // this pane's topology part as last sent (I4)
    private var presentedReport = PresentedContentReport() // what this pane last reported as presented to focus
    private(set) var appliedRecordTabs: [String] = [] // the record's tab ids at the last apply: a record that differs is a stale strip (`stripIsStale`); only a tab of that record can leave by a move (a mirror's close is a close)
    private var remapsViewedTab = false // a newly selected tab lost its attention dot: map the strip once, after the apply
    /// Its workspace draws nothing (`WorkspaceContentController.drawsNothing`): no strip observation runs and
    /// no content is shown; `resume` maps the strip once and shows the selection then (PL-script A2).
    private(set) var isSuspended = false
    /// The window gives this pane's fullscreen page the whole screen (`WindowController+FullScreen`):
    /// the strip hides with the rest of the window's chrome, and the panes beside it hide.
    var presentsPage = false {
        didSet {
            guard presentsPage != oldValue else { return }
            view.hidesStrip = snapshotHidesStrip || presentsPage
            if presentsPage { workspace?.presentedPane = layoutPaneID; syncStripFromStore() } else if workspace?.presentedPane == layoutPaneID { workspace?.presentedPane = nil }
        }
    }
    private var snapshotHidesStrip = false // the last snapshot's own choice, kept under `presentsPage`
    /// This window's own view of the shown terminal, in a workspace another window owns (`PaneController+SharedSpace`).
    var guestTerminal: (key: String, entry: TerminalEntry)?
    /// The notice shown for a tab whose one view another window draws, and the tab Show Here takes now.
    var elsewhereNotice: (key: String, view: TabShownElsewhereView)?
    var takesHere: String?
    let closedKeeps = ClosedTabKeeps(journal: { InputJournal.shared.append(window: nil, .content(tab: $0, event: $1)) }); var leftEmptyByMove = false // closedKeeps: the closed tabs this pane still shows (`keepsClosed`); leftEmptyByMove: another pane took the shown tab's view (`surfaceWasDisplaced`): the next first visit shows now (`presentSelection`)
    private var windowController: WindowController? { view.window?.delegate as? WindowController }
    #if DEBUG
    private(set) var debugSnapshotRuns = 0 // this pane's strip maps (`structure()`), read by tests
    #endif

    /// The strip. `structure()` reads no tab field (a confirm that draws the same applies nothing); `compose` adds `tabItems`.
    struct Snapshot {
        var tabs: [TabModel] // the daemon tabs shown, in order
        var items: [StripTabItem]
        var groups: [TabGroupItem]
        var defaultIndex: Int
        var generation: String?
        var hidesStrip = false // PaneTabBarChoices: only the person's Hide Tab Bar
        var fullWidthTab = false // PaneFullWidthTabs: the strip shows only the selected tab
        var zoomed = false // the store's zoom of the pane (Toggle Pane Zoom); the zoom marks follow the layout (TabStripModel.zoomsSelected)
        var verticalTabs: PaneVerticalTabs? // WorkspaceVerticalTabs: a list instead of the strip; nil shows the strip
        /// `pinned-dock-v1`: the pane is in a pinned column (the Home dock): its first tab
        /// shows no close button.
        var keepsFirstTab = false
        /// False in a pinned column that takes no other tab: no new-tab button.
        var takesNewTabs = true
    }

    /// A pane's strip model and views made ahead and parked hidden in the layout (``IdleSpare``: init and window walk were 5.5 ms of a New Column's key turn).
    struct Spare {
        let stripModel = TabStripModel()
        let view: PaneContentView
        let toolbarView = PaneToolbarView() // its toolbar's buttons: 15 of 102 samples of Cmd-,'s key turn (2026-11-17)
        init(services: AppServices) {
            view = PaneContentView(stripModel: stripModel)
            (view.stripView.previewProvider, view.stripView.resourceSource, view.wallpaperBadge) = (services.previews, services.resources, services.wallpaperBadge)
            (view.stripView.opensNewTabMenuOnPress, view.stripView.showsNewTabMenuButton) = (false, true) // the + stays a plain default-tab action (hold/right-click: the type menu); its chevron opens that menu
        }
    }

    /// `workspace` is set before the first apply, so the first frame is the settled one. `spare`: views made ahead, else made now.
    init(pane: PaneModel, daemon: DaemonService, layoutPaneID: LayoutPaneID, services: AppServices, state: WindowState,
         workspace: WorkspaceContentController? = nil, spare: Spare? = nil) {
        self.pane = pane
        self.workspace = workspace
        self.daemon = daemon
        paneKey = pane.id
        self.layoutPaneID = layoutPaneID
        self.services = services
        self.state = state
        isSuspended = workspace?.drawsNothing == true // a pane made in a parked workspace starts suspended
        let views = spare ?? Spare(services: services)
        (stripModel, view) = (views.stripModel, views.view)
        stripModel.intentHandler = { [weak self] intent in self?.handle(intent) }
        stripModel.closeSuccessor = { [weak state] in state?.selection.closeRule.successor(of: $0, old: $1, surviving: $2, shown: $3, groups: $4) } // the window's one close rule
        view.stripView.contextMenuProvider = { [weak self] target in self?.contextMenu(for: target) }
        view.stripView.hoverCards = services.hoverCards; view.browserPageStays = { [weak self] chrome in self.map { pane in pane.services.cache.owedHides.owes { key in pane.services.cache.browsers[key].map { chrome.shows($0.state) } == true } } ?? false } // the browser's view a switch or a close leaves: kept until the next tab paints only while its own page's hide is owed (`showSelected`)
        view.stripView.onHoverTab = { [weak self] id in self?.noteHover(id) }

        view.keepsClosedPage = { [weak services] in services?.newTabSpares.keepInWindow($0, leaving: $1) ?? false }; view.rowField.makeOwnRow = { [weak self] in self.map(NewTabPage.makeOwnOmnibarRow(in:)) }; view.rowField.onHideOwnRow = { [weak self] row in if let self { NewTabPage.hideOwnOmnibarRow(row, in: self) } } // the pane's own address field row, for a tab with none (`OmnibarPlacement.compact`)
        view.onResize = { [weak services, weak paneView = view] in
            services?.surfaceInvariant.noteChange()
            services?.newTabSpares.paneLayoutDidChange(in: paneView?.window) // the parked New Tab spare draws the context Cmd-T gives
        }
        #if DEBUG
        DebugLayoutCounters.note("pane mount", #fileID, #line)
        #endif
        // Cmd-N's stand-in this pane takes over (another layout id): what it waited to select, or selected, selects here now.
        if !ProvisionalPane.isStandIn(pane.handle), let standIn = workspace?.panes.values.first(where: { daemon.store.daemonPane(takingOver: $0.pane.handle) == pane.handle }) {
            pendingSelect.takeOver(standIn.pendingSelect, selected: standIn.stripModel.selectedID?.rawValue) { daemon.store.creations.replacement(ofStandIn: $0, in: pane)?.id }
        }
        observe()
    }

    func teardown() {
        observation?.cancel()
        hoverLoad.cancel()
        tabItems.cancelAll()
        services.presentation.cancel(self); view.paintHold.cancel()
        launchFrames.withdrawAhead(in: view.contentHost)
        // No-op for a tab that moved to another pane: its new pane owns it.
        services.cache.removePresenter(self)
        if guestTerminal != nil { view.detachContent(parks: false); dropGuestTerminal() }
        if !isSuspended { isSuspended = true; stoppedDrawing(currentTabKey) } // it draws no more
        services.cache.hibernation?.paneDidGo(ObjectIdentifier(self))
        // Page tabs of panes the live tree no longer lists close now
        // rather than at the store's next observation; a workspace switch or
        // a layout move keeps the pane listed, so its tabs stay.
        services.closeGoneLocalTabs(in: daemon.store)
        currentTabKey = nil
        DebugTabSwitch.forget(self)
        view.dropParked(keepsClosed: true)
        view.detachContent(keepsClosed: true)
        view.browserChrome.drop(); view.rowField.withdraw(); (view.rowField.ownRow as? NewTabOmnibarRow)?.resetOmnibarState(); view.ownOmnibars.reset()
        services.surfaceInvariant.noteChange()
    }

    // MARK: Sync

    func observe() {
        // One snapshot now (the first frame), tracked; the stream brings the later ones. A trigger:
        // `apply` is also called outside the stream (`syncStripFromStore`) and compares with what it applied.
        tabItems.cancelAll() // a new record's tabs are new objects
        guard !isSuspended else { // `resume` starts it: the strip is mapped once, when the workspace draws again
            observation?.cancel(); observation = nil
            return
        }
        let (first, later) = ObservationStream.current({ [weak self] in ObservationTrigger(self?.structure()) })
        observation?.cancel(); observation = Task { [weak self] in
            for await structure in later {
                guard let self, let structure = structure.value else { return }
                self.workspace?.applyLayoutIfChanged() // the layout first (no-op when unchanged): a moved tab leaves here as it shows there
                guard !Task.isCancelled else { return } // that apply removed this pane (teardown cancels this task)
                self.apply(self.compose(structure))
            }
        }
        if let first = first.value { apply(compose(first)) }
    }

    /// The strip now, every tab's item mapped again (for a caller whose change no observation sees).
    func snapshot(_ file: StaticString = #fileID, _ line: UInt = #line) -> Snapshot {
        compose(structure(file, line), refresh: true)
    }

    /// One tab's strip item changed (`tabItems`): apply it with the list as it is now (untracked).
    /// Suspended: `resume` maps the strip anyway.
    private func tabItemChanged() {
        guard !isSuspended, layoutFirst() else { return }
        apply(compose(structure()))
    }

    /// Its workspace stopped drawing: the strip observation stops (a change marks nothing but the
    /// store; `resume` reads it then) and no content is shown or made.
    func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        syncGuestTerminal()
        NewTabPage.suspendOmnibars(in: self); stoppedDrawing(currentTabKey)
        observation?.cancel(); observation = nil
        tabItems.cancelAll() // a title or busy-dot change in a parked workspace maps no tab item
        services.presentation.cancel(self)
    }

    /// Its workspace draws again: one strip map (the observation starts over, tracked), whose apply
    /// shows the selection as it is now, with no page or surface made for a selection it passed.
    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        syncGuestTerminal()
        observe()
    }

    private func compose(_ structure: Snapshot, refresh: Bool = false) -> Snapshot {
        var result = structure
        result.items = tabItems.items(for: structure.tabs, id: \TabModel.id, refresh: refresh).map { $0.0 } + structure.items
        if structure.keepsFirstTab, !structure.tabs.isEmpty { result.items[0].isClosable = false }
        return result
    }

    func structure(_ file: StaticString = #fileID, _ line: UInt = #line) -> Snapshot {
        DebugLayoutCounters.paneSnapshots &+= 1 // counted in every build (one add): `perf.layout_counters` reads it in Release
        #if DEBUG
        debugSnapshotRuns += 1
        DebugLayoutCounters.note(debugSnapshotRuns > 3 ? "snapshot later" : "snapshot #\(debugSnapshotRuns)", file, line) // a new pane's runs, else another pane's
        #endif
        let store = daemon.store
        // This pane's own workspace record: reading its fields observes them
        // only, never the workspace list (a lookup by pane would).
        let ownWorkspace = workspace?.workspace ?? store.workspace(containing: pane.handle)
        // A dock-bound chat (`dockBound`) or a tab on its way to the side (`OutboundTab`) stays hidden.
        let hidden = dockBound.union(OutboundTab.hidden(in: self))
        var local: [StripTabItem] = []
        for tab in state?.localBrowserTabs[paneKey] ?? [] where !hidden.contains(tab.id) {
            let page = services.cache.existingBrowser(tab.id)?.tab.state
            let title = page?.title.flatMap { $0.isEmpty ? nil : $0 } ?? page?.url?.host() ?? Strings.untitledBrowser
            var item = StripTabItem(id: StripTabID(tab.id), title: title, subtitle: page?.url?.absoluteString,
                                    icon: .browser)
            item.isDormant = services.cache.dormantTabs.contains(tab.id)
            browserIcon(key: tab.id, recordFavicon: nil).apply(to: &item)
            local.append(item)
        }
        local += services.localTabItems(in: paneKey, hiding: hidden)
        local += mirrorItems(hiding: hidden)
        let groupAsset = IconAssetImages.shared.tabIcon(owner: daemon)
        let groups = pane.tabGroups.map { group in
            TabItemMapping.shared.groupItem(group, isSaved: group.isSaved, asset: groupAsset)
        }
        // The column kind decides (`pinned-dock-v1`), never the tab's title or page.
        let dock = ownWorkspace?.screens.lazy.flatMap(\.columns).first { $0.layout.paneIDs.contains(pane.handle) }?.dock
        let pinned = dock?.isPinned == true
        let tabs = pane.tabs.filter { !hidden.contains($0.id) }
        // The Home Chief pane (a pinned dock) shows no tab bar while it holds only Home (Lawrence
        // 2026-10-23: "home chief should have no tabbar"); a tab dragged in brings it back while it
        // is there (plans/cmux-next/home-chief-pane.md H1).
        // A window dock in the same no-tab-bar mode (Show/Hide Dock Tab Bar, user 2026-11-05). An app workspace's one pane shows its app without a strip
        // (`app-screens-v1`); what Home's pinned dock opens goes beside it (ChatColumnPlacement, LinkOpener), so its strip has no + (`pane_intents_strip_chrome`).
        let dockHides = dock.map { LayoutMapping.dock($0).hidesTabBar(shownTabs: tabs.count + local.count) } ?? false, docked = LayoutTunables.dockedWorkspaces.value
        let chrome = PaneIntentRules.stripChrome(hidesTabBar: hidesTabBar, appWorkspace: ownWorkspace?.app != nil, pinnedDock: pinned, dockHidesTabBar: dockHides, dockedWorkspaces: docked,
                                                 windowDockHidesTabBar: !dockHides && docked && (ownWorkspace.map { state?.docks.hidesTabBar(of: $0.id, shownTabs: tabs.count + local.count) ?? false } ?? false),
                                                 firstShownTab: tabs.first?.id, firstRecordTab: pane.tabs.first?.id)
        return Snapshot(tabs: tabs, items: local, groups: groups, defaultIndex: pane.defaultTabIndex, generation: store.generation?.rawValue, hidesStrip: chrome.hidesStrip,
                         fullWidthTab: services.paneFullWidthTabs.contains(paneKey), zoomed: ownWorkspace?.screens.contains { $0.zoomedPane == pane.handle } ?? false,
                         verticalTabs: .shown(unless: chrome.verticalTabsRefused, store: services.workspaceVerticalTabs),
                         keepsFirstTab: chrome.keepsFirstTab, takesNewTabs: chrome.takesNewTabs)
    }

    /// Daemon tab `tab`'s strip item; observed one tab at a time (`tabItems`).
    private func tabItem(_ tab: TabModel) -> StripTabItem {
        let fallback = Strings.untitledTerminal
        // Terminals on another machine carry its name; browsers always run here.
        let machine = daemon.isLocal ? nil : services.machines.tabBadge(daemon.machineID)
        let ownWorkspace = workspace?.workspace ?? daemon.store.workspace(containing: pane.handle)
        // The one title rule (`TabTitleResolver`), shared with the sidebar and the closed-tab toasts.
        var titles = TabTitleResolver(services: services, workspace: ownWorkspace?.handle)
        if tab.agentSession != nil { titles.workspaceName = AgentChatTabTitle.workspaceName(ownWorkspace) }
        // A new tab page is "New Tab", with the new-tab icon, until it
        // becomes a chat (then the chat's title and icon).
        let isNewTabPage = titles.isNewTabPage(tab)
        var item = TabItemMapping.shared.item(tab, fallbackTitle: titles.untitled(tab, fallback: fallback), isNewTabPage: isNewTabPage, restarting: daemon.restartsKeptTab(tab),
                                              harnessIcons: daemon.isLocal ? services.harnessIconLookup : .none)
        if daemon.isLocal, tab.kind == .pty, tab.remote == nil {
            item.terminalHistoryKey = TerminalHistorySource.chatKey(tab.agent)
        }
        // Reading the app's provider here (the apps mirror) re-runs the snapshot, and so the
        // content, when the app becomes available after the tree arrived.
        // An app or page tab names and badges itself like the page it shows.
        if let page = titles.page(tab) {
            (item.title, item.icon) = (page.title, page.icon)
            if let path = services.pages.documentPath(of: tab) { item.subtitle = daemon.isLocal ? (path as NSString).abbreviatingWithTildeInPath : path } // its hover card's path
        } else if let mark = titles.chatMark(tab) { item.icon = mark }
        // A Home tab dots while any Home conversation is unread, as the sidebar's Home item counts them.
        if HomeService.isHomeTab(page: tab.page, app: tab.appTab?.app), !services.home.unreadConversations.isEmpty { item.isUnread = true }
        item.groupID = tab.tabGroup.map { TabGroupID($0.rawValue) }
        if !DesignSettings.shared.attention.showsOnTab { item.isUnread = false }
        if services.agentTabs.terminalChat.freezes(tab, machine: daemon.machineID) { item = TerminalChatTabs.unmarked(item) } // a terminal its chat takes over changes nothing until it closes
        item.isDormant = services.cache.dormantTabs.contains(tab.id)
        if tab.kind == .remoteTerminal {
            let (badge, name) = services.remoteTerminals.badge(for: tab)
            item.setMachineBadge(badge, name: name, cloud: false)
            item.icon = .terminal
        } else if tab.kind != .browser {
            item.setMachineBadge(machine, name: machine.flatMap { _ in services.machines.machineName(daemon.machineID) }, cloud: false); if daemon.isLocal, CloudChatTabMark.isCloudV2(harness: tab.agentSession?.harness) || services.agentTabs.cloudTerminals.isMarked(tab.surface) { item.setCloudChatBadge(name: nil); item.machineBadgeHelp = item.machineBadge }
        } else {
            // A browser tab names the machine whose localhost it sees; a Cloud browser tab wears the cloud icon.
            let engine: BrowserEngineKind = tab.browserEngine == BrowserEngineTag.cef.rawValue ? .cef : .webkit
            CloudChatFocus.applyBrowserBadge(for: tab, daemon: daemon, workspace: ownWorkspace?.id, engine: engine, to: &item, services: services)
            if BrowserTabIconState.pageIcon(tab.url.flatMap(URL.init(string:))) == .remoteDisplay { item.setCloudBadgeIfUnbadged() } // a Cloud desktop
            // Incognito tabs have only a placeholder record in the daemon; its own workspace answers (a lookup by key walks every store).
            let incognito = ownWorkspace.map { services.windows.isIncognito(workspace: $0) } ?? services.cache.browserTabs.isIncognitoTab(tab.id)
            if incognito {
                let live = services.cache.incognitoDisplay(tab)
                (item.title, item.subtitle) = (live.title ?? Strings.untitledBrowser, live.url.flatMap { BrowserNewTabPage.isNewTabPage($0) ? nil : $0 })
            } else {
                // The room's browser profile, not the room: a room switch wakes no tab item (space-switch-fast).
                item.profileBadge = state.map { services.browserProfiles.tabBadge(for: tab, workspaceID: ownWorkspace?.id, roomBrowserProfile: $0.roomBrowserProfileID) }
                    ?? services.browserProfiles.tabBadge(for: tab, workspaceID: ownWorkspace?.id, room: nil)
                let cache = services.cache, requests = cache.pageRequests, loading = { cache.existingBrowser(tab.id)?.tab.state.isLoading == true }
                if requests.titleAttention.marks(tab.id, url: tab.url, title: tab.titleText, selected: stripSelection == tab.id, loading: loading) { item.isUnread = true }
                if let link = requests.linkTitles.title(for: tab.url, showing: item.title, untitled: Strings.untitledBrowser), loading() { item.title = link }
            }
            browserIcon(key: tab.id, recordFavicon: incognito ? nil : tab.faviconURL, recordURL: tab.url, known: (tab, incognito)).apply(to: &item)
            item.audio = BrowserTabAudio.badge(services.cache.existingBrowser(tab.id)?.tab.state)
        }
        // `tabs.shellIconTheme` machine: a shell tab draws its machine's icon (a remote terminal's: the machine it runs on).
        let shellMachine = tab.kind == .remoteTerminal ? tab.remote.flatMap { services.machines.daemon(session: $0.sessionID)?.machineID } : daemon.machineID
        item.applyShellIconTheme(DesignSettings.shared.tabShellIconTheme, machineIcon: shellMachine.flatMap { services.machines.shellTabIcon(machine: $0) })
        item.agentTone = tab.userIcon == nil ? SubagentTabTitles.shared.tone(ofTab: tab.id) : nil; if let mark = SubagentTabTitles.shared.icon(ofTab: tab.id) { item.icon = TabItemMapping.subagentIcon(harness: mark.harness) }; TabItemMapping.shared.applyUserIcon(tab, to: &item, asset: IconAssetImages.shared.tabIcon(owner: daemon)); if let sub = SubagentTabTitles.shared.facts(ofTab: tab.id) { item.showSubagent(state: sub.state.rawValue, since: sub.since, model: sub.model, spins: DesignSettings.shared.statusIndicator.showsAgentWorkingOnTabs) }
        return item
    }

    /// The page icon, favicon, throbber or globe of browser tab `key`: its live page's address, load state and favicon,
    /// else its record's. `known`: the tab and its own workspace's incognito answer: a lookup by key walks every store's tab list.
    private func browserIcon(key: String, recordFavicon: String?, recordURL: String? = nil, known: (tab: TabModel, incognito: Bool)? = nil) -> BrowserTabIconState {
        let page = services.cache.existingBrowser(key)?.tab.state
        let image = services.browserFavicon(key: key, recordFavicon: recordFavicon, known: known)
        let url = page?.url ?? recordURL.flatMap(URL.init(string:))
        return .resolve(isLoading: page?.isLoading ?? false, isDormant: services.cache.dormantTabs.contains(key), favicon: image, url: url, isWaiting: page?.isWaiting ?? false)
    }

    /// Pushes daemon truth (a New Tab page's replacement in its slot: NewTabSuccession) into the strip. `force` resets optimistic strip state after a rejected command.
    func apply(_ reported: Snapshot, force: Bool = false) {
        let snapshot = NewTabSuccession.order(reported, in: self)
        let was = appliedRecordTabs; appliedRecordTabs = pane.tabs.map(\.id)
        if force { view.stripView.discardPendingReorder() }
        snapshotHidesStrip = snapshot.hidesStrip
        view.showStrip(hidden: snapshot.hidesStrip || presentsPage, vertical: presentsPage ? nil : snapshot.verticalTabs)
        if stripModel.showsSelectedFullWidth != snapshot.fullWidthTab { stripModel.showsSelectedFullWidth = snapshot.fullWidthTab }
        if presentsPage, stripModel.zoomsSelected != snapshot.zoomed { stripModel.zoomsSelected = snapshot.zoomed; view.needsLayout = true } // only under a page's fullscreen (TabStripModel.zoomsSelected)
        if stripModel.groups != snapshot.groups { stripModel.groups = snapshot.groups }
        if stripModel.tabs != snapshot.items {
            stripModel.take(snapshot.items) { id in was.contains(id.rawValue) && daemon.store.tab(id: id.rawValue).flatMap(daemon.store.pane(holding:)).map { $0.id != pane.id } ?? false }
            noteNeighbors()  // a reorder, close or new tab moves the neighbors
        }
        if stripModel.showsNewTabButton != snapshot.takesNewTabs { stripModel.showsNewTabButton = snapshot.takesNewTabs }
        if !snapshot.items.isEmpty { LaunchReveal.shared.markReady(.tabs) }
        let selectNew = pendingSelect.take(shown: snapshot.tabs, record: pane.tabs, selected: state?.selection.selection(in: paneKey), listed: { id in snapshot.items.contains { $0.id.rawValue == id } }, fate: { daemon.store.creations.fate(ofStandIn: $0, in: pane) }) // once listed (OutboundTab); else the tab of the selected stand-in
        if let selectNew { state?.selection.selectMade(selectNew, in: paneKey, inPlaceOf: stripModel.successors[StripTabID(selectNew)]?.rawValue, tabs: snapshot.items.map(\.id.rawValue), standIn: { daemon.store.creations.fate(ofStandIn: $0, in: pane) }) }
        // Members of a collapsed group are hidden (`hiddenTabs`): a closed selected tab's successor skips them while a shown tab survives (close-focus.md).
        let selected = state?.selection.resolve(pane: paneKey, tabs: snapshot.items.map(\.id.rawValue), defaultIndex: snapshot.defaultIndex, hidden: stripModel.hiddenTabs, groups: stripModel.tabGroups, replaced: stripModel.successors, closing: { daemon.store.closingTabIDs }, standIn: { daemon.store.creations.fate(ofStandIn: $0, in: pane) })
        setStripSelection(selected.map { StripTabID($0) })
        let selectedID = stripModel.selectedID
        sendTopologyIfChanged() // focus learns the selection before the show: the keyboard leaves the old tab first (showSelected)
        // A tab this window created shows now; a New Tab page with no view yet goes by the frame rule (decision 2026-11-16: no page for a tab no frame shows);
        // a close's neighbour presents; else the next frame shows it, coalescing transient selections (`pane_intents_after_apply`).
        let newPage = selectNew != nil && selectedID.map { services.agentTabs.isNewTabPage($0.rawValue) } == true
        switch PaneIntentRules.afterApply(selectedNew: selectNew != nil, selected: selectedID?.rawValue, current: currentTabKey, selectedIsNewTabPage: newPage, selectedContentAlive: newPage && selectedContentIsAlive) {
        case .present: presentSelection()
        case .showNow: services.presentation.showNow(self)
        case .nextFrame: services.presentation.setNeedsShowSelected(self)
        }
        view.dropClosedParked { snapshot.items.compactMap { existingContent(for: $0.id.rawValue) } }
        remapViewedTab()
    }

    /// Maps the strip again for a tab whose attention dot went (`setStripSelection`), once.
    func remapViewedTab() {
        guard remapsViewedTab, !isSuspended else { return }
        remapsViewedTab = false
        syncStripFromStore()
    }

    /// Selects `id` on the strip; a newly selected tab is viewed (its title attention dot goes).
    func setStripSelection(_ id: StripTabID?) {
        if stripModel.selectedID != id { stripModel.selectedID = id }
        guard stripSelection != id?.rawValue else { return }
        stripSelection = id?.rawValue
        if let key = id?.rawValue, services.cache.pageRequests.titleAttention.viewed(key) { remapsViewedTab = true }
    }

    /// Marks the workspace's focus topology changed when this pane's part of it changed: the
    /// workspace sends one for all panes that change in this turn (`setNeedsTopology`).
    func sendTopologyIfChanged() {
        let current = focusPane
        guard current != sentFocusPane else { return }
        sentFocusPane = current
        workspace?.setNeedsTopology()
    }

    /// The daemon pane's controller that took this stand-in over (Cmd-N's): a create made here that lands later selects there.
    var successor: PaneController? { daemon.store.daemonPane(takingOver: pane.handle).flatMap { workspace?.pane(for: $0) } }

    /// Selects the tab on `surface`, which this app just created here, once
    /// the daemon reports it, and shows it now when it already does. An
    /// action run without view-change permission (a CLI, script or agent
    /// run without `focus: true`) creates the tab in the background.
    func selectWhenReported(surface: SurfaceID) {
        if let successor { return successor.selectWhenReported(surface: surface) }
        guard ActionRunScope.viewChangeAllowed() else { return apply(snapshot()) }
        pendingSelect.surface = surface
        apply(snapshot())
    }

    /// Same, for a tab named by its resource id (a reopened tab).
    func selectWhenReported(tab: String) {
        if let successor { return successor.selectWhenReported(tab: tab) }
        guard ActionRunScope.viewChangeAllowed() else { return apply(snapshot()) }
        pendingSelect.tab = tab
        apply(snapshot())
    }

    /// Re-pushes daemon truth after a rejection.
    func resyncStrip() {
        apply(snapshot(), force: true)
    }

    /// Pushes the store's current tabs into the strip now (no reset of
    /// optimistic strip state), ahead of the next observation step.
    func syncStripFromStore() {
        if layoutFirst() { apply(snapshot()) }
    }

    /// The layout first when the record's tabs changed since the strip took them, as `observe` takes it: a tab that moved
    /// away (a lone chat docking left) leaves here in the turn its new pane shows, not a turn ahead (Leo 2026-11-03: "the
    /// browser/tab opening animation still plays on the main pane before going"). False when that apply removed this pane.
    private func layoutFirst() -> Bool {
        if stripIsStale { workspace?.applyLayoutIfChanged() }
        return observation?.isCancelled != true // teardown cancels it
    }

    // MARK: Content

    func showSelected() {
        guard !isSuspended else { return } // `resume`'s apply shows the selection then
        // A stale strip takes its record first, as `select` does: its selection can name a tab the record dropped (a new chat's provisional tab, just replaced), and showing that hid the chat until the strip's apply a turn later (SPLIT OPEN CHAT).
        if stripIsStale, workspace?.isApplying != true { syncStripFromStore(); services.presentation.cancel(self); if stripIsStale { return } } // this call shows it: a show that apply queued would stay in a draining scheduler; still stale: the layout removed this pane
        let key = stripModel.selectedID?.rawValue, shownBefore = currentTabKey, viewBefore = view.content, rowBefore = AgentPaneView.omnibarRow(of: view.content) // the omnibar row that shows now, for the morph to the next one
        // Before withdrawing this pane or rebinding Chromium's window: the source may still need
        // the moving view while its cold replacement waits for the shared presentation budget.
        if let key, key != takesHere, !(isGuestView && pane.tabs.first(where: { $0.id == key })?.kind == .pty),
           paneShowingElsewhere(key) == nil,
           !canTakeContent(key) {
            services.presentation.setNeedsShowSelected(self)
            return
        }
        if key != currentTabKey {
            InputJournal.shared.append(window: state?.id, .content(tab: key ?? "-", event: "show pane=\(paneKey) from=\(currentTabKey ?? "-")"))
            // Another tab's last page from the launch must not stay under this one.
            view.clearLaunchImage(); NewTabPage.syncOwnOmnibar(from: currentTabKey, to: key, in: self)
        }
        if let currentTabKey, currentTabKey != key, !(key.map { view.content === services.agentTabs.existingView($0, machine: daemon.machineID) } == true), !((key.flatMap { services.cache.browsers[$0] } ?? services.cache.browsers[currentTabKey]).map { view.browserChrome.chrome?.shows($0.state) == true } == true && (key.flatMap { services.cache.browsers[$0] } != nil || daemon.store.creations.replacement(ofStandIn: currentTabKey, in: pane).map { $0.id == key && services.cache.moveBrowser(currentTabKey, to: $0) } == true)) { // the chrome or agent view shows `key`'s page already: a stand-in that became `key` keeps the keyboard and the keys typed into it
            if NewTabPage.dismissOmnibarEditing(in: view.content, closingOnto: stripModel.tabs.contains(where: { $0.id.rawValue == currentTabKey }) ? nil : key.flatMap { services.cache.browsers[$0] }) { InputJournal.shared.append(window: state?.id, .content(tab: key ?? "-", event: "omnibar-card kept from=\(currentTabKey)")) }; view.contentHost.handKeyboardToWindow() // before the old tab hides: no AppKit key view loop walk (5 ms); focus has the new selection. A closed blank tab's suggestion card stays for a blank next tab (`OmnibarKeptCard`)
            let pageMayStay = key.map { next in !next.hasPrefix(LocalBrowserTab.prefix) && pane.tabs.first(where: { $0.id == next })?.kind != .browser } == true && (stripModel.tabs.contains { $0.id.rawValue == currentTabKey } || closedKeeps.keeps(currentTabKey)) // a plain switch (the tab stays in the strip), or the close of a tab this pane keeps (`keepsClosed`), to a tab the browser chrome does not show: the paint hold may keep the chrome, so its page's hide is owed until the settle below
            BenchSpans.measure("switch.withdraw") { services.cache.owedHides.owing(pageMayStay ? currentTabKey : nil, limit: PanePaintHold.limit) { services.cache.withdraw(currentTabKey, by: self) } }
        }
        DebugTabSwitch.mark(self, "withdraw")
        // May replace a stale surface, displacing the view shown here.
        let elsewhere = key.flatMap { $0 == takesHere ? nil : paneShowingElsewhere($0) } != nil // its one view draws in another window
        let content = BenchSpans.measure("switch.content") { () -> TabContent? in
            guard let key else { return nil }
            return elsewhere ? self.elsewhereContent(key) : self.content(for: key)
        }
        if !elsewhere { elsewhereNotice = nil }
        let ownsView = guestTerminal?.key == key || elsewhere // not the cache's surface: the ledger never hears of it
        currentTabKey = key
        services.themes.applyPaneBackground(self, waitsForTerminal: content == nil && showsLiveTerminal) // a tab's own tint (no work while nothing is set)
        // Reveal and thaw before `bindChrome` so `CEFPaneHost.present` sees `isContentHidden == false` and thaws before `tabActivate`.
        if let key, content != nil, !ownsView { BenchSpans.measure("switch.present") { services.cache.present(key, by: self, presence: presence) } }
        DebugTabSwitch.mark(self, "reveal")
        var presented = content
        CATransaction.begin(); CATransaction.setDisableActions(true) // strip pill + omnibar + content mount atomically in one transaction
        if case .browser(let entry) = content {
            let live = key.flatMap { services.cache.browsers[$0] } ?? entry // re-read if `present` restored a hibernated WebKit tab synchronously
            presented = .browser(live)
            (live.tab as? CEFTab)?.willShow(inPane: ChromiumNewTabNow.paneID(of: self))
            _ = BenchSpans.measure("switch.bindChrome") { view.browserChrome.bind(live.tab, state: live.state) }
        }
        let morph = AgentPaneView.showOmnibarRow(presented, key: key, after: rowBefore, machine: daemon.machineID, services: services)
        DebugTabSwitch.mark(self, "content"); if let presented { DebugTabSwitch.kind(self, presented.kind.rawValue) }
        let pendingBrowser = presented == nil && key.map({ services.cache.pendingBrowsers.contains($0) }) == true
        view.stripView.activeTabSiteChromeARGB = pendingBrowser ? nil : (presented?.view as? BrowserChromeView)?.activeSiteChromeARGB
        if view.stripView.window != nil { BenchSpans.measure("switch.strip") { view.stripView.syncFromModel() } }
        DebugTabSwitch.mark(self, "stripSync")
        // Pending browser stand-in (cold Chromium or WebKit): keep the pane's toolbar row with an empty address instead of going bare.
        if pendingBrowser, let chrome = view.browserChrome.chrome {
            chrome.awaitNewTab(); if view.content !== chrome { _ = view.show(chrome) }
        } else { BenchSpans.measure("switch.view") { _ = view.show(presented?.view) } }
        if let shownBefore { services.cache.owedHides.settle(shownBefore, while: { [weak view] in view.map { $0.paintHold.kept != nil && $0.paintHold.kept === $0.browserChrome.chrome } ?? false }) { hide in view.browserChrome.chrome.map { view.paintHold.afterHold(of: $0, hide) } ?? false } } // the hold keeps the chrome: its page goes when the chrome does, not before (the toolbar over an emptied page), through a run of switches that hands the hold on too; else in this turn, as before
        CATransaction.commit(); if let shownBefore, shownBefore != key { closedKeeps.swapped(shownBefore, view: viewBefore, hold: view.paintHold) } // a closed tab this pane kept: what waited for it goes on once the hold that keeps its view ends, or next turn
        morph?.run(in: view); showTerminalHistoryLink(in: presented) // the morph once the next row is in the pane
        dropGuestTerminal(keeping: key); syncGuestTerminal() // the first after its view left the pane
        if shownBefore != key { stoppedDrawing(shownBefore) }
        DebugTabSwitch.mark(self, "view")
        // Terminals come in on their first frame (`LaunchSettle`), or at once with their frame from the last quit or kill (`TerminalLaunchFrames`, which takes over one
        // shown ahead and keeps it on disk); other content is ready once shown, and so is a pane with nothing selected: nothing is coming to it (#36274).
        if case .terminal(let terminal) = presented, let key { launchFrames.show(key, on: terminal.session, in: view.contentHost); launchFrames.keep(key, session: terminal.session, work: services.work) } else { launchFrames.withdrawAhead(in: view.contentHost) }
        if key == nil { services.launchReveal.markReady(.pane) } else if let presented, !presented.isTerminal {
            services.launchReveal.markReady(.pane)
            // The page may have attached while the pane was alpha-held for launch. AppKit's
            // alpha transition does not reach Chromium's separate child window.
            view.refreshChromiumVisibility()
        }
        // What shows changed (a frame after selection; a new page under the pane's one browser chrome counts): focus
        // applies again if this pane has it; a re-show of the same content reports nothing.
        if workspace?.isParked == false, presentedReport.changes(tab: key, views: [presented?.view, view.browserChrome.page(shown: presented?.view), view.window], replacing: shownBefore) { BenchSpans.measure("switch.focus") { workspace?.focus.send(.contentPresented(pane: paneKey)) } }
        BenchSpans.measure("switch.invariant") { services.surfaceInvariant.noteChange() }; BenchSpans.measure("switch.neighbors") { noteNeighbors() }
        windowController?.revalidatePagePresentation() // a page that had the screen was switched away
    }

    /// Another pane took `key`'s view (a move) or its surface was destroyed: let it go unpaused; show the selection.
    func surfaceWasDisplaced(_ key: String) { if currentTabKey == key { leftEmptyByMove = true }; letGo(key, parks: false); showSelectionAfterDisplacement(of: key) }
    func surfaceIsFree(_ key: String) { if currentTabKey == nil, stripModel.selectedID?.rawValue == key { services.presentation.setNeedsShowSelected(self) } }
    func keepsClosed(_ key: String, web: Bool = false, then work: (@MainActor () -> Void)? = nil) -> Bool { guard !isSuspended, view.window?.isVisible == true, let next = stripModel.selectedID?.rawValue, !stripModel.tabs.contains(where: { $0.id.rawValue == key }), case let page = services.cache.browsers[key]?.tab, (page == nil && !web) || ((web || page?.pageIsOpen == true) && !next.hasPrefix(LocalBrowserTab.prefix) && pane.tabs.first(where: { $0.id == next })?.kind != .browser) else { return false }; let store = daemon.store, after: (@MainActor () -> Void)? = web ? work : .some({ store.releaseHeldTabs([key]); work?() }); guard closedKeeps.keep(key, view: existingContent(for: key)?.view, shown: currentTabKey == key && view.hostsContent, hold: view.paintHold, after) else { return false }; if !web { store.holdTabs([key]) }; return true } // closed tab `key` still shows here (its next tab has no frame yet), or the paint hold keeps its view: `work`, which takes its content away, waits for that frame (`ClosedTabKeeps`), and until then the store still lists the tab for its gone-tab watchers, which let a closed tab's view go a turn after its close intent (`holdTabs`; a web tab's hide holds it already). False: go on now (a pane nobody sees, no next tab; a web tab whose page is gone, unless `web` says its hide keeps it; never a web tab for a next tab the browser's view shows)
    func letGo(_ key: String, parks: Bool) {
        guard currentTabKey == key else { return }
        currentTabKey = nil
        view.detachContent(parks: parks)
        services.surfaceInvariant.noteChange()
        windowController?.revalidatePagePresentation() // a page that had the screen moved away
    }

    private var launchFrames: TerminalLaunchFrames { .beside(services.environment.sidebarSnapshotFile?.url.deletingLastPathComponent()) }
    func showWhileWaiting() { // perf-hot: 1ms launch-first-frame (REOPEN-F1: a visible terminal waiting for its surface shows its last frame)
        guard presence == .visible, !isSuspended, !view.hostsContent, showsLiveTerminal, let key = stripModel.selectedID?.rawValue else { return }
        services.themes.applyPaneBackground(self, waitsForTerminal: true) // its terminal's ground under the frame, or alone (m81)
        launchFrames.showAhead(key, in: view.contentHost); if let tab = pane.tabs.first(where: { $0.id == key }) { services.cache.attachAhead(tab, daemon: daemon, targetSize: existingTerminalSize) } // its attach starts now, its surface later (startup-tti)
    }

    /// Shows stand-in `key` again once its key's frame committed (within the frame's surface budget); false: it shows no more.
    func showsAgain(_ key: String) -> Bool { guard currentTabKey == key else { return false }; services.presentation.showNow(self); return true }
    /// The selected tab is a terminal that will draw a frame (not a dead one).
    var showsLiveTerminal: Bool {
        guard let key = stripModel.selectedID?.rawValue, let tab = pane.tabs.first(where: { $0.id == key }) else { return false }
        return tab.kind == .pty && !tab.dead
    }
    /// This pane is its workspace's focused pane.
    var isFocusedInWorkspace: Bool { workspace?.focus.state.pane == paneKey }

    func defersPageUntilFrame(_ key: String) -> Bool { services.launchReveal.pages.defers("\(paneKey)/\(key)") { [weak self] in if let self, self.currentTabKey == key { self.showSelected() } } } // `key`'s new page view waits for the first window frame (`LaunchPageDeferral`); this pane shows it again then
    func content(for key: String) -> TabContent? {
        if services.launchReveal.pages.holds, key.hasPrefix(LocalPageTab.prefix) || key.hasPrefix(LocalBrowserTab.prefix) || pane.tabs.first(where: { $0.id == key }).map({ $0.kind == .browser || ($0.kind == .conversation && $0.agentSession == nil && $0.page != nil) }) == true, existingContent(for: key) == nil, defersPageUntilFrame(key) { return nil } // no new page view (local page or browser tab, store browser or page tab) before the first frame; an agent tab's waits in AgentTabContent
        if key.hasPrefix(LocalPageTab.prefix) { return services.pages.view(for: key).map(TabContent.page) }
        if let mirrored = mirroredContent(for: key) { return mirrored }
        if key.hasPrefix(LocalBrowserTab.prefix) {
            let local = state?.localBrowserTabs[paneKey].first { $0.id == key }
            // A local tab of an incognito window uses its off-the-record profile.
            let incognito = state.map { services.windows.isIncognito(window: $0.id) } == true
            let profile = incognito ? services.windows.incognitoProfile() : nil
            return .browser(services.cache.browser(for: key, url: local?.url, profile: profile))
        }
        guard let tab = pane.tabs.first(where: { $0.id == key }) else { return nil }
        switch tab.kind {
        case .pty: return isGuestView ? guestTerminalContent(tab) : TerminalTabContent.make(tab, in: self)
        case .browser where tab.appTab != nil: return appTabContent(tab)
        case .browser where tab.isFrontendOwned:
            return services.cache.browser(for: tab).map(TabContent.browser)
        case .remoteTerminal:
            return services.remoteTerminals.content(for: tab, home: daemon)
        case .conversation where tab.agentSession != nil: return AgentTabContent(pane: self).content(key)
        case .conversation where tab.page != nil:
            return services.pages.view(forStoreTab: tab, in: daemon.store, local: daemon.isLocal,
                                       window: state.flatMap { services.windows.controller(for: $0.id) })
                .map(TabContent.page)
        case .conversation: return services.home.tabView(for: tab).map(TabContent.conversation)
        default:
            return nil
        }
    }

    /// The shown tab's live content. Never creates a surface.
    var currentContent: TabContent? { currentTabKey.flatMap(existingContent(for:)) }

    /// `key`'s live content, if its surface or page exists.
    func existingContent(for key: String) -> TabContent? {
        if let notice = elsewhereNotice, notice.key == key { return .notice(notice.view) }
        if let guest = guestTerminal, guest.key == key { return .terminal(guest.entry) }
        if isGuestView, services.cache.existingTerminal(key) != nil { return nil } // the owner window's view, never this pane's
        if let entry = services.cache.existingTerminal(key) { return .terminal(entry) }
        if let view = services.agentTabs.existingView(key, machine: daemon.machineID) { return .agent(view) }
        if let notice = services.agentTabs.notices[services.agentTabs.tabKey(key, machine: daemon.machineID)] { return .notice(notice) }
        if let view = services.pages.existingView(key) { return .page(view) }
        if let placeholder = services.remoteTerminals.existingPlaceholder(key) { return .placeholder(placeholder) }
        if let home = services.home.existingTabView(key) { return .conversation(home) }
        return services.cache.existingBrowser(key).map(TabContent.browser)
    }

    /// True when showing the selection needs no new surface or page.
    var selectedContentIsAlive: Bool {
        // A stale strip can still name the warm tab that moved away. Reserve the frame's
        // creation slot before showSelected applies the record and reveals its cold successor.
        guard !stripIsStale else { return false }
        guard let key = stripModel.selectedID?.rawValue else { return true }
        // A guest view's terminal is its own (`guestTerminal`): the owner window's surface is not this pane's content.
        return (key == currentTabKey && view.hostsContent) || (isGuestView ? guestTerminal?.key == key : services.cache.hasContent(for: key))
            || services.agentTabs.existingView(key) != nil || services.pages.existingView(key) != nil
            || services.newTabSpares.hasNativeAdoption(key)
            // A New Tab tab with no page view that takes an idle one at its show (the page that this pane leaves, or one that no window shows): no page is made.
            || (daemon.isLocal && services.agentTabs.idlePage(for: services.agentTabs.tabKey(key, machine: daemon.machineID), leaving: self) != nil)
    }

    /// The layout reported this pane on screen, in the keep-alive band, or away.
    func setPresence(_ presence: SurfacePresence) {
        guard self.presence != presence else { return }
        self.presence = presence
        services.cache.setPresence(presence, presenter: self)
        syncGuestTerminal()
        noteNeighbors()
        windowController?.revalidatePagePresentation() // a pane beside a page that has the screen
        guard !isSuspended else { return services.surfaceInvariant.noteChange() }
        // Content destroyed while away re-attaches (daemon replay) as soon as
        // the pane nears the viewport, so it is ready before it scrolls in.
        if presence != .hidden, stripModel.selectedID != nil, currentTabKey == nil || !view.hostsContent {
            // On screen: show now (a split's new pane shows with the layout change; a stand-in
            // terminal's surface follows its key's frame), within the one-surface-per-frame budget.
            if presence == .visible {
                services.presentation.showNow(self)
            } else {
                services.presentation.setNeedsShowSelected(self)
            }
        }
        services.surfaceInvariant.noteChange()
    }

    /// Focuses this pane's content (the focus coordinator writes focus) and scrolls its column the least into view: the strip follows only a focus change, so a page shown in the already focused pane stayed off screen (goal screen-share-interaction-paths).
    func focusContent(source: FocusEvent.Source = .intent) {
        workspace?.focus.send(.focusPane(paneKey, source: source))
        workspace?.layoutModel.revealColumn(containing: layoutPaneID)
    }

    // MARK: Lookup

    func tab(_ id: StripTabID) -> TabModel? { pane.tabs.first { $0.id == id.rawValue } ?? daemon.store.creations.replacement(ofStandIn: id.rawValue, in: pane) }

    var selectedTab: TabModel? { stripModel.selectedID.flatMap(tab) }

    var orderedIDs: [StripTabID] { stripModel.orderedTabs.map(\.id) }
}

/// A pane's mirrored browser tabs (`TabMirrors`, `browser.page.mirror`): tabs of other
/// panes this strip also lists, shown with their own live page
/// (plans/cmux-next/shared-browser-tabs.md).
///
/// Showing a mirror presents the tab's one page here: the surface ledger
/// takes the view from the tab's own pane (no reload, no second page), and
/// that pane takes it back when it shows the tab again (a workspace switch
/// re-shows its selection). While the mirror is on screen it is the page's
/// presenter, so the page keeps rendering and is never frozen or hibernated
/// as hidden, though the tab's own workspace is parked.
extension PaneController {
    /// Mirrored tab `id` as this pane may list or present it, with its incognito answer: nil for a tab that closed, that is this pane's own, whose page the app does
    /// not draw (a daemon-rendered or app browser tab), or that the pane may not mirror (`AppServices.mirrorSource`: nothing shows across incognito and normal windows).
    func liveMirror(_ id: String) -> (tab: TabModel, incognito: Bool)? {
        services.mirrorSource(id, for: pane).flatMap { $0.holder !== pane && Self.mirrorable($0.tab) ? (tab: $0.tab, incognito: $0.incognito) : nil }
    }

    /// A browser tab whose one page this app draws, so a second pane can show it.
    static func mirrorable(_ tab: TabModel) -> Bool { tab.kind == .browser && tab.isFrontendOwned && tab.appTab == nil }

    /// Strip item `id` is a mirror here (`TabMirrors`), not one of this pane's own tabs.
    func isMirror(_ id: StripTabID) -> Bool {
        services.tabMirrors.mirrors(id.rawValue, in: paneKey) && !pane.tabs.contains { $0.id == id.rawValue }
    }

    /// Strip items of this pane's mirrors, after its own tabs. An incognito tab's record is a placeholder: its live page or start address answers, as in its own strip.
    func mirrorItems(hiding hidden: Set<String>) -> [StripTabItem] {
        services.tabMirrors[paneKey].compactMap { id in
            guard !hidden.contains(id), let (tab, incognito) = liveMirror(id) else { return nil }
            let page = services.cache.existingBrowser(id)?.tab.state
            var item = StripTabItem(id: StripTabID(id), title: page?.title.flatMap { $0.isEmpty ? nil : $0 } ?? (tab.titleText.isEmpty ? nil : tab.titleText)
                ?? page?.url?.host() ?? Strings.untitledBrowser, subtitle: page?.url?.absoluteString ?? tab.url, icon: .browser)
            if incognito, case let live = services.cache.incognitoDisplay(tab) { (item.title, item.subtitle) = (live.title ?? Strings.untitledBrowser, live.url.flatMap { BrowserNewTabPage.isNewTabPage($0) ? nil : $0 }) }
            item.isDormant = services.cache.dormantTabs.contains(id)
            browserIcon(key: id, recordFavicon: incognito ? nil : tab.faviconURL, recordURL: tab.url, known: (tab, incognito)).apply(to: &item)
            return item
        }
    }

    /// The page of mirrored tab `key`, made or woken like its own pane would; nil for any other key.
    /// A mirror yields while another pane draws the page on screen (its own pane, or another
    /// window's mirror): one view draws in one place, and taking it back and forth would blank one
    /// pane and move the page view each frame. It shows the page again on its next show once that
    /// pane stops drawing it (its workspace parked).
    func mirroredContent(for key: String) -> TabContent? {
        guard services.tabMirrors.mirrors(key, in: paneKey), let tab = liveMirror(key)?.tab else { return nil }
        if let owner = services.cache.presenter(of: key), owner !== self, services.cache.isRendering(key) { return nil }
        return services.cache.browser(for: tab).map(TabContent.browser)
    }
}
