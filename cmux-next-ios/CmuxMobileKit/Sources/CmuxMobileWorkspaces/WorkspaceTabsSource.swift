#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileTransport
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

private let tabsLog = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Drives one workspace's `TabsView`: the workspace's tabs (agent chats,
/// terminals, browsers) as TabsKit tabs, opening on the tab the open asked for, else
/// the tab left on screen in this workspace in this launch, else the active tab of the
/// leftmost, topmost pane of the Mac's layout (`AppStore.openingTab`). Every activation
/// is remembered (`AppStore.noteOpened`), so going back in, or a relaunch, restores the
/// tab on screen.
@MainActor
@Observable
public final class WorkspaceTabsSource: TabsDataSource {
    /// Schedules work for the next main-actor turn. Tests inject a queue so
    /// they can drain the exact deferred callback instead of guessing at
    /// scheduler order with an unrelated task.
    typealias MainActorEnqueuer = @MainActor (_ work: @escaping @MainActor () -> Void) -> Void

    public let workspaceID: String
    /// The tab chosen on this screen. When it disappears (a new workspace
    /// whose placeholder tab became the Mac's real tab), the active tab
    /// falls back to the workspace's opening tab.
    var selectedTabID: String? {
        // Every path that changes the active tab while the grid shows (a tap, the active
        // tab closed there, a Mac publish dropping it): the new one holds its frame too.
        didSet { if freezesStreams, selectedTabID != oldValue { freezeStreams(true) } }
    }
    /// From the published tabs (`tabs`), not the workspace: a Mac publish
    /// that changes nothing the kit shows does not re-run the tabs screen.
    /// Read from every listed tab, not the overview's filtered `tabs`: a tab the filter hides can
    /// still be the one on screen (it opened from a notification or Search).
    public var activeTabID: String? {
        flushStale()
        if let selectedTabID, listedTabs.contains(where: { $0.id == selectedTabID }) { return selectedTabID }
        return openingTabID
    }
    /// The workspace's opening tab as of the last `refreshTabs()`.
    private var openingTabID: String?
    /// The selected tab as last published, and where: kept on screen through a Mac publish that
    /// leaves it out (WorkspaceTabsSource+StickySelection.swift).
    @ObservationIgnored var heldTab: (tab: WorkspaceTab, index: Int)?
    /// The hold's clock: runs only while the Mac link is up; done means the tab is gone for good.
    @ObservationIgnored var heldGraceTask: Task<Void, Never>?
    @ObservationIgnored var heldGraceDone = false
    /// Tabs this screen itself removed (closed, moved, archived, closed by the Mac's group close):
    /// never held.
    @ObservationIgnored var removedHere: Set<String> = []
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let terminal: any TerminalTabContent
    @ObservationIgnored let sessions: AgentSessionDirectory
    /// Opens and closes tabs on the workspace's Mac (nil: nothing to open them on).
    @ObservationIgnored let creator: WorkspaceCreator?
    /// The grid's own timers sleep on this (tests advance a test clock).
    @ObservationIgnored let clock: any Clock<Duration>
    /// Leaves the workspace (back to the list).
    @ObservationIgnored public var exit: @MainActor () -> Void = {}
    @ObservationIgnored var surfaces: [String: AgentChatSurface] = [:]
    /// Each chat tab's composer draft, kept across rebuilds and launches (nil: not kept).
    @ObservationIgnored var drafts: ComposerDraftStore? = .shared
    /// Where the person was, kept across launches: a chat tab opens at its kept reading place
    /// and keeps it as they read (nil: not kept).
    @ObservationIgnored var lastPlace: LastPlaceMemory? = .shared
    /// Toggle Terminal and Chat (WorkspaceTabsSource+TerminalChat.swift): the face each paired tab
    /// shows, once the person chose one (else Rust's default).
    var chosenFaces: [String: TabFace] = [:]
    /// Tab groups this phone's own edit (Ungroup, Close, Remove) emptied: their page goes at once,
    /// not after the reconnect grace (`groupStaysGone`).
    @ObservationIgnored var groupsEmptiedHere: Set<String> = []
    /// The View Only chat this phone had the Mac open for a terminal's session (`macID|harness|session`).
    var openedTerminalChats: [String: String] = [:]
    /// Macs whose acpmux makes no View Only chat for a phone (`remote.adopt_refused`): asked once.
    var terminalChatRefusingMacs: Set<String> = []
    @ObservationIgnored var openingTerminalChats: Set<String> = []
    /// Settings → Terminal → Terminal and Chat Toggle (off by default); tests set it.
    @ObservationIgnored var terminalChatToggleOn: @MainActor () -> Bool = { CmuxMobilePreferences.terminalChatToggle() }
    /// Created with their tabs (never during a view update); each model is
    /// itself observable, so toolbar state follows the page.
    /// Maximum live local browser tab models held per workspace.
    static let browserModelCap = 8
    @ObservationIgnored private var browsers: [String: BrowserTabModel] = [:]
    @ObservationIgnored private var browserUseOrder: [String: UInt64] = [:]
    @ObservationIgnored private var browserClock: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var browserMemoryObserver: NSObjectProtocol?
    var liveBrowserCount: Int { browsers.count }
    @ObservationIgnored private let enqueueMainActor: MainActorEnqueuer
    /// Streamed browser tabs while linked to a Mac.
    @ObservationIgnored let streamed: StreamedBrowserDirectory
    /// Browser tabs this iPhone shows itself instead of the Mac's page (Open on iPhone).
    @ObservationIgnored let native: NativeBrowserTabs
    /// The chrome insets the pages were last laid out with, for cards.
    @ObservationIgnored private var lastInsets = EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)
    /// The page size (`rememberPageSize`): observed, so the cards follow a rotation.
    var pageHeight: CGFloat = 874
    var pageWidth: CGFloat = 402
    /// A workspace created on this phone opens its first tab ready to type.
    /// Kept while the Mac creates it, since the placeholder tab becomes the
    /// Mac's real tab (a new page) once it confirms.
    @ObservationIgnored private(set) var focusOnOpen = false
    /// The screen appeared (`opened()`): a tab requested after that replaces a tab that
    /// vanished (a new workspace's first tab, once the Mac creates it; `refreshTabs`).
    @ObservationIgnored private var hasAppeared = false

    public convenience init(store: AppStore, workspaceID: String, terminal: any TerminalTabContent = PlaceholderTerminalTabContent(),
                            sessions: AgentSessionDirectory = .shared, creator: WorkspaceCreator? = nil,
                            native: NativeBrowserTabs = .shared, streamed: StreamedBrowserDirectory = .shared,
                            clock: any Clock<Duration> = ContinuousClock()) {
        self.init(store: store, workspaceID: workspaceID, terminal: terminal, sessions: sessions, creator: creator,
                  native: native, streamed: streamed, clock: clock,
                  enqueueMainActor: { work in Task { @MainActor in work() } })
    }

    init(store: AppStore, workspaceID: String, terminal: any TerminalTabContent = PlaceholderTerminalTabContent(),
         sessions: AgentSessionDirectory = .shared, creator: WorkspaceCreator? = nil,
         native: NativeBrowserTabs = .shared, streamed: StreamedBrowserDirectory = .shared,
         clock: any Clock<Duration> = ContinuousClock(),
         enqueueMainActor: @escaping MainActorEnqueuer) {
        self.store = store
        self.clock = clock
        self.enqueueMainActor = enqueueMainActor
        self.native = native
        self.streamed = streamed
        self.creator = creator
        self.workspaceID = workspaceID
        self.terminal = terminal
        self.sessions = sessions
        // Reads only. SwiftUI builds a screen's source while it updates the
        // view graph (a navigation destination re-runs on every change it
        // read), so a write here notifies the update that is running and it
        // re-runs forever: the workspace hang of verify/e2e-matrix.md #4.
        // The writes (remember the tab, consume the focus request) wait for
        // `opened()`, which the screen calls when it appears.
        if let workspace = store.workspace(id: workspaceID), let tab = store.openingTab(for: workspace) {
            selectedTabID = tab.id
            // The tab the person was on, missing from a list the Mac sent while its link came back
            // (a lag, a redial, a refresh): this screen stays on it, shows the opening tab only
            // until it is listed again, and never takes the stand-in as the person's choice (Leo,
            // 2026-11-21: "it brought me out of the terminal tab and into a browser tab").
            if let chosen = store.chosenTab(for: workspace), !workspace.tabs.contains(where: { $0.id == chosen }) {
                selectedTabID = chosen
            }
        }
        focusOnOpen = store.wantsFocusOnOpen(workspaceID)
        screenSharingTabOpen = Self.screenSharingTabs.contains(workspaceID)
        // Browser tabs get their web view when their page is first shown
        // (`localBrowser`): making one per browser tab here was most of
        // opening a workspace (a WKWebView each).
        // The first list is built here (the screen reads it on its first
        // body); later ones only when an input changes (`refreshTabs`).
        refreshTabs(preparingCards: false)
        Task { @MainActor [weak self] in self?.prepareTerminalCards(self?.workspaceSnapshot?.tabs ?? []) }
        terminal.observeOutput(self) { [weak self] tab, macID in self?.terminalOutput(tab, macID: macID) }
        terminal.useCardPictures(snapshots)
        browserMemoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.trimInactiveBrowsers() }
        }
    }

    deinit {
        if let browserMemoryObserver {
            NotificationCenter.default.removeObserver(browserMemoryObserver)
        }
    }

    public var workspace: Workspace? { store.workspace(id: workspaceID) }

    /// The screen appeared (an action, outside any view update): remembers
    /// the opening tab and consumes this workspace's focus request. `init`
    /// already armed `focusOnOpen` from it; a page that appeared first may
    /// have used it, so this only consumes (re-arming would raise the
    /// keyboard on the next page shown).
    public func opened() {
        hasAppeared = true
        // Only a listed choice is remembered: a stand-in shown while the chosen tab is missing
        // (a partial list after a lag) would replace it for good.
        if let selectedTabID, selectedTabID != Self.screenSharingTabID, isListed(selectedTabID) {
            store.noteOpened(tabID: selectedTabID, in: workspaceID)
        }
        // `init` already opened on the requested tab: the next open starts where this screen is left.
        store.takeRequestedTab(workspaceID)
        _ = store.takeFocusOnOpen(workspaceID)
    }

    var macName: String {
        // The listed copy: read in bodies, it must not observe every Mac publish.
        guard let macID = workspaceSnapshot?.macID else { return "Mac" }
        return store.teams.flatMap(\.macs).first { $0.id == macID }?.name ?? "Mac"
    }

    /// The tab as last listed (`refreshTabs`): a body that reads it
    /// observes that one tab, not the whole store.
    func workspaceTab(_ id: String) -> WorkspaceTab? {
        flushStale()
        return entries[id]?.tab
    }

    // MARK: Tabs

    /// The tabs as the kit shows them. Stored, and replaced only when a
    /// field the kit shows changes: a streamed token, a load progress tick
    /// that leaves the title alone or a Mac publish of another workspace
    /// re-runs nothing. Each tab's live inputs (a chat's title, a page's
    /// title and progress, a terminal's status) are observed per tab, so a
    /// change rebuilds that one tab (`refreshTab`); the workspace's own
    /// list (tabs added, closed, renamed, moved) rebuilds the list
    /// (`refreshTabs`). A change marks the list (or the tab) stale at once
    /// and the next read rebuilds it, so code that changes the store and
    /// reads the tabs in the same turn sees the change; otherwise the
    /// rebuild runs on the next turn.
    ///
    /// The overview's pane filter (`PaneFilterSetting`, Rust's `pane_filter_apply`) applies here, so
    /// the grid, its zoom, the toolbar's swipe between tabs and Close All all see the same tabs.
    /// The tab on screen always shows. Every listed tab stays reachable from Search and the Panes page.
    public var tabs: [TabsKitTab] {
        flushStale()
        return shownTabs().tabs
    }
    /// Every tab the workspace lists, before the pane filter.
    var allTabs: [TabsKitTab] {
        flushStale()
        return listedTabs
    }
    /// What the pane filter hides now (the header's "3 of 7").
    public var paneFilterResult: PaneFilterResult {
        flushStale()
        return shownTabs().result
    }

    /// The overview's More menu owns the pane filter so the workspace title keeps its center.
    public func overviewMenuContent() -> AnyView {
        AnyView(PaneFilterControl.MenuContent(setting: paneFilter, result: paneFilterResult))
    }
    private var listedTabs: [TabsKitTab] = [] {
        didSet { listVersion &+= 1 }
    }
    /// The pane filter's choice (shared by every workspace; tests pass their own).
    @ObservationIgnored var paneFilter = PaneFilterSetting.shared
    @ObservationIgnored private var listVersion = 0
    @ObservationIgnored private var shown: (key: ShownKey, tabs: [TabsKitTab], result: PaneFilterResult)?
    private struct ShownKey: Equatable {
        var listVersion: Int
        var active: String?
        var filter: PaneFilter
    }

    /// The filtered list, rebuilt only when the list, the tab on screen or the filter changes:
    /// one linear pass, so its cost per pane stays constant however many the Mac has.
    private func shownTabs() -> (tabs: [TabsKitTab], result: PaneFilterResult) {
        let filter = paneFilter.filter
        let active = activeTabID
        let key = ShownKey(listVersion: listVersion, active: active, filter: filter)
        if let shown, shown.key == key { return (shown.tabs, shown.result) }
        let kinds = listedTabs.map { PaneKind(entries[$0.id]?.tab.kind) }
        let activeIndex = active.flatMap { id in listedTabs.firstIndex { $0.id == id } }.map(UInt32.init)
        let result = paneFilterApply(kinds: kinds, active: activeIndex, filter: filter)
        let tabs = result.filtering ? result.shown.map { listedTabs[Int($0)] } : listedTabs
        shown = (key, tabs, result)
        return (tabs, result)
    }
    /// The workspace's list changed since the last `refreshTabs()` (set synchronously by
    /// the observation, before the rebuild task runs).
    @ObservationIgnored private var listStale = false
    /// Tabs whose live inputs changed since they were built.
    @ObservationIgnored private var staleTabs: Set<String> = []

    /// Rebuilds what a change marked stale (the list, then single tabs).
    private func flushStale() {
        if listStale { refreshTabs() }
        guard !staleTabs.isEmpty else { return }
        let ids = staleTabs
        staleTabs = []
        for id in ids { refreshTab(id) }
    }
    /// The workspace as of the last `refreshTabs()` (not observed): what
    /// cards, pages and menus pass to the chat and terminal stores.
    @ObservationIgnored private(set) var workspaceSnapshot: Workspace?
    /// What pages and cards take from the workspace (its Mac, folder, title,
    /// branch, and its screens for the cards' screen chips): observed, and written only when it changes, so a card re-runs
    /// when its workspace is replaced, not on every Mac publish.
    private var workspaceIdentity: WorkspaceIdentity?
    /// The listed workspace, for page, card and accessory bodies.
    var listedWorkspace: Workspace? {
        flushStale()
        _ = workspaceIdentity
        return workspaceSnapshot
    }

    struct WorkspaceIdentity: Equatable {
        var macID: String
        var title: String
        var directory: String
        var branch: String?
        /// Which tab is on which of the Mac's screens (a card's chip names it).
        var screens: [MacScreen]
    }
    /// Per tab: its model as last listed, for its card and page (`TabEntry`).
    @ObservationIgnored private var entries: [String: TabEntry] = [:]
    /// Per tab: the inputs its kit tab was built from and that tab, so an
    /// unchanged tab is not rebuilt when the list is.
    @ObservationIgnored private var built: [String: (tab: WorkspaceTab, key: WorkspaceKey, kit: TabsKitTab)] = [:]
    /// Bumped by every `refreshTabs()`; an older observation's change is
    /// dropped (a newer refresh observes the same inputs again).
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var tabGenerations: [String: Int] = [:]
    /// Terminal tabs whose card was prepared (`TerminalTabContent.prepareCard`).
    @ObservationIgnored private var preparedCards: Set<String> = []
    /// How many times a tab's kit fields were rebuilt (tests: O(changed)).
    @ObservationIgnored private(set) var kitTabBuilds = 0

    /// What a kit tab reads from its workspace besides the tab itself.
    struct WorkspaceKey: Equatable {
        var macID: String
        var title: String
        var directory: String
    }

    /// One tab's model for its card and page: they read this, not the
    /// workspace, so a Mac publish re-runs only the cards whose tab changed.
    @MainActor
    @Observable
    final class TabEntry {
        var tab: WorkspaceTab
        init(_ tab: WorkspaceTab) { self.tab = tab }
    }

    func entry(_ id: String) -> TabEntry? {
        flushStale()
        return entries[id]
    }

    /// Rebuilds the list from the workspace (observed until it changes).
    // perf-hot: O(changed tabs) per workspace publish tabs-source-refresh
    func refreshTabs(preparingCards: Bool = true) {
        listGeneration += 1
        listStale = false
        let generation = listGeneration
        let (published, opening, linked) = withObservationTracking {
            let workspace = store.workspace(id: workspaceID)
            // The link is read too: the held tab (`holdSelectedTab`) is let go only while it is up.
            return (workspace, workspace.flatMap { store.openingTab(for: $0)?.id },
                    workspace.map { store.macConnection[$0.macID] == .connected } ?? false)
        } onChange: { [weak self] in
            // The store is main-actor isolated: its changes, and so this call, run on main.
            MainActor.assumeIsolated {
                guard let self, self.listGeneration == generation else { return }
                self.listStale = true
            }
            Task { @MainActor [weak self] in
                guard let self, self.listGeneration == generation, self.listStale else { return }
                self.refreshTabs()
            }
        }
        if openingTabID != opening { openingTabID = opening }
        // A request that arrives while the screen is up is taken here only when the tab on screen
        // is gone (a new workspace's placeholder tab became the Mac's real one). Otherwise it is
        // for the next screen of this workspace (a notification or Feed item rebuilds the page),
        // which opens on it and takes it in `opened()`.
        if hasAppeared, let published, let opening, store.requestedTabByWorkspace[published.id] == opening,
           !published.tabs.contains(where: { $0.id == selectedTabID }) {
            selectedTabID = opening
            // Taken outside this rebuild (an action), so the next open starts where this screen is left.
            Task { @MainActor [store] in store.takeRequestedTab(published.id) }
        }
        let workspace = holdSelectedTab(in: published, linked: linked)
        workspaceSnapshot = workspace
        warmSnapshots()
        let identity = workspace.map { WorkspaceIdentity(macID: $0.macID, title: $0.title, directory: $0.directory, branch: $0.branch,
                                                         screens: $0.screens) }
        if workspaceIdentity != identity { workspaceIdentity = identity }
        guard let workspace else {
            if !listedTabs.isEmpty { listedTabs = [] }
            entries = [:]
            built = [:]
            tabGenerations = [:]
            return
        }
        let key = WorkspaceKey(macID: workspace.macID, title: workspace.title, directory: workspace.directory)
        var next: [TabsKitTab] = []
        next.reserveCapacity(workspace.tabs.count)
        for tab in workspace.tabs {
            if let entry = entries[tab.id] {
                if entry.tab != tab { entry.tab = tab }
            } else {
                entries[tab.id] = TabEntry(tab)
            }
            if let old = built[tab.id], old.tab == tab, old.key == key {
                next.append(old.kit)
            } else {
                next.append(trackTab(tab, key: key, in: workspace))
            }
        }
        let open = Set(workspace.tabs.map(\.id))
        for id in entries.keys where !open.contains(id) {
            entries[id] = nil
            built[id] = nil
            tabGenerations[id] = nil
            preparedCards.remove(id)
        }
        for id in Array(browsers.keys) where !open.contains(id) {
            dropLocalBrowser(id)
        }
        // The phone-side Screen Sharing tab (Open as Tab), after the Mac's tabs.
        if isScreenSharingTabListed { next.append(screenSharingKitTab) }
        if next != listedTabs { listedTabs = next }
        if preparingCards { prepareTerminalCards(workspace.tabs) }
    }

    /// Builds one tab's kit fields, observing its live inputs (only).
    private func trackTab(_ tab: WorkspaceTab, key: WorkspaceKey, in workspace: Workspace) -> TabsKitTab {
        let generation = (tabGenerations[tab.id] ?? 0) + 1
        tabGenerations[tab.id] = generation
        kitTabBuilds += 1
        let id = tab.id
        let kit = withObservationTracking {
            kitTab(tab, in: workspace)
        } onChange: { [weak self] in
            // A tab's live inputs (chat, page and terminal models) are main-actor isolated.
            MainActor.assumeIsolated {
                guard let self, self.tabGenerations[id] == generation else { return }
                self.staleTabs.insert(id)
            }
            Task { @MainActor [weak self] in
                guard let self, self.tabGenerations[id] == generation, self.staleTabs.remove(id) != nil else { return }
                self.refreshTab(id)
            }
        }
        built[tab.id] = (tab, key, kit)
        return kit
    }

    /// One tab's live input changed: rebuild that tab, and publish the list
    /// only when what the kit shows of it changed.
    func refreshTab(_ id: String) {
        guard let workspace = workspaceSnapshot, let tab = workspace.tabs.first(where: { $0.id == id }),
              let index = listedTabs.firstIndex(where: { $0.id == id }) else { return }
        let key = WorkspaceKey(macID: workspace.macID, title: workspace.title, directory: workspace.directory)
        let kit = trackTab(tab, key: key, in: workspace)
        if listedTabs[index] != kit { listedTabs[index] = kit }
    }

    /// New terminal tabs' cards get their host before any card shows them
    /// (no host is made in a card's body).
    private func prepareTerminalCards(_ list: [WorkspaceTab]) {
        guard let workspace = workspaceSnapshot else { return }
        for tab in list where tab.kind == .terminal && !preparedCards.contains(tab.id) {
            preparedCards.insert(tab.id)
            terminal.prepareCard(for: tab, in: workspace)
        }
    }

    /// What the Mac can open in this workspace right now, then what it can't
    /// yet with why (a tap says why instead of opening). Every option that
    /// opens becomes a real tab on the Mac. Agent chats are one model-agnostic
    /// entry, as on the Mac (New Agent Chat: its default agent), plus a chooser
    /// for another agent or model.
    public var newTabOptions: [TabsKitNewTabOption] {
        guard let workspace = workspaceSnapshot, let creator else { return [] }
        let kinds = creator.backend.tabKinds(on: workspace.macID)
        var options: [TabsKitNewTabOption] = []
        for kind in kinds {
            options.append(Self.option(kind))
            if case .agent = kind { options.append(Self.chooseAgentOption) }
        }
        // Launch Claude Teams and Launch Codex Teams (the Mac's palette rows): a terminal that
        // runs the team, while this Mac opens terminals for the phone.
        if kinds.contains(where: { if case .terminal = $0 { true } else { false } }), chatsBackend != nil {
            options += AgentTeamsLaunch.allCases.map(Self.teamsOption)
        }
        for (kind, _) in creator.backend.unavailableTabKinds(on: workspace.macID)
        where !kinds.contains(where: { $0.family == kind.family }) {
            var option = Self.option(kind)
            option.id = Self.unavailablePrefix + option.id
            options.append(option)
        }
        if offersScreenSharing { options.append(Self.screenSharingOption) }
        return options
    }

    static let teamsPrefix = "teams:"

    static func teamsOption(_ teams: AgentTeamsLaunch) -> TabsKitNewTabOption {
        TabsKitNewTabOption(id: teamsPrefix + teams.rawValue, title: teams.title, systemImage: teams.systemImage, kind: .terminal)
    }

    /// Signed in with Screen Sharing set up: + offers the Mac's screen. Signed out, an open
    /// Screen Sharing tab is not listed.
    public var offersScreenSharing = false {
        didSet { if offersScreenSharing != oldValue { refreshTabs() } }
    }
    /// Screen Sharing is up (+ › Screen Sharing): the screen shows the account's Macs as a
    /// sheet and connects to this workspace's Mac. It is phone-side; the Mac opens no tab.
    public var showingScreenSharing = false
    /// The sheet's Open as Tab: Screen Sharing as a tab of this workspace, listed after the
    /// Mac's tabs (as the Mac's Mac Screen is a tab). Phone-side, so the Mac lists no such tab
    /// (`openScreenSharingTab`, `closeScreenSharingTab`).
    public internal(set) var screenSharingTabOpen = false
    /// The account's Screen Sharing, for the tab's page (the screen sets it; nil signed out).
    @ObservationIgnored public var screenSharing: ScreenSharingService?
    /// Workspaces whose Screen Sharing tab is open, for this run of the app: leaving the
    /// workspace and coming back keeps the tab.
    static var screenSharingTabs: Set<String> = []
    static let screenSharingOption = TabsKitNewTabOption(id: "screen-sharing", title: "Screen Sharing",
                                                         systemImage: "rectangle.on.rectangle", kind: .web)

    static let unavailablePrefix = "unavailable:"
    /// The Mac's wording for an agent chat (`palette.newAgentChat`).
    static let newAgentChatTitle = "New Agent Chat"
    static let chooseAgentOption = TabsKitNewTabOption(id: "agent-choose", title: "New Agent Chat With…",
                                                       systemImage: "slider.horizontal.3", kind: TabsKitTabKind("agent"))

    static func option(_ kind: NewTabKind) -> TabsKitNewTabOption {
        switch kind {
        case .agent(let start):
            let id = start == .macDefault ? "agent" : "agent:\(start.harness ?? "")|\(start.model ?? "")"
            return TabsKitNewTabOption(id: id, title: newAgentChatTitle, systemImage: "sparkle", kind: TabsKitTabKind("agent"))
        case .terminal:
            return TabsKitNewTabOption(id: "terminal", title: "New Terminal", systemImage: "apple.terminal", kind: .terminal)
        case .browser:
            return TabsKitNewTabOption(id: "browser", title: "New Browser Tab", systemImage: "globe", kind: .web)
        }
    }

    static func kind(of option: TabsKitNewTabOption) -> NewTabKind {
        if option.id == "agent" { return .agentChat }
        if option.id.hasPrefix("agent:") {
            let parts = option.id.dropFirst("agent:".count).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let harness = parts.first.flatMap { $0.isEmpty ? nil : $0 }
            let model = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
            return .agent(AgentChatStart(harness: harness, model: model))
        }
        return option.id == "browser" ? .browser : .terminal
    }

    // MARK: Agent chooser

    /// The agent chooser is up (New Agent Chat With…): the screen shows it as a sheet.
    public var choosingAgent = false

    /// The Mac's agents for the chooser.
    public func agentCatalog() async throws -> AgentCatalog {
        guard let workspace, let creator else { throw WorkspaceCreationError("Connect to \(macName) first.") }
        return try await creator.backend.agentCatalog(on: workspace.macID)
    }

    /// The chooser's Start Chat: a chat with that agent and model.
    public func startAgentChat(_ start: AgentChatStart) {
        choosingAgent = false
        beginTab(Self.option(.agent(start)))
    }

    public func titleAction(for kitTab: TabsKitTab) -> TabsKitMenuItem? {
        guard let workspace, let tab = workspaceTab(kitTab.id), tab.kind == .terminal,
              !showsChatFace(tab, in: workspace),
              let action = terminal.titleAction(for: tab, in: workspace) else { return nil }
        return TabsKitMenuItem(id: "terminal.fitToPhone", title: action.title, systemImage: action.systemImage,
                               isEnabled: action.isEnabled, isSelected: action.isSelected, action: action.perform)
    }

    /// On half of a Claude Code or Codex pair, with the toggle setting on (default off), Show Chat /
    /// Show Terminal (`terminalChatTitleAction`) sits beside Fit to Phone, which keeps the capsule's end.
    public func titleActions(for kitTab: TabsKitTab) -> [TabsKitMenuItem] {
        guard let workspace, let tab = workspaceTab(kitTab.id) else { return [] }
        return [terminalChatTitleAction(tab, in: workspace), titleAction(for: kitTab)].compactMap { $0 }
    }

    func kitTab(_ tab: WorkspaceTab, in workspace: Workspace) -> TabsKitTab {
        switch tab.kind {
        case .agent:
            // A new session takes its title from the agent, or its first prompt, after a turn.
            let session = AgentSessionDirectory.shared.existingStore(id: tab.id, macID: workspace.macID)?.displayTitle ?? tab.subtitle ?? tab.title
            return TabsKitTab(
                id: tab.id, kind: TabsKitTabKind("agent"), title: session, subtitle: "\(tab.title) · \(workspace.title)",
                systemImage: tab.isPinned ? "pin.fill" : "sparkle",
                address: .title(session, subtitle: "\(tab.title) · \(workspace.title)"),
                // Back leaves the workspace: the tab has no history of its own.
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu]
            )
        case .terminal:
            let directory = tab.subtitle ?? workspace.directory
            // "Reattaching…" replaces the directory in the pill only after a slow reattach (P5).
            let status = terminal.statusSubtitle(for: tab)
            return TabsKitTab(
                id: tab.id, kind: .terminal, title: tab.title, subtitle: directory,
                systemImage: tab.isPinned ? "pin.fill" : "apple.terminal",
                address: .title(tab.title, subtitle: status ?? directory, monospaced: status == nil),
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu],
                statusBarStyle: .lightContent
            )
        case .browser:
            let isNative = native.isNative(tab: tab.id, macID: workspace.macID)
            let model: (any BrowserTabState)? = isNative
                ? native.existingModel(tab: tab.id, macID: workspace.macID)
                : (streamed.model(tab: tab.id, url: tab.url, macID: workspace.macID) ?? browsers[tab.id])
            // A new tab's about:blank is no address: the field reads "Search or enter website",
            // never "about:blank" (VoiceOver read it after a navigation, parity finding 4).
            let url = (model?.url ?? (isNative ? native.savedURL(tab: tab.id, macID: workspace.macID) : nil) ?? tab.url)
                .flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            // Safari's short label: the host, or a local file's name (a file: URL has no host,
            // and its full path overflowed the collapsed pill).
            let host = url.map(TabsKitAddress.displayLabel(for:)) ?? ""
            return TabsKitTab(
                id: tab.id, kind: .web, title: Self.browserTitle(model?.title, fallback: tab.title, url: url, label: host),
                subtitle: host, systemImage: tab.isPinned ? "pin.fill" : "globe",
                address: url == nil ? .placeholder("Search or enter website") : .url(display: host, editingText: url?.absoluteString ?? ""),
                // Back walks the page history first, then leaves the workspace.
                navigation: TabsKitNavigationState(canGoBack: true, canGoForward: model?.canGoForward ?? false,
                                                   isLoading: model?.isLoading ?? false, progress: model?.progress ?? 1,
                                                   canGoBackInPage: model?.canGoBack ?? false),
                features: .web
            )
        case .simulator:
            // A Mac phone tab: no address or page history; Back leaves the workspace.
            return TabsKitTab(
                id: tab.id, kind: .web, title: tab.title, subtitle: "Simulator",
                systemImage: tab.isPinned ? "pin.fill" : "iphone",
                address: .title(tab.title, subtitle: "Simulator on \(macName)"),
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu],
                statusBarStyle: .lightContent
            )
        }
    }

    /// A page without its own title shows the short label, never the raw URL
    /// (a file page's title is its whole path).
    static func browserTitle(_ pageTitle: String?, fallback: String, url: URL?, label: String) -> String {
        let title = pageTitle.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        guard let url, !label.isEmpty else { return title }
        let raw = [url.absoluteString, url.absoluteString.removingPercentEncoding ?? url.absoluteString, url.path]
        return title.isEmpty || raw.contains(title) ? label : title
    }

    public func activate(_ id: TabsKitTab.ID) {
        if id == Self.screenSharingTabID {
            guard isScreenSharingTabListed else { return }
            selectedTabID = id
            CmuxMobileTheme.standard.haptics.selection()
            return
        }
        // A tab just added to the store is listed on the next refresh: list it now.
        if workspaceTab(id) == nil { refreshTabs() }
        guard workspaceTab(id) != nil else { return }
        // verify/e2e: the touch that switches tabs (the rig's tab_switch t0).
        ConnectTimeline.shared.event("tab_activate", detail: id)
        if id != activeTabID { keepLastKnownPicture(of: activeTabID, when: .leftForTab) }
        noteRecent(id)
        selectedTabID = id
        store.noteOpened(tabID: id, in: workspaceID)
        if heldTranscriptTab != nil { holdActiveTranscript(true) }
        CmuxMobileTheme.standard.haptics.selection()
    }

    /// Closes the tab on the Mac, then here. TabsKit keeps the card hidden
    /// meanwhile; a refusal returns false, so the card comes back, with a
    /// notice.
    /// A close waiting for the person to confirm it (a program is running in
    /// the tab, Codex QA F9). The screen shows the dialog.
    public private(set) var pendingClose: PendingClose?

    public struct PendingClose: Identifiable {
        public let id = UUID()
        public let title: String
        /// Filled in when the Mac answers a pending question (D7).
        public internal(set) var message: String
        fileprivate let resume: CheckedContinuation<Bool, Never>
    }

    /// The person answered the close dialog.
    public func resolvePendingClose(_ close: Bool) {
        guard let pending = pendingClose else { return }
        pendingClose = nil
        pending.resume.resume(returning: close)
    }

    public func close(_ id: TabsKitTab.ID) async -> Bool {
        if id == Self.screenSharingTabID {
            closeScreenSharingTab()
            return true
        }
        guard let workspace, let tab = workspace.tabs.first(where: { $0.id == id }) else { return true }
        // A working agent or a program running in the tab: a phone close ends
        // its terminal with no way back. Ask first, exactly as the Mac's tab
        // close does (TabCloseGuard), from the Mac's own process state.
        // One trace per Close Tab (PhoneTrace): its question's read and the close, against the
        // one round trip a close needs.
        return (try? await PhoneTrace.action("close-tab", floorRoundTrips: 1) {
            guard await confirmClose([tab], in: workspace) else { return false }
            return await closeConfirmed(tab, in: workspace)
        }) ?? false
    }

    /// The tabs Close Tabs to the Left (`left`) or to the Right closes for `tab`, in order: the
    /// unpinned tabs before or after it in its pane on the Mac (`TabStripModel.closedByCloseToLeft`).
    nonisolated static func closedBySide(of tab: WorkspaceTab, left: Bool, in tabs: [WorkspaceTab]) -> [WorkspaceTab] {
        // Without the Mac's pane ids the phone can't tell panes apart: no side closes then.
        guard let pane = tab.linkIDs?.pane else { return [] }
        let peers = tabs.filter { $0.linkIDs?.pane == pane }
        guard let index = peers.firstIndex(where: { $0.id == tab.id }) else { return [] }
        return (left ? Array(peers[..<index]) : Array(peers[(index + 1)...])).filter { !$0.isPinned }
    }

    /// Close Tabs to the Left / to the Right: one question for all of them when one is doing
    /// work (as Close Tab asks), then each closes on the Mac as Close Tab closes it.
    public func closeSide(of id: TabsKitTab.ID, left: Bool) async {
        guard let workspace, let tab = workspaceTab(id) else { return }
        let closing = Self.closedBySide(of: tab, left: left, in: workspace.tabs)
        guard !closing.isEmpty, await confirmClose(closing, in: workspace) else { return }
        for other in closing {
            guard let current = self.workspace, await closeConfirmed(other, in: current) else { return }
        }
    }

    private func closeConfirmed(_ tab: WorkspaceTab, in workspace: Workspace) async -> Bool {
        let id = tab.id
        guard let creator else {
            show("Connect to \(macName) first.")
            CmuxMobileTheme.standard.haptics.error()
            return false
        }
        // The tab leaves the grid at once, as on the Mac; the Mac's answer only confirms it. A
        // refusal puts it back where it was, still selected if it was.
        let position = store.workspace(id: workspaceID)?.tabs.firstIndex { $0.id == id }
        let wasSelected = selectedTabID == id
        let movesSelection = wasSelected || selectedTabID == nil
        let next = removeTabHere(id)
        // The kit reads `tabs` as soon as this returns (Safari's timing).
        refreshTabs()
        // Only the closed tab moves the choice: one that is only missing for now (a partial
        // list) comes back on screen when it is listed again.
        if movesSelection { selectedTabID = next?.id }
        do {
            try await creator.backend.closeTab(tab, in: workspace)
        } catch {
            removedHere.remove(id)
            if let position { store.insertTab(tab, at: position, in: workspaceID) }
            if wasSelected { selectedTabID = id }
            refreshTabs()
            show(TabNotice(action: .close(title: tab.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
            return false
        }
        dropDraft(id)
        surfaces[id] = nil
        dropLocalBrowser(id)
        if let macID = store.workspace(id: workspaceID)?.macID, let key = snapshots.key(macID: macID, tabID: id) {
            snapshots.remove(key)
        }
        streamed.drop(tab: id, macID: store.workspace(id: workspaceID)?.macID)
        native.drop(tab: id, macID: store.workspace(id: workspaceID)?.macID)
        if movesSelection, let next { store.noteOpened(tabID: next.id, in: workspaceID) }
        if heldTranscriptTab != nil { holdActiveTranscript(true) }
        return true
    }

    /// Whether closing `tabs` may go ahead: at once when no closing terminal
    /// is doing work, else after the person confirms the Mac's question
    /// ("Close “name”?" / "Still running: sleep."). A newer close question
    /// cancels an older one that is still shown.
    func confirmClose(_ tabs: [WorkspaceTab], in workspace: Workspace) async -> Bool {
        let guardrail = TabCloseGuard()
        let asked = guardrail.terminalsToAsk(tabs)
        let hasAgent = tabs.contains { guardrail.workingAgent($0) != nil }
        guard hasAgent || !asked.isEmpty else { return true }
        // The grid read the programs when it opened (D7): a busy tab asks at once.
        let plan = TabClosePromptPlan(closing: tabs, cached: hasAgent ? nil : programCache.programs(of: asked.map(\.id), now: Self.uptime))
        guard !hasAgent, let creator else {
            guard let prompt = plan.immediate else { return true }
            return await ask(prompt, title: prompt.title, updatedBy: nil, plan: plan)
        }
        let fetch = Task { @MainActor [weak self] in
            let programs = await creator.backend.runningPrograms(of: asked, in: workspace)
            if asked.count == 1 { self?.programCache.record(tabID: asked[0].id, programs: programs, at: Self.uptime) }
            return programs
        }
        if let prompt = plan.immediate {
            return await ask(prompt, title: prompt.title, updatedBy: fetch, plan: plan)
        }
        // Nothing known: the Mac answers first when it is quick; otherwise the
        // question shows at once as pending and the answer fills it in.
        let quick: [String]? = await withTaskGroup(of: [String]?.self) { group in
            group.addTask { await fetch.value }
            group.addTask {
                try? await Task.sleep(for: TabClosePromptPlan.pendingAfter)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if let quick {
            switch plan.afterReply(programs: quick) {
            case .close: return true
            case .ask(let prompt): return await ask(prompt, title: prompt.title, updatedBy: nil, plan: plan)
            }
        }
        return await ask(plan.pending, title: plan.pending.title, updatedBy: fetch, plan: plan)
    }

    /// Shows the close question; with `updatedBy`, the Mac's answer replaces
    /// its message, or closes the tab when a pending question learns the
    /// shell is idle (`TabClosePromptPlan.afterReply`).
    private func ask(_ prompt: TabCloseGuard.Prompt, title: String, updatedBy fetch: Task<[String], Never>?,
                     plan: TabClosePromptPlan) async -> Bool {
        resolvePendingClose(false)
        return await withCheckedContinuation { continuation in
            let pending = PendingClose(title: title, message: prompt.message, resume: continuation)
            pendingClose = pending
            guard let fetch else { return }
            let id = pending.id
            Task { @MainActor [weak self] in
                let programs = await fetch.value
                guard let self, self.pendingClose?.id == id else { return }
                switch plan.afterReply(programs: programs) {
                case .ask(let answer):
                    if self.pendingClose?.message != answer.message { self.pendingClose?.message = answer.message }
                case .close:
                    self.resolvePendingClose(true)
                }
            }
        }
    }

    /// Programs per terminal tab, read when the grid opens and again after
    /// the Mac says a terminal drew output (D7).
    @ObservationIgnored private var programCache = TabProgramCache()
    @ObservationIgnored private var programPrefetch: Task<Void, Never>?
    /// Terminals whose programs are read again (they drew output since their read).
    @ObservationIgnored private var programsToRead: Set<String> = []
    /// At most this often the grid reads a busy terminal's programs again.
    static let programPrefetchInterval: Duration = .milliseconds(2500)
    static var uptime: Double { ProcessInfo.processInfo.systemUptime }
    /// The app is in the foreground (`sceneActiveChanged`).
    @ObservationIgnored private var sceneActive = true
    /// Whether the grid shows to a person (and so may ask the Mac anything).
    private var gridLive: Bool { gridShown && sceneActive }

    /// The grid shows: its terminals' foreground programs are read now (one
    /// bounded `process-info` per terminal), and after that only a terminal
    /// the Mac says drew output (`terminalOutput`): a program starts or ends
    /// with output (its command echoed, the next prompt). The close itself
    /// always asks the Mac; the cache only lets a busy tab ask at once. An
    /// idle grid asked 8 terminals every 2.5 s before (Leo 2026-11-14).
    private func prefetchPrograms(_ visible: Bool) {
        programPrefetch?.cancel()
        programPrefetch = nil
        programsToRead = []
        guard visible, sceneActive, let workspace else { return }
        programsToRead = Set(TabCloseGuard().terminalsToAsk(workspace.tabs).map(\.id))
        readPrograms(after: nil)
    }

    /// The Mac said `tabID` (nil: any terminal of `macID`) drew output.
    private func terminalOutput(_ tabID: String?, macID: String) {
        guard let workspace = workspaceSnapshot, workspace.macID == macID else { return }
        let asked = TabCloseGuard().terminalsToAsk(workspace.tabs).map(\.id)
        let changed = tabID.map { id in asked.filter { $0 == id } } ?? asked
        guard !changed.isEmpty else { return }
        for id in changed { programCache.outputSince(tabID: id) }
        guard gridLive else { return }
        programsToRead.formUnion(changed)
        readPrograms(after: Self.programPrefetchInterval)
    }

    /// Reads the programs of `programsToRead` (after `delay`, so a streaming
    /// terminal is read at most once per interval), then stops.
    private func readPrograms(after delay: Duration?) {
        guard programPrefetch == nil, !programsToRead.isEmpty, let creator else { return }
        programPrefetch = Task { @MainActor [weak self] in
            if let delay, let clock = self?.clock { try? await clock.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            await self.prefetchProgramsOnce(creator)
            guard !Task.isCancelled else { return }
            self.programPrefetch = nil
            // Output while reading: once more, an interval later.
            self.readPrograms(after: Self.programPrefetchInterval)
        }
    }

    private func prefetchProgramsOnce(_ creator: WorkspaceCreator) async {
        guard let workspace else { return }
        let backend = creator.backend
        for tab in TabCloseGuard().terminalsToAsk(workspace.tabs) where programsToRead.contains(tab.id) {
            guard !Task.isCancelled else { return }
            programsToRead.remove(tab.id)
            let programs = await backend.runningPrograms(of: [tab], in: workspace)
            programCache.record(tabID: tab.id, programs: programs, at: Self.uptime)
            // Output during the read: the answer may be older than it (read again).
            if programsToRead.contains(tab.id) { programCache.outputSince(tabID: tab.id) }
        }
        // Tabs no longer listed are not read.
        let listed = Set(TabCloseGuard().terminalsToAsk(self.workspace?.tabs ?? []).map(\.id))
        programsToRead.formIntersection(listed)
    }

    /// The workspace's toast (a tab that could not be opened or closed): one short line
    /// (`TabNotice`). `WorkspaceScreen` draws it as a `cmuxMobileDismissibleToast` above the
    /// bottom chrome; it clears after `ToastDismissal.lifetime(for:)`, on a swipe or on a tap.
    public private(set) var toastText: String?
    /// TabsKit's own toast is never used: it draws at the top, over the title and Back
    /// (upstream request U6), so the kit always sees no notice.
    public var notice: String? { nil }
    public func clearNotice() { toastText = nil }

    func show(_ text: String) {
        toastText = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: ToastDismissal.lifetime(for: text))
            if self?.toastText == text { withAnimation(.default.unlessReduceMotion) { self?.clearNotice() } }
        }
    }

    #if DEBUG
    /// `-cmux-mobile-toast-demo`: the live report's refusal as a toast that stays until dismissed
    /// (placement and gesture captures).
    func showDemoToast() {
        toastText = TabNotice(action: .open(optionTitle: "New Claude Chat"), macName: macName,
                              reason: "cwd is refused: a remote WebSocket connection may use only a known project or a configured webRoots folder").text
    }
    #endif

    /// The short line in the toast; the Mac's reason goes to the log only.
    private func show(_ notice: TabNotice) {
        tabsLog.error("tab request refused on \(self.macName, privacy: .public): \(notice.detail, privacy: .public)")
        show(notice.text)
    }

    /// "this Mac" / "your Mac" in a phone-written line, as the Mac's name.
    func named(_ text: String) -> String {
        text.replacingOccurrences(of: "your Mac", with: macName).replacingOccurrences(of: "this Mac", with: macName)
    }

    /// A kind the Mac can't open yet: say why, in the Mac's name.
    private func showUnavailable(_ option: TabsKitNewTabOption) {
        let kind = Self.kind(of: TabsKitNewTabOption(id: String(option.id.dropFirst(Self.unavailablePrefix.count)),
                                                     title: option.title, systemImage: option.systemImage, kind: option.kind))
        guard let workspace, let creator,
              let reason = creator.backend.unavailableTabKinds(on: workspace.macID).first(where: { $0.kind.family == kind.family })?.reason
        else {
            show("\(option.title) isn't available on \(macName) right now.")
            return
        }
        show(named(reason))
        CmuxMobileTheme.standard.haptics.error()
    }

    /// Opens the tab on the Mac and activates it once the Mac lists it (so a
    /// terminal attaches at once and a chat is bound to its session). A
    /// refusal shows as a notice; nothing phone-only is ever added.
    ///
    /// TabsKit puts a placeholder card in the grid while `createTab` is running and
    /// reflows the grid around it (upstream request U7). So `createTab` returns at once
    /// with no tab, and the request runs here: the grid keeps its cards until the Mac
    /// lists the new tab, the workspace screen shows "Opening…" meanwhile
    /// (`pendingTabTitle`), and a refusal leaves the grid exactly as it was. Once the Mac
    /// lists the tab it becomes active and `openedTab` asks the screen to open it.
    public func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? {
        beginTab(option)
    }

    @discardableResult
    private func beginTab(_ option: TabsKitNewTabOption) -> TabsKitTab.ID? {
        if option.id == Self.chooseAgentOption.id {
            choosingAgent = true
            return nil
        }
        if option.id == Self.screenSharingOption.id {
            // Its tab already open: show it, never a second Screen Sharing over it.
            if isScreenSharingTabListed { openScreenSharingTab() } else { showingScreenSharing = true }
            return nil
        }
        if option.id.hasPrefix(Self.unavailablePrefix) {
            showUnavailable(option)
            return nil
        }
        if option.id.hasPrefix(Self.teamsPrefix),
           let teams = AgentTeamsLaunch(rawValue: String(option.id.dropFirst(Self.teamsPrefix.count))) {
            Task { await launchAgentTeams(teams) }
            return nil
        }
        // One tab at a time. The same option again is a second tap on what is already opening
        // (its "Opening…" shows); another one opens right after the pending tab, instead of
        // asking the person to pick it again (a question with only one answer).
        if let pending = pendingTabTitle {
            tabsLog.info("tab request \(option.id, privacy: .public) while \(pending, privacy: .public) is opening")
            guard pending != option.title else { return nil }
            Task { @MainActor [weak self] in
                guard let self, await self.waitForPendingTab() else { return }
                self.beginTab(option)
            }
            return nil
        }
        tabsLog.info("tab request \(option.id, privacy: .public) on \(self.macName, privacy: .public)")
        pendingTabTitle = option.title
        Task { @MainActor [weak self] in
            guard let self else { return }
            let id = await self.requestTab(option)
            self.pendingTabTitle = nil
            if let id { self.openedTab = id }
        }
        return nil
    }

    /// The new-tab option being created on the Mac ("New Claude Chat"), or nil.
    public internal(set) var pendingTabTitle: String?

    /// How long a tab request waits for the tab being opened before it gives up: past this the
    /// open is stuck (the Mac's own tab request answers well within it).
    static let pendingTabPatience: Duration = .seconds(30)

    /// Waits until no tab is opening (`pendingTabTitle` is nil), at most ``pendingTabPatience``,
    /// so a second tab request opens right after the first instead of asking the person to try
    /// again. True when the way is clear; on false the notice says the request did not open.
    /// The caller sets `pendingTabTitle` before its next suspension point, so two waiters
    /// never both go ahead.
    func waitForPendingTab() async -> Bool {
        guard pendingTabTitle != nil else { return true }
        let deadline = ContinuousClock.now + Self.pendingTabPatience
        while let pending = pendingTabTitle {
            let left = deadline - ContinuousClock.now
            var cleared = false
            if left > .zero {
                cleared = await BoundedWait(left).run { @MainActor [weak self] in
                    // No strong reference across the wait: a source closed meanwhile goes away.
                    await BoundedWait.observing { self?.pendingTabTitle != nil }
                }
            }
            if !cleared, pendingTabTitle != nil {
                show("\(pending) is still opening, so this one didn't open.")
                return false
            }
        }
        return true
    }
    /// A tab the Mac just created and this phone made active: the screen leaves the
    /// grid for it, then clears this.
    public var openedTab: TabsKitTab.ID?

    /// Asks the Mac for the tab and waits for it. Nothing is added here before the Mac
    /// answers; a refusal shows a toast and changes nothing.
    func requestTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? {
        guard let workspace else {
            show("This workspace is no longer on \(macName).")
            return nil
        }
        guard let creator, !creator.backend.tabKinds(on: workspace.macID).isEmpty else {
            show("Connect to \(macName) first.")
            return nil
        }
        let kind = Self.kind(of: option)
        let tab: WorkspaceTab
        let asked = Self.uptime
        do {
            tab = try await creator.backend.createTab(kind, in: workspace)
            // T-TABS-06 timing: the Mac's create and list (the page's attach
            // and first output follow in the terminal log).
            tabsLog.notice("new tab \(tab.id, privacy: .public) (\(option.id, privacy: .public)) listed by the Mac \(Int((Self.uptime - asked) * 1000), privacy: .public) ms after the pick")
        } catch let error as WorkspaceCreationError where error.isForPerson {
            tabsLog.error("tab request refused on \(self.macName, privacy: .public): \(error.message, privacy: .public)")
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
            return nil
        } catch {
            show(TabNotice(action: .open(optionTitle: option.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
            return nil
        }
        // The mock keeps tabs in its own store; a live Mac's list already has it.
        if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == tab.id }) != true {
            store.appendTab(tab, to: workspaceID)
        }
        let id = tab.id
        if tab.kind == .browser, !streamed.isLive, browsers[id] == nil { _ = storeLocalBrowser(id, url: tab.url) }
        if tab.kind == .browser, streamed.isLive { placeNewBrowserTab(tab, announce: true) }
        refreshTabs()
        // A new chat opens ready to type (SPEC 6.2; ChatGPT, Claude and Grok
        // open a new chat with the keyboard up).
        if tab.kind == .agent { surface(id).composerFocused = true }
        activate(id)
        // A new terminal is the same: a fresh shell's next step is a
        // command, and terminal apps (Blink, Termius, Prompt) raise the
        // keyboard for a new session.
        if tab.kind == .terminal, let workspace = self.workspace { terminal.focusInput(for: tab, in: workspace) }
        return id
    }

    static func message(_ error: any Error) -> String {
        UserFacingError.message(error)
    }

    // MARK: Per-tab state

    /// A page appeared: in a workspace this phone just created, its active
    /// agent chat or terminal opens with the keyboard up.
    func pageAppeared(_ tabID: String) {
        guard focusOnOpen, tabID == activeTabID, let workspace, let tab = workspaceTab(tabID) else { return }
        switch tab.kind {
        case .agent:
            let surface = surface(tabID)
            surface.composerFocused = true
            // The Mac's tab replaced the placeholder's: what the person wrote in the placeholder's
            // composer while the chat was starting (it said "send again in a moment") comes along.
            if !store.isPending(workspaceID), let early = surfaces[Self.placeholderTabID(of: workspaceID)], early !== surface,
               !early.text.isEmpty || !early.attachments.isEmpty {
                if surface.text.isEmpty { surface.text = early.text }
                surface.attachments = early.attachments + surface.attachments
                early.text = ""
                early.attachments = []
            }
            // New Agent Chat from Shortcuts with a prompt: it waits in this new chat's composer,
            // once the Mac made the chat (not the placeholder's page).
            if !store.isPending(workspaceID), surface.text.isEmpty,
               let draft = sessions.takeNewChatDraft(for: workspaceID, resolve: { [store] in store.resolvedWorkspaceID($0) }) {
                surface.text = draft
            }
        case .terminal: if !showsChatFace(tab, in: workspace) { terminal.focusInput(for: tab, in: workspace) }
        case .browser, .simulator: break
        }
        if !store.isPending(workspaceID) { focusOnOpen = false }
    }

    /// The opening tab of a workspace this phone is creating (`WorkspaceCreator.placeholder`).
    nonisolated static func placeholderTabID(of workspaceID: String) -> String { "\(workspaceID)-t1" }

    /// A tab closed or archived: its draft goes with it.
    func dropDraft(_ id: String) {
        guard let drafts, let macID = store.workspace(id: workspaceID)?.macID else { return }
        drafts.clear(ComposerDraftStore.key(macID: macID, tabID: id))
    }

    func surface(_ id: String) -> AgentChatSurface {
        if let surface = surfaces[id] { return surface }
        let surface = AgentChatSurface()
        // The draft outlives the page: a rebuild, a reconnect, the app killed in the background.
        if let drafts, let macID = store.workspace(id: workspaceID)?.macID {
            let key = ComposerDraftStore.key(macID: macID, tabID: id)
            surface.text = drafts.text(for: key) ?? ""
            surface.onTextChange = { [weak drafts] text in drafts?.save(text, for: key) }
        }
        // The reading place of the last run, from the phone's own file (never the network).
        if let lastPlace {
            let workspaceID = workspaceID
            surface.restoreAnchor = lastPlace.readingAnchor(workspaceID: workspaceID, tabID: id)
            surface.onReadingAnchor = { [weak lastPlace] anchor in
                lastPlace?.noteReading(workspaceID: workspaceID, tabID: id, anchor: anchor)
            }
        }
        // `/fork` and an earlier prompt's Edit and Resend open their copy as a tab beside it.
        surface.tabActions = AgentChatTabActions(
            fork: { [weak self] in await self?.fork(id) },
            editAndResend: { [weak self] seq, prompt in await self?.editAndResend(id, through: seq, prompt: prompt) ?? false },
            // The who-else card's session chips: that chat as a tab here, as the Chats list opens one.
            openSession: { [weak self] sessionID, harness, title in
                let chat = AgentChatListing(id: sessionID, title: title, harness: harness, cwd: "", status: "idle", updatedAt: nil, archived: false)
                if let refusal = await self?.openAgentChat(chat) { self?.show(refusal) }
            }
        )
        surfaces[id] = surface
        return surface
    }

    func chatStore(_ tab: WorkspaceTab, _ workspace: Workspace) -> AgentChatStore {
        let existed = sessions.existingStore(id: tab.id, macID: workspace.macID) != nil
        let store = sessions.store(workspace: workspace, tab: tab, macName: macName)
        // The tab's title comes from its chat (`kitTab`): a store made now
        // (often in a page or card body) was not there when the tab was
        // built, so the tab is rebuilt once, after this update.
        if !existed { scheduleTabRefresh(tab.id) }
        return store
    }

    /// Tabs whose title waits for the grid to rest: a title change
    /// republishes the list, which re-runs the grid's body, so cards built
    /// while it scrolls (their chats made then) do not re-run it per card.
    @ObservationIgnored private var heldTabRefreshes: Set<String> = []
    @ObservationIgnored private var gridIdle = false

    func scheduleTabRefresh(_ id: String) {
        if gridShown, !gridIdle {
            heldTabRefreshes.insert(id)
            return
        }
        enqueueMainActor { [weak self] in self?.refreshTab(id) }
    }

    /// The grid rests or was covered: held title changes apply, in one turn.
    private func flushHeldTabRefreshes() {
        guard !heldTabRefreshes.isEmpty else { return }
        let ids = heldTabRefreshes
        heldTabRefreshes = []
        for id in ids { refreshTab(id) }
    }

    /// The tab's streamed page while linked (nil: a local web view, if shown).
    func streamedBrowser(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        streamed.model(tab: tab.id, url: tab.url, macID: listedWorkspace?.macID)
    }

    /// The tab's page: this iPhone's own when the person opened it here, else
    /// streamed from the Mac while linked, else a local web view.
    func browser(_ tab: WorkspaceTab) -> any BrowserTabState {
        let macID = store.workspace(id: workspaceID)?.macID
        if let model = native.model(tab: tab.id, macID: macID) { return model }
        if let model = streamed.model(tab: tab.id, url: tab.url, macID: macID) {
            // The page's links that open a new tab or window open one beside it (the model
            // is kept across screens; the newest screen of its workspace answers).
            let tabID = tab.id
            model.openTab = { [weak self] request in await self?.openLinkTab(request, from: tabID) }
            return model
        }
        return localBrowser(tab)
    }

    /// A page's link that opens a new tab or window (`rb.open_tab`), as the Mac's viewer
    /// opens it: a browser tab beside the page, shown unless the page asked for a
    /// background tab. Returns the new tab's id for the page, nil when none opened.
    func openLinkTab(_ request: RemoteBrowserOpenTab, from tabID: String) async -> String? {
        guard let workspace, let creator, let tab = workspaceTab(tabID) else { return nil }
        guard let url = URL(string: request.url) else {
            show("This link can't open in a new tab.")
            return nil
        }
        tabsLog.info("link tab \(request.disposition.rawValue, privacy: .public) from \(tabID, privacy: .public)")
        let shown = pendingTabTitle == nil && !request.opensInBackground
        if shown { pendingTabTitle = "New Tab" }
        defer { if shown { pendingTabTitle = nil } }
        do {
            let opened = try await creator.backend.openBrowserTab(url, besides: tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            if !streamed.isLive, !request.opensInBackground, browsers[opened.id] == nil { _ = storeLocalBrowser(opened.id, url: opened.url) }
            if streamed.isLive { placeNewBrowserTab(opened, announce: !request.opensInBackground) }
            if request.opensInBackground {
                show("Opened in a new tab.")
            } else {
                activate(opened.id)
                openedTab = opened.id
            }
            return opened.id
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
        } catch {
            show(TabNotice(action: .open(optionTitle: "New Browser Tab"), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
        return nil
    }

    /// A Mac phone tab's simulator, streamed while linked (nil otherwise).
    func simulator(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        streamed.simulatorModel(tab: tab.id, macID: store.workspace(id: workspaceID)?.macID)
    }

    func existingBrowser(_ id: String) -> BrowserTabModel? { browsers[id] }

    func localBrowser(_ tab: WorkspaceTab) -> BrowserTabModel {
        if let model = browsers[tab.id] {
            touchBrowser(tab.id)
            return model
        }
        let model = storeLocalBrowser(tab.id, url: tab.url)
        // Its title and progress feed the tab (`kitTab`), which was built without it.
        scheduleTabRefresh(tab.id)
        return model
    }

    private func touchBrowser(_ id: String) {
        browserClock &+= 1
        browserUseOrder[id] = browserClock
    }

    private func storeLocalBrowser(_ id: String, url: URL?) -> BrowserTabModel {
        let model = BrowserTabModel(url: url)
        browsers[id] = model
        touchBrowser(id)
        enforceBrowserCap(sparing: id)
        return model
    }

    private func dropLocalBrowser(_ id: String) {
        browsers.removeValue(forKey: id)?.tearDown()
        browserUseOrder.removeValue(forKey: id)
    }

    private func enforceBrowserCap(sparing protectedID: String?) {
        while browsers.count > Self.browserModelCap {
            let candidates = browsers.keys.filter { $0 != protectedID && $0 != selectedTabID }
            let pool = candidates.isEmpty ? browsers.keys.filter { $0 != protectedID } : candidates
            guard let victim = pool.min(by: { lhs, rhs in
                let lhsOffscreen = browsers[lhs]?.webView.window == nil
                let rhsOffscreen = browsers[rhs]?.webView.window == nil
                if lhsOffscreen != rhsOffscreen { return lhsOffscreen }
                return (browserUseOrder[lhs] ?? 0) < (browserUseOrder[rhs] ?? 0)
            }) else { break }
            dropLocalBrowser(victim)
        }
    }

    func trimInactiveBrowsers() {
        for (id, model) in Array(browsers) where id != selectedTabID && model.webView.window == nil {
            dropLocalBrowser(id)
        }
    }

    // MARK: Content

    public func content(for kit: TabsKitTab, context: TabsKitContentContext) -> some View {
        WorkspaceTabPage(source: self, tabID: kit.id, context: context)
    }

    public func card(for kit: TabsKitTab) -> some View {
        WorkspaceTabCard(source: self, tabID: kit.id, insets: lastInsets)
            // The layout-shift count: a drawn card must not move or resize while the grid settles.
            // Measured in the grid's visible bounds, so the grid's zoom scale is not a shift; the
            // live page's stand-in and the context-menu preview sit outside the grid and report nothing.
            .layoutShiftTracked("tabcard.\(kit.id)", in: .window)
    }

    /// A card is one accessibility element ("build, tab"), so its split map's
    /// "Pane 1 of 2 in a split" is the card's value, not the badge's own label.
    public func cardAccessibilityValue(for id: TabsKitTab.ID) -> String? {
        guard TabSplitMapBadge.isEnabled, let map = listedWorkspace?.layout?.splitMap(ofTab: id) else { return nil }
        return TabSplitMapBadge.label(map)
    }

    public func accessory(for kit: TabsKitTab, context: TabsKitContentContext) -> some View {
        WorkspaceTabAccessory(source: self, tabID: kit.id, context: context)
    }

    /// A terminal's top bar band is its page's ground (its Mac's theme and wallpaper), never the
    /// kit's black: the page continues up to the screen's top edge under the bar.
    public func topBarGround(for kit: TabsKitTab) -> AnyView? {
        guard kit.kind == .terminal else { return nil }
        return AnyView(TerminalPageGround(macID: workspace?.macID))
    }

    func remember(_ insets: EdgeInsets, pageSize: CGSize) {
        if insets != lastInsets { lastInsets = insets }
        rememberPageSize(pageSize)
    }

    /// The page size pages and cards are laid out at (a page's context, or a card's own
    /// layout size). Cards read it, so a new size draws them again.
    func rememberPageSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if size.height != pageHeight { pageHeight = size.height }
        if size.width != pageWidth { pageWidth = size.width }
    }

    // MARK: Agent cards

    /// Agent cards' turns: they follow their chats only while the grid shows
    /// and is not scrolling (`TabsDataSource.overviewVisibilityChanged`,
    /// `overviewScrollingChanged`); otherwise they keep what they show and
    /// catch up once the grid shows or stops.
    @ObservationIgnored private var cardFeeds: [String: AgentCardFeed] = [:]
    @ObservationIgnored let rasterizer = AgentCardRasterizer()
    /// A grid card's width over the page's (TabsKit's column card, or a
    /// lone tab's larger card): the resolution an agent card's picture is drawn at.
    /// TabsKit's own geometry decides it (`TabsKitOverviewGeometry`), from the tabs the grid
    /// shows (after the pane filter) and its column count: a fixed two-column guess drew an
    /// unfolded screen's three- and four-column cards too large, and a lone card on a wide
    /// page past TabsKit's cap.
    var cardScale: CGFloat {
        let w = max(1, pageWidth)
        let shown = tabs
        let pins = pinnedTabIDs
        let pinned = pins.isEmpty ? 0 : (shown.firstIndex { !pins.contains($0.id) } ?? shown.count)
        return TabsKitOverviewGeometry.cardWidth(pageWidth: w, columns: overviewColumns, cards: shown.count, pinned: pinned) / w
    }
    /// The grid's columns (the page's `overview_columns`, set by `WorkspaceScreen`).
    var overviewColumns = 2
    @ObservationIgnored private var gridShown = false
    @ObservationIgnored private var gridScrolling = false
    /// Cards follow their chats only while the grid rests (settled and still,
    /// `overviewIdleChanged`), never in a scroll or zoom frame.
    var cardsFollowChats: Bool { gridShown && gridIdle && !gridScrolling }
    /// While the grid rests, stale agent cards catch up once per interval.
    static let cardFollowInterval: Duration = .seconds(1)
    @ObservationIgnored private var followTask: Task<Void, Never>?
    /// Times the cards woke to catch up (tests: an idle grid wakes for nothing).
    @ObservationIgnored private(set) var followWakeups = 0

    /// Stale cards catch up one per frame (each re-renders its card), so a
    /// grid that comes to rest with many stale cards never stalls a frame.
    @ObservationIgnored private lazy var catchUpStepper = FrameStepper { [weak self] in self?.catchUpOneCard() ?? false }

    /// The grid comes to rest (true): what changed while it moved catches up
    /// now, one card per frame. After that cards follow their chats only when
    /// one changes (`chatChanged`), never on a timer: an idle grid woke a
    /// display link every second for nothing (Leo 2026-11-14).
    private func followCards(_ on: Bool) {
        followTask?.cancel()
        followTask = nil
        guard on, sceneActive else {
            catchUpStepper.stop()
            return
        }
        catchUpStepper.start()
        if let id = heldTranscriptTab, surfaces[id]?.heldChangePending == true { surfaces[id]?.refreshHeldTranscript() }
    }

    /// A card's chat changed, or the held transcript skipped a change: they
    /// catch up once, `cardFollowInterval` later (every change in between
    /// rides along), so a streaming chat's card is a still at most a second old.
    private func chatChanged() {
        guard cardsFollowChats, sceneActive, followTask == nil else { return }
        followTask = Task { @MainActor [weak self] in
            // A UI refresh cadence for still cards, not synchronization.
            guard let clock = self?.clock else { return }
            try? await clock.sleep(for: WorkspaceTabsSource.cardFollowInterval)
            guard let self, !Task.isCancelled else { return }
            self.followTask = nil
            guard self.cardsFollowChats, self.sceneActive else { return }
            self.followWakeups += 1
            self.catchUpStepper.start()
            if let id = self.heldTranscriptTab, self.surfaces[id]?.heldChangePending == true {
                self.surfaces[id]?.refreshHeldTranscript()
            }
        }
    }

    /// One stale card (nearest the active tab first) catches up; false when none is left.
    private func catchUpOneCard() -> Bool {
        guard cardsFollowChats, let workspace = workspaceSnapshot else { return false }
        let active = workspace.tabs.firstIndex { $0.id == activeTabID } ?? 0
        let next = workspace.tabs.enumerated()
            .filter { cardFeeds[$0.element.id]?.stale == true }
            .min { abs($0.offset - active) < abs($1.offset - active) }
        guard let next, let feed = cardFeeds[next.element.id] else { return false }
        feed.catchUp()
        return true
    }

    /// The card's feed (made with the card: a lookup after that).
    func cardFeed(_ tab: WorkspaceTab, _ workspace: Workspace) -> AgentCardFeed {
        let store = chatStore(tab, workspace)
        if let feed = cardFeeds[tab.id], feed.store === store {
            if feed.snapshotKey == nil { feed.snapshotKey = snapshots.key(macID: workspace.macID, tabID: tab.id) }
            return feed
        }
        let feed = AgentCardFeed(store: store)
        feed.onStale = { [weak self] in self?.chatChanged() }
        feed.snapshotKey = snapshots.key(macID: workspace.macID, tabID: tab.id)
        cardFeeds[tab.id] = feed
        return feed
    }

    // MARK: Last-known pictures

    /// Every card's last-known picture, kept across launches (`TabCardSnapshots`).
    @ObservationIgnored var snapshots = TabCardSnapshots.shared {
        // The terminal cards read the pictures this source keeps (`keepPicture`) from this store too.
        didSet { terminal.useCardPictures(snapshots) }
    }
    /// What each Mac pushes of its tabs: title, favicon, picture, terminal screen.
    @ObservationIgnored var macCards = MacTabCards.shared
    /// The Mac's own account of `tabID` (its favicon and terminal screen), for its card.
    func macCardEntry(_ tabID: String) -> MacCardEntry? {
        guard let macID = (workspaceSnapshot ?? listedWorkspace)?.macID else { return nil }
        return snapshots.key(macID: macID, tabID: tabID).map { macCards.entry($0) }
    }
    /// The tabs whose pictures were last asked of the disk, in grid order.
    @ObservationIgnored private var warmedTabs: [String] = []

    /// The tab's last-known picture (nil: signed out, or no workspace yet).
    func snapshotEntry(_ tabID: String) -> TabSnapshotEntry? {
        guard let macID = (workspaceSnapshot ?? listedWorkspace)?.macID else { return nil }
        return snapshots.key(macID: macID, tabID: tabID).map { key in
            let entry = snapshots.entry(key)
            // A card built for a picture the cache let go (a memory warning, the oldest of many tabs, a tab
            // past the first read) asks the disk again: its picture comes back, never a blank card.
            if entry.image == nil { snapshots.warm([key]) }
            return entry
        }
    }

    /// Reads one tab's last-known picture from disk if it is not in memory (a card appearing).
    func warmSnapshot(_ tabID: String) {
        guard let macID = (workspaceSnapshot ?? listedWorkspace)?.macID,
              let key = snapshots.key(macID: macID, tabID: tabID) else { return }
        snapshots.warm(key)
    }

    /// Reads the tabs' last-known pictures from disk, nearest the active tab
    /// first, once per tab list: when the workspace is first listed, long
    /// before the grid opens, so its first frame has them.
    private func warmSnapshots() {
        guard let workspace = workspaceSnapshot ?? listedWorkspace else { return }
        let ids = workspace.tabs.map(\.id)
        guard ids != warmedTabs else { return }
        let active = workspace.tabs.firstIndex { $0.id == activeTabID } ?? 0
        let keys = workspace.tabs.enumerated()
            .sorted { abs($0.offset - active) < abs($1.offset - active) }
            .compactMap { snapshots.key(macID: workspace.macID, tabID: $0.element.id) }
        // Signed out: asked again once an account is.
        guard !keys.isEmpty || ids.isEmpty else { return }
        warmedTabs = ids
        snapshots.warm(keys)
        // What the Mac pushed of these tabs in an earlier launch, and its blobs asked for
        // nearest the active tab first.
        macCards.warm(macID: workspace.macID)
        macCards.near?(keys.map(\.tabID), workspace.macID)
    }

    /// A page's snapshot just taken becomes the tab's last-known picture, at a card's resolution.
    private func keepSnapshots(of model: any BrowserTabState, tab id: String) {
        let keep: @MainActor (UIImage) -> Void = { [weak self] image in
            guard let self, let macID = (self.workspaceSnapshot ?? self.listedWorkspace)?.macID,
                  let key = self.snapshots.key(macID: macID, tabID: id) else { return }
            self.snapshots.put(image, for: key, pixelWidth: (image.size.width * image.scale * self.cardScale).rounded(.up))
        }
        if let model = model as? BrowserTabModel {
            model.onSnapshot = keep
        } else if let model = model as? StreamedBrowserModel {
            model.onSnapshot = { keep(UIImage(cgImage: $0)) }
        }
    }

    private func setCardsFollow(shown: Bool? = nil, scrolling: Bool? = nil) {
        if let shown { gridShown = shown }
        if let scrolling { gridScrolling = scrolling }
        let open = Set(workspaceSnapshot?.tabs.map(\.id) ?? [])
        for id in cardFeeds.keys where !open.contains(id) {
            if let feed = cardFeeds.removeValue(forKey: id) { rasterizer.drop(feed) }
        }
        // Following resumes one card per frame (`followCards`).
    }

    public func overviewWillAppear() {
        // The cards show their chats as they are now from the first frame.
        setCardsFollow(shown: true)
        holdActiveTranscript(true)
        let inactive = (workspace?.tabs ?? []).filter { $0.kind == .terminal && $0.id != activeTabID }
        if !inactive.isEmpty { terminal.overviewWillAppear(inactive: inactive) }
        warmSnapshots()
        guard let id = activeTabID else { freezeStreams(true); return }
        // A streamed page holds still from the first shrinking frame; its snapshot
        // is the held frame, kept as the tab's last-known picture.
        snapshotPage(id, freezingStreams: true)
        freezeStreams(true)
        if let tab = workspaceTab(id), tab.kind == .terminal { terminal.overviewWillAppear(active: tab) }
        // The page just left for the grid: its terminal or agent picture is kept too (the
        // browser's is the snapshot above). The terminal's still was just copied above.
        keepLastKnownPicture(of: id, when: .leftForGrid)
    }

    /// When a tab's picture is kept as its last-known one (`keepLastKnownPicture`).
    enum PictureMoment {
        /// A tap or swipe to another tab: the page is still on screen.
        case leftForTab
        /// The grid opens on the tab (its page was copied by the grid's opening already).
        case leftForGrid
        /// The app goes to the background.
        case background
    }

    /// Agent pictures waiting to be drawn after a tab switch settles (`keepLastKnownPicture`).
    @ObservationIgnored private var pendingAgentPictures: [String: Task<Void, Never>] = [:]
    /// How long after a tab switch a left agent tab's picture is drawn: past the switch's
    /// animation, so its render is never in a moving frame.
    static let agentPictureDelay: Duration = .milliseconds(500)

    /// Every kind of tab keeps the picture its card shows as its last-known picture
    /// (`TabCardSnapshots`) when the person leaves it, for the grid or another tab, and when the
    /// app goes to the background, so a card whose content is not ready on a later launch (a
    /// chat awaiting its history, a terminal with no host yet) draws it rather than nothing.
    /// Leo, 2026-11-24: "there are too many empty previews in the safari grid thing we ought to
    /// be able to simply capture them before they get hibernated maybe". Before, only the grid
    /// drew agent pictures and only a browser page kept one on leave; a terminal kept none here.
    func keepLastKnownPicture(of id: String?, when moment: PictureMoment) {
        guard let id, let workspace = workspaceSnapshot ?? listedWorkspace,
              let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        switch tab.kind {
        case .browser, .simulator:
            // The grid's opening took it already (`overviewWillAppear`).
            if moment != .leftForGrid { snapshotPage(id) }
        case .terminal:
            // Going to the background, a page that drew nothing since its card was taken keeps it.
            terminal.captureCard(for: tab, fresh: moment != .leftForGrid, onlyIfChanged: moment == .background) { [weak self] image in
                self?.keepPicture(image, of: id, macID: workspace.macID)
            }
        case .agent:
            switch moment {
            case .leftForGrid:
                // The grid draws it as it rests (`want`), and keeps it then.
                let feed = cardFeed(tab, workspace)
                feed.catchUp()
                rasterizer.keepLastKnown(feed, agentCardKey(feed, tab), drawNow: false)
            case .background:
                let feed = cardFeed(tab, workspace)
                feed.catchUp()
                rasterizer.keepLastKnown(feed, agentCardKey(feed, tab), drawNow: true)
            case .leftForTab:
                pendingAgentPictures[id]?.cancel()
                pendingAgentPictures[id] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.agentPictureDelay)
                    guard let self, !Task.isCancelled else { return }
                    self.pendingAgentPictures[id] = nil
                    // Back on the tab meanwhile: kept when it is left again.
                    guard self.activeTabID != id else { return }
                    self.keepLeftAgentPicture(id)
                }
            }
        }
    }

    /// Agent pictures whose tab was gone (closed, or no longer a chat) when their delayed draw
    /// came due, so nothing was drawn or kept (tests).
    @ObservationIgnored private(set) var droppedAgentPictures = 0

    /// A left agent tab's delayed picture (`keepLastKnownPicture`, `.leftForTab`): the tab, its
    /// workspace and its feed are read again by the tab's id now, not held from the switch, so a
    /// tab closed in those 500 ms keeps nothing (its picture would outlive it on disk) and a tab
    /// whose chat store changed draws the current one.
    private func keepLeftAgentPicture(_ id: String) {
        guard let tab = workspaceTab(id), tab.kind == .agent, let workspace = workspaceSnapshot,
              workspace.tabs.contains(where: { $0.id == id }) else {
            droppedAgentPictures += 1
            return
        }
        let feed = cardFeed(tab, workspace)
        feed.catchUp()
        // The grid opened meanwhile: drawn as it rests, never in its zoom.
        rasterizer.keepLastKnown(feed, agentCardKey(feed, tab), drawNow: !gridShown)
    }

    /// A tab's card picture becomes its last-known picture, at a card's resolution.
    private func keepPicture(_ image: UIImage, of tabID: String, macID: String) {
        guard let key = snapshots.key(macID: macID, tabID: tabID) else { return }
        snapshots.put(image, for: key, pixelWidth: (image.size.width * image.scale * cardScale).rounded(.up))
    }

    /// The key an agent card is drawn at: the grid's (`AgentCardRasterizer.lastKey`) once it drew
    /// a card, else the page's size, scheme and text size now (a grid not opened in this launch).
    func agentCardKey(_ feed: AgentCardFeed, _ tab: WorkspaceTab) -> AgentCardRasterKey {
        let traits = UITraitCollection.current
        let template = rasterizer.lastKey
        let page = template?.page ?? CGSize(width: pageWidth, height: pageHeight)
        return AgentCardRasterKey.current(
            feed, colorScheme: template?.colorScheme ?? (traits.userInterfaceStyle == .light ? .light : .dark),
            page: page, visibleHeight: template?.visibleHeight ?? min(page.height, page.width * AgentTabCard.cardAspect),
            topInset: lastInsets.top + 8,
            bottomInset: WorkspaceTabPage.bottomInset(surface: surface(tab.id)),
            scale: template?.scale ?? max(1, traits.displayScale) * cardScale,
            textSize: template?.textSize ?? DynamicTypeSize(traits.preferredContentSizeCategory) ?? .large)
    }

    /// A browser or simulator page takes the picture its card shows while it is still on screen:
    /// when the grid opens on it, and when a swipe or tap leaves it for another tab. Taken only at
    /// the grid's opening, a page left by a swipe kept the blank globe (or the picture of an
    /// older visit) on its card, since an off-screen web view takes no snapshot. At the grid's
    /// opening the streams freeze between keeping and taking, so the picture is the held frame.
    /// The picture is also kept as the tab's last-known one (`keepSnapshots`).
    func snapshotPage(_ id: String?, freezingStreams: Bool = false) {
        guard let id, let tab = workspaceTab(id) else { return }
        let model: (any BrowserTabState)?
        if tab.kind == .browser { model = browser(tab) } else if tab.kind == .simulator { model = simulator(tab) } else { model = nil }
        guard let model else { return }
        keepSnapshots(of: model, tab: id)
        if freezingStreams { freezeStreams(true) }
        model.takeSnapshot()
    }

    /// The streamed pages held on one frame while the grid shows.
    @ObservationIgnored private var frozenStreams: [StreamedBrowserModel] = []
    /// The grid is showing (from the page's first shrinking frame until a page
    /// settles): a tab activated meanwhile is held too.
    @ObservationIgnored private var freezesStreams = false

    /// Safari's still tab frame: from the moment the page starts shrinking into
    /// its card, through the grid, until a page has grown back and settled, the
    /// active streamed page (a browser tab or a simulator) holds the picture it
    /// showed. A playing video or a scrolling page never moves inside the moving
    /// card. The chat's equivalent is `holdActiveTranscript`.
    private func freezeStreams(_ freeze: Bool) {
        freezesStreams = freeze
        guard freeze else {
            for model in frozenStreams { model.freeze(false) }
            frozenStreams = []
            return
        }
        // A model the directory replaced (a new link) is let go: the active tab's current one holds.
        frozenStreams.removeAll { model in
            guard model.isClosed else { return false }
            model.freeze(false)
            return true
        }
        guard let id = activeTabID, let tab = workspaceTab(id), let model = streamModel(tab),
              !frozenStreams.contains(where: { $0 === model }) else { return }
        model.freeze(true)
        frozenStreams.append(model)
    }

    /// The tab's page streamed from the Mac (a browser tab not opened on this
    /// iPhone, or a simulator), nil for every other page.
    private func streamModel(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        switch tab.kind {
        case .browser: nativeBrowser(tab) == nil ? streamedBrowser(tab) : nil
        case .simulator: simulator(tab)
        case .agent, .terminal: nil
        }
    }

    /// A streamed browser page with nothing drawn of its own yet stays under
    /// its card's frozen frame (the page as last seen) until the stream draws,
    /// as Safari keeps a tab's last frame while it loads: opening it shows that
    /// frame growing, not a black "Loading browser session…".
    public func isContentReady(_ id: TabsKitTab.ID) -> Bool {
        guard let tab = workspaceTab(id), tab.kind == .browser, let model = streamModel(tab) else { return true }
        return !model.coversWithSnapshot
    }

    public func overviewVisibilityChanged(_ visible: Bool) {
        #if DEBUG
        TabCardFaceProbe.gridVisible(visible)
        #endif
        setCardsFollow(shown: visible)
        if !visible {
            gridIdle = false
            holdActiveTranscript(false)
            freezeStreams(false)
            followCards(false)
            flushHeldTabRefreshes()
        }
        prefetchPrograms(visible)
        terminal.overviewVisibilityChanged(visible) { [weak self] in
            (self?.workspace?.tabs ?? []).filter { $0.kind == .terminal }
        }
    }

    /// The grid rests: agent cards are drawn into pictures, one per frame,
    /// built cards first (`AgentCardRasterizer`).
    /// Select Tabs is up in the grid: `WorkspaceGridHeader` steps aside for its Close | More.
    public private(set) var isSelectingTabs = false
    public func overviewSelectingChanged(_ selecting: Bool) { isSelectingTabs = selecting }

    public func overviewIdleChanged(_ idle: Bool) {
        gridIdle = idle
        if idle {
            flushHeldTabRefreshes()
            setCardsFollow()
        }
        followCards(idle)
        #if DEBUG
        if ListStressSettings.shared.noCardPictures { return }
        #endif
        if rasterizer.ahead == nil {
            rasterizer.ahead = { [weak self] template in self?.nextAgentCardAhead(template) }
        }
        rasterizer.setIdle(idle)
    }

    /// The nearest agent card (to the active tab, in grid order) within the
    /// rasterizer's limit whose picture is not drawn: its chat store and feed
    /// are made now, one card per idle frame, so a card scrolled to later
    /// shows its picture on its first build instead of laying out a page of
    /// transcript in a scroll frame.
    private func nextAgentCardAhead(_ template: AgentCardRasterKey) -> (AgentCardFeed, AgentCardRasterKey)? {
        guard let workspace = workspaceSnapshot else { return nil }
        let active = workspace.tabs.firstIndex { $0.id == activeTabID } ?? 0
        let agents = workspace.tabs.enumerated().filter { $0.element.kind == .agent && $0.element.id != activeTabID }
            .sorted { abs($0.offset - active) < abs($1.offset - active) }
            .prefix(rasterizer.limit)
        for (_, tab) in agents {
            let feed = cardFeed(tab, workspace)
            let key = AgentCardRasterKey.current(
                feed, colorScheme: template.colorScheme, page: template.page, visibleHeight: template.visibleHeight,
                topInset: lastInsets.top + 8,
                bottomInset: WorkspaceTabPage.bottomInset(surface: surface(tab.id)),
                scale: template.scale, textSize: template.textSize)
            if !rasterizer.isDone(feed, key) { return (feed, key) }
        }
        return nil
    }

    /// How many tabs at most keep a picture as the app goes to the background: the tab on screen
    /// and the most recent hosted terminals after it. iOS gives a backgrounding app a few seconds;
    /// with this cap that work is a constant, however many tabs the workspace has.
    static let backgroundPictureCap = 6
    /// Tabs this screen showed, most recent first (`activate`), for the background's order.
    @ObservationIgnored private var recentTabs: [String] = []

    private func noteRecent(_ id: String) {
        recentTabs.removeAll { $0 == id }
        recentTabs.insert(id, at: 0)
        if recentTabs.count > 64 { recentTabs.removeLast(recentTabs.count - 64) }
    }

    /// The tabs that keep a picture going to the background, in order: the tab on screen (any
    /// kind), then the hosted terminals (only they have a page to keep: `hostsCard`), most
    /// recently shown first, then nearest the tab on screen; at most `backgroundPictureCap`.
    func backgroundPictureTabs() -> [String] {
        guard let workspace = workspaceSnapshot else { return [] }
        let active = activeTabID
        var out: [String] = []
        if let active, workspace.tabs.contains(where: { $0.id == active }) { out.append(active) }
        let at = workspace.tabs.firstIndex { $0.id == active } ?? 0
        let recency = Dictionary(recentTabs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let hosted = workspace.tabs.enumerated()
            .filter { $0.element.kind == .terminal && $0.element.id != active && terminal.hostsCard(for: $0.element) }
            .sorted { a, b in
                let ra = recency[a.element.id] ?? .max, rb = recency[b.element.id] ?? .max
                if ra != rb { return ra < rb }
                return abs(a.offset - at) < abs(b.offset - at)
            }
        out += hosted.map { $0.element.id }
        return Array(out.prefix(Self.backgroundPictureCap))
    }

    /// The app goes to the background: the tab on screen keeps its picture, and the most recent
    /// hosted terminals keep their cards' (`backgroundPictureTabs`, at most
    /// `backgroundPictureCap` tabs). On the main thread here: at most one page copy (the terminal
    /// on screen, only if it drew since its card was taken) or one chat render (the chat on
    /// screen, only if its card is not drawn for now). Each picture is scaled and JPEG-encoded
    /// off the main thread, and only if it changed since it was last kept (`TabCardSnapshots.put`):
    /// with nothing new, going to the background encodes nothing. Other agent cards kept theirs
    /// when the grid drew them.
    private func keepLastKnownPictures() {
        for id in backgroundPictureTabs() {
            keepLastKnownPicture(of: id, when: id == activeTabID ? .background : .leftForGrid)
        }
    }

    /// The app went to the background (false) or came back (true): `WorkspaceScreen`'s
    /// scene phase. The grid's view stays "visible" while the app is in the background.
    /// The workspace screen went away: TabsView sends no `overviewVisibilityChanged(false)`
    /// when it is removed with the grid up, and the streamed models outlive this source
    /// (the shared directory), so the next screen of the tab must not find it frozen.
    public func screenDisappeared() {
        freezeStreams(false)
    }

    public func sceneActiveChanged(_ active: Bool) {
        guard active != sceneActive else { return }
        sceneActive = active
        if !active { keepLastKnownPictures() }
        terminal.sceneActiveChanged(active)
        if active {
            // Output in the background was not read: the grid reads as it opens.
            prefetchPrograms(gridShown)
            followCards(cardsFollowChats)
        } else {
            prefetchPrograms(false)
            // Programs may change unheard while away: what is known stays, marked
            // stale, until the grid reads the Mac again on return.
            programCache.markStale(at: Self.uptime)
            followCards(false)
        }
    }

    public func overviewScrollingChanged(_ scrolling: Bool) {
        setCardsFollow(scrolling: scrolling)
        // Chats that changed during the scroll catch up when it ends.
        if !scrolling, cardsFollowChats { followCards(true) }
        terminal.overviewScrollingChanged(scrolling)
    }

    /// A browser tab's favicon as the Mac sent it, kept across launches (`MacTabCards`).
    public func icon(for id: TabsKitTab.ID) -> UIImage? {
        guard workspaceTab(id)?.kind == .browser else { return nil }
        let favicon = macCardEntry(id)?.favicon
        #if DEBUG
        TabCardFaceProbe.recordFavicon(shown: favicon != nil, tab: id)
        #endif
        return favicon
    }

    public func showStaticCard(for id: TabsKitTab.ID) -> Bool {
        guard let tab = workspaceTab(id) else { return false }
        switch tab.kind {
        case .terminal:
            return terminal.showsStaticCard(for: tab)
        case .agent, .browser, .simulator:
            // An agent tab's card on the grid is its live page, which holds
            // its transcript while the grid shows (`holdActiveTranscript`).
            return false
        }
    }

    /// The tab whose live transcript is held while the grid shows.
    @ObservationIgnored private var heldTranscriptTab: String?

    /// While the grid shows, the active chat's live page (drawn as its card)
    /// holds its rows: no layout per streamed token. It refreshes at most once
    /// a second after a change while the grid rests (`chatChanged`) and on
    /// leaving the grid.
    private func holdActiveTranscript(_ hold: Bool) {
        if let id = heldTranscriptTab, !hold || id != activeTabID {
            surfaces[id]?.holdsTranscript = false
            surfaces[id]?.onHeldChange = nil
            heldTranscriptTab = nil
        }
        guard hold, let id = activeTabID, workspaceTab(id)?.kind == .agent else { return }
        surface(id).holdsTranscript = true
        surface(id).onHeldChange = { [weak self] in self?.chatChanged() }
        heldTranscriptTab = id
    }

    // MARK: Toolbar actions

    public func goBack(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser, browser(tab).canGoBack {
            browser(tab).goBack()
        } else {
            exit()
        }
    }

    public func goForward(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser { browser(tab).goForward() }
    }

    // MARK: Page history (TabsKitHistoryStyle: the Thumb Dock ships)

    /// Back under a style that keeps it for leaving: the workspace list, whatever the page's history.
    public func leave(_ id: TabsKitTab.ID) { exit() }

    public func goBackInPage(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser, browser(tab).canGoBack { browser(tab).goBack() }
    }

    /// The history lists feed the dock's long-press menus; the old Back (`today`) has none.
    public var providesHistoryMenus: Bool { TabsKitHistoryStyle.current() != .today }

    public func history(_ direction: TabsKitHistoryDirection, for id: TabsKitTab.ID) -> [TabsKitHistoryItem] {
        guard let tab = workspaceTab(id), tab.kind == .browser, let model = browser(tab) as? BrowserTabModel else { return [] }
        return model.historyEntries(direction).enumerated().map { offset, entry in
            TabsKitHistoryItem(id: "\(direction == .back ? -(offset + 1) : offset + 1)", title: entry.title, subtitle: entry.subtitle)
        }
    }

    public func goToHistoryItem(_ item: TabsKitHistoryItem, in id: TabsKitTab.ID) {
        guard let steps = Int(item.id), let tab = workspaceTab(id), tab.kind == .browser,
              let model = browser(tab) as? BrowserTabModel else { return }
        model.go(steps: steps)
    }

    public func reloadOrStop(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser { browser(tab).reloadOrStop() }
    }


    public func navigate(_ id: TabsKitTab.ID, to text: String) {
        guard let tab = workspaceTab(id), tab.kind == .browser else { return }
        browser(tab).navigate(to: text)
    }

    // MARK: Tab edits (the Mac's Rename Tab…, Duplicate Tab, drag to reorder)

    var canEditTabs: Bool {
        guard let workspace = workspaceSnapshot, let creator else { return false }
        return creator.backend.canEditTabs(on: workspace.macID)
    }

    /// The tab whose name the person is editing (the screen shows the field).
    public var renamingTab: WorkspaceTab?

    public func startRename(_ id: TabsKitTab.ID) {
        renamingTab = workspaceTab(id)
    }

    /// Renames at once; the old title comes back if the Mac refuses.
    public func rename(_ id: TabsKitTab.ID, to title: String) async {
        renamingTab = nil
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let workspace, let creator, let tab = workspaceTab(id), title != tab.title,
              let old = store.renameTab(id, in: workspaceID, to: title) else { return }
        refreshTabs()
        do {
            try await creator.backend.renameTab(tab, in: workspace, to: title)
        } catch {
            store.renameTab(id, in: workspaceID, to: old)
            refreshTabs()
            show(TabNotice(action: .rename(title: old), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    // MARK: Open Address in New Tab (the Mac omnibar's Open Address in New Tab)

    /// The address bar's "Open in New Tab" row: offered while a browser tab's address is
    /// being edited, the text is not its own address, and tabs can open on the Mac.
    public func canOpenAddressInNewTab(_ editing: TabsKitAddressEditing) -> Bool {
        guard canEditTabs, let id = editing.tab?.id, workspaceTab(id)?.kind == .browser else { return false }
        let text = editing.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .url(_, let shown, _)? = editing.tab?.address, shown == editing.query { return false }
        return BrowserTabModel.url(for: text) != nil
    }

    /// Opens what is typed (an address, a bare host, or a search) in a new browser tab beside
    /// the edited one on the Mac (`new-browser-tab {url, pane}`), and returns the tab once the
    /// Mac lists it. The edited tab keeps its page.
    public func openAddressInNewTab(_ text: String, besides id: TabsKitTab.ID) async -> TabsKitTab.ID? {
        guard let workspace, let creator, let tab = workspaceTab(id), pendingTabTitle == nil,
              let url = BrowserTabModel.url(for: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        pendingTabTitle = Self.openAddressTitle
        defer { pendingTabTitle = nil }
        do {
            let opened = try await creator.backend.openLink(url, besides: tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            if !streamed.isLive, browsers[opened.id] == nil { _ = storeLocalBrowser(opened.id, url: url) }
            if streamed.isLive {
                var typed = opened
                if typed.url == nil { typed.url = url }
                placeNewBrowserTab(typed, announce: true)
            }
            return opened.id
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
        } catch {
            show(TabNotice(action: .open(optionTitle: Self.openAddressTitle), macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
        return nil
    }

    /// The Mac's title (`action.omnibar.openInForegroundTab`).
    public static let openAddressTitle = "Open Address in New Tab"

    public func editingBackground(_ editing: TabsKitAddressEditing) -> WorkspaceAddressSuggestions {
        WorkspaceAddressSuggestions(editing: editing, source: self)
    }

    /// The Mac's New Tab of the Same Kind, to the Right, at Start and at End: a tab of this
    /// tab's kind in its pane, at `position`; goes to it once the Mac lists it.
    public func newTab(besides id: TabsKitTab.ID, at position: NewTabPosition) async {
        guard let workspace, let creator, let tab = workspaceTab(id), pendingTabTitle == nil else { return }
        pendingTabTitle = position.title
        defer { pendingTabTitle = nil }
        do {
            let created = try await creator.backend.newTab(besides: tab, at: position, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == created.id }) != true {
                store.appendTab(created, to: workspaceID)
            }
            if created.kind == .browser, !streamed.isLive, browsers[created.id] == nil { _ = storeLocalBrowser(created.id, url: created.url) }
            if created.kind == .browser, streamed.isLive { placeNewBrowserTab(created, announce: true) }
            refreshTabs()
            if created.kind == .agent { surface(created.id).composerFocused = true }
            activate(created.id)
            openedTab = created.id
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
        } catch {
            show(TabNotice(action: .open(optionTitle: position.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// The Mac's Clear Tab Name: the tab's own title comes back once the Mac lists it.
    public func clearName(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        do {
            try await creator.backend.clearTabName(tab, in: workspace)
            refreshTabs()
        } catch {
            show(TabNotice(action: .rename(title: tab.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// Opens a copy of the tab on the Mac and goes to it once the Mac lists it.
    public func duplicate(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id), pendingTabTitle == nil else { return }
        pendingTabTitle = "Duplicate Tab"
        defer { pendingTabTitle = nil }
        do {
            let copy = try await creator.backend.duplicateTab(tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == copy.id }) != true {
                store.appendTab(copy, to: workspaceID)
            }
            refreshTabs()
            activate(copy.id)
            openedTab = copy.id
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
        } catch {
            show(TabNotice(action: .open(optionTitle: "New \(tab.kind == .browser ? "Browser Tab" : "Terminal")"), macName: macName,
                           reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// Opens a web link on this iPhone (Safari) when there is no Mac to open it on; tests watch it.
    @ObservationIgnored public var openOnPhone: @MainActor (URL) async -> Void = { await UIApplication.shared.open($0) }

    /// A terminal web link that opens on the Mac: one only the Mac reaches (its dev server on
    /// `localhost`, a LAN or tailnet host), or any link through the link menu's Open on Mac.
    /// The terminal decides which (`TerminalLinkRoute`, from the Rust `link_open_side`): a
    /// public page tapped in the terminal opens on the phone and never comes here. The Mac's
    /// Cmd-click: a cmux browser tab at `url` beside the terminal on the Mac, shown here once
    /// the Mac lists it.
    public func openLink(_ url: URL, fromTab id: TabsKitTab.ID) async {
        // No Mac to open it on (the workspace went away, the Mac is offline or doesn't let
        // this iPhone open tabs): Safari, never nothing.
        guard canEditTabs, let workspace, let creator, let tab = workspaceTab(id) else {
            await openOnPhone(url)
            return
        }
        // Another tab is opening: this link opens right after it.
        guard await waitForPendingTab() else { return }
        let title = WorkspaceTabsSource.option(.browser).title
        pendingTabTitle = title
        defer { pendingTabTitle = nil }
        do {
            let opened = try await creator.backend.openLink(url, besides: tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            // The terminal sent it to the Mac on purpose (Open on Mac, a Mac-only address): no rule moves it.
            native.keepWhereItIs(tab: opened.id, macID: workspace.macID)
            activate(opened.id)
            openedTab = opened.id
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
        } catch {
            show(TabNotice(action: .open(optionTitle: title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// The Mac's wording (`terminal.restart.button`, `action.tab.restart`).
    public static let restartShellTitle = "Restart Shell Here"

    /// Restart Shell Here: the Mac starts the tab's shell again; the tab turns live when
    /// the Mac's tree says so.
    public func restartShell(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.hasEndedShell else { return }
        do {
            try await creator.backend.restartShell(tab, in: workspace)
        } catch {
            show(TabNotice(action: .other(verb: "restart", title: tab.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    public var supportsReordering: Bool { canEditTabs }

    /// Drag in the grid: here at once, then on the Mac (`move-tab` to the place of the
    /// tab it lands on); a refusal puts it back.
    /// The grid lists only the tabs the pane filter shows: a drop on its slot `index` takes the
    /// Mac position of the shown tab there (after the last shown tab past the end).
    func workspaceIndex(forGridIndex index: Int, in workspace: Workspace) -> Int {
        let shown = tabs
        guard shown.count != listedTabs.count else { return index }
        let anchor = shown.indices.contains(index) ? shown[index].id : shown.last?.id
        return anchor.flatMap { id in workspace.tabs.firstIndex { $0.id == id } } ?? index
    }

    public func moveTab(_ id: TabsKitTab.ID, to index: Int) {
        // The Screen Sharing tab lists after the Mac's tabs: a drop on its slot is the Mac's last.
        guard let workspace, !workspace.tabs.isEmpty else { return }
        let index = min(workspaceIndex(forGridIndex: index, in: workspace), workspace.tabs.count - 1)
        guard let creator, let tab = workspaceTab(id),
              let from = workspace.tabs.firstIndex(where: { $0.id == id }), from != index,
              workspace.tabs.indices.contains(index) else { return }
        let target = workspace.tabs[index]
        store.moveTab(id, in: workspaceID, to: index)
        refreshTabs()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await creator.backend.moveTab(tab, to: target, in: workspace)
            } catch {
                self.store.moveTab(id, in: self.workspaceID, to: from)
                self.refreshTabs()
                if let error = error as? WorkspaceCreationError, error.isForPerson {
                    self.show(self.named(error.message))
                } else {
                    self.show(TabNotice(action: .move(title: tab.title), macName: self.macName, reason: Self.message(error)))
                }
            }
        }
    }

    // MARK: Panes (verify/parity-mac.md, Panes; actions in WorkspaceTabsSource+Panes.swift)

    /// The pane whose name the person is editing (Rename Pane…).
    public var renamingPane: WorkspaceLayout.Pane?
    /// An Undo Layout Change that closes panes, waiting for the person's yes.
    public var pendingLayoutUndo: LayoutUndoConfirmation?
    /// The chat whose fork destination the person is picking (Fork Conversation…).
    public var forkingTab: WorkspaceTab?

    // MARK: Move to another workspace, pins, groups, chat menu (verify/parity-mac.md)

    /// The tab whose destination the person is picking (Move Tab to Workspace…).
    public var movingTab: WorkspaceTab?
    /// The tab whose group the person is picking (Add Tab to Group…).
    public var addingToGroupTab: WorkspaceTab?
    /// A page pushed over the workspace (swipe back returns): its Screens, its Panes, or a tab group's
    /// actions (the Mac's group chip menu).
    public var route: WorkspaceRoute?
    /// The screen whose name the person is editing (Rename Screen…).
    public var renamingScreen: MacScreen?

    public enum WorkspaceRoute: Hashable, Identifiable {
        case screens
        /// The Panes page (the Mac's panes of this workspace).
        case panes
        /// The group's id.
        case tabGroup(String)
        public var id: String {
            switch self {
            case .screens: "screens"
            case .panes: "panes"
            case .tabGroup(let group): "tab-group.\(group)"
            }
        }
    }

    /// The other workspaces on this workspace's Mac, in list order (Move Tab to Workspace…).
    public var otherWorkspaces: [Workspace] {
        guard let workspace else { return [] }
        return store.workspaces.filter { $0.macID == workspace.macID && $0.id != workspace.id && !store.isPending($0.id) }
    }

    /// The groups of this workspace other than `tab`'s own, once each, in tab order.
    public func groups(besides tab: WorkspaceTab) -> [WorkspaceTab.TabGroupRef] {
        var seen = Set<String>()
        return (workspace?.tabs ?? []).compactMap(\.group).filter { $0.id != tab.group?.id && seen.insert($0.id).inserted }
    }

    /// Move Tab to Workspace… (`destinationID`) or Move Tab to New Workspace (nil). The tab
    /// leaves this workspace once the Mac moved it; this screen stays (the Mac's view is its own),
    /// and leaves when it was the last tab.
    public func move(_ id: TabsKitTab.ID, to destinationID: String?) async {
        movingTab = nil
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        if workspace.isHome, destinationID == nil { return show("Home's tabs stay in Home.") }
        let destination = destinationID.flatMap { store.workspace(id: $0) }
        if destinationID != nil, destination == nil { return show("That workspace is no longer on \(macName).") }
        do {
            let landed = try await creator.backend.moveTab(tab, from: workspace, toWorkspace: destination)
            if landed?.id == workspaceID { return }
            let next = removeTabHere(id)
            refreshTabs()
            // The mock keeps tabs in its own store; a live Mac's list already moved it.
            if let landed, store.workspace(id: landed.id)?.tabs.contains(where: { $0.id == id }) == false {
                store.appendTab(tab, to: landed.id)
            }
            surfaces[id] = nil
            if selectedTabID == id { selectedTabID = next?.id }
            show("Moved \(tab.title) to \(landed?.title ?? destination?.title ?? "a new workspace").")
            CmuxMobileTheme.standard.haptics.success()
            if self.workspace?.tabs.isEmpty ?? true { exit() }
        } catch let error as WorkspaceCreationError where error.isForPerson {
            show(named(error.message))
            CmuxMobileTheme.standard.haptics.error()
        } catch {
            show(TabNotice(action: .move(title: tab.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// Pin Tab / Unpin Tab: here at once, then on the Mac; a refusal puts it back.
    public func setPinned(_ id: TabsKitTab.ID, _ pinned: Bool) async {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.isPinned != pinned else { return }
        store.updateTab(id, in: workspaceID) { $0.pinned = pinned }
        refreshTabs()
        do {
            try await creator.backend.setTabPinned(tab, in: workspace, pinned: pinned)
        } catch {
            store.updateTab(id, in: workspaceID) { $0.pinned = tab.pinned }
            refreshTabs()
            show(error, doing: pinned ? "pin" : "unpin", tab.title)
        }
    }

    /// A tab group change from the tab's menu. Membership and names change here at once (the
    /// Mac's list confirms them); Close Tab Group waits for the Mac, as closing a tab does.
    public func editGroup(_ edit: TabGroupEdit, _ id: TabsKitTab.ID) async {
        addingToGroupTab = nil
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        if case .rename(let name) = edit, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        // Close Tab Group asks as closing its tabs one by one would (A2).
        if edit == .close, let group = tab.group {
            let members = workspace.tabs.filter { $0.group?.id == group.id }
            guard await confirmClose(members, in: workspace) else { return }
        }
        let before = workspace.tabs
        if edit == .ungroup || edit == .close || edit == .remove, let group = tab.group { groupsEmptiedHere.insert(group.id) }
        apply(edit, to: tab)
        refreshTabs()
        do {
            try await creator.backend.editTabGroup(edit, tab: tab, in: workspace)
            if edit == .close, let group = tab.group {
                dropClosedTabs(before.filter { $0.group?.id == group.id }.map(\.id))
            }
            if case .moveToWorkspace(let destination) = edit, let group = tab.group {
                route = nil
                show("Moved \(group.displayName) to \(store.workspace(id: destination)?.title ?? "the workspace").")
                CmuxMobileTheme.standard.haptics.success()
            } else if edit == .moveToNewWorkspace, let group = tab.group {
                route = nil
                show("Moved \(group.displayName) to a new workspace.")
                CmuxMobileTheme.standard.haptics.success()
            }
        } catch {
            for old in before { store.updateTab(old.id, in: workspaceID) { $0.group = old.group } }
            refreshTabs()
            if let error = error as? WorkspaceCreationError, error.isForPerson {
                show(named(error.message))
            } else {
                show(TabNotice(action: .group(edit.title), macName: macName, reason: Self.message(error)))
            }
            CmuxMobileTheme.standard.haptics.error()
        }
    }

    /// Tabs the Mac closed (a tab group, a screen): gone here too, with their pages; the
    /// workspace leaves when none is left.
    func dropClosedTabs(_ ids: [String]) {
        let shownIndex = workspace?.tabs.firstIndex { $0.id == selectedTabID }
        for id in ids {
            _ = removeTabHere(id)
            dropDraft(id)
            surfaces[id] = nil
            dropLocalBrowser(id)
            streamed.drop(tab: id)
            native.drop(tab: id, macID: workspace?.macID)
        }
        // `workspaceTab` reads the listed copy: list the removals before reading it.
        refreshTabs()
        // The neighbour of the tab that went (Safari's close), not the first tab: that is often a browser.
        // Only a closed choice moves: one only missing for now (a partial list) comes back when listed.
        if selectedTabID.map(ids.contains) ?? true { selectedTabID = Self.neighbour(at: shownIndex ?? 0, in: workspace?.tabs ?? [])?.id }
        if workspace?.tabs.isEmpty ?? true { exit() }
    }

    /// What an edit does to this phone's copy before the Mac lists it.
    private func apply(_ edit: TabGroupEdit, to tab: WorkspaceTab) {
        let group = tab.group
        func members(_ change: (inout WorkspaceTab) -> Void) {
            guard let group else { return }
            for member in workspace?.tabs ?? [] where member.group?.id == group.id { store.updateTab(member.id, in: workspaceID, change) }
        }
        switch edit {
        case .create:
            let used = Set((workspace?.tabs ?? []).compactMap { $0.group?.color })
            store.updateTab(tab.id, in: workspaceID) { $0.group = WorkspaceTab.TabGroupRef(id: "pending-\(tab.id)", color: WorkspaceTab.TabGroupRef.nextColor(used: used)) }
        case .add(let id):
            let target = groups(besides: tab).first { $0.id == id } ?? WorkspaceTab.TabGroupRef(id: id)
            store.updateTab(tab.id, in: workspaceID) { $0.group = target }
        case .remove:
            store.updateTab(tab.id, in: workspaceID) { $0.group = nil }
        case .rename(let name):
            members { $0.group?.name = name }
        case .ungroup:
            members { $0.group = nil }
        case .save:
            members { $0.group?.isSaved = true }
        case .unsave:
            members { $0.group?.isSaved = false }
        case .setColor(let color):
            members { $0.group?.color = color }
        case .setIcon(let icon):
            members { $0.group?.icon = icon }
        case .setCollapsed(let collapsed):
            members { $0.group?.isCollapsed = collapsed }
        case .close, .moveLeft, .moveRight, .moveToSplit, .moveToColumn, .moveToNewWorkspace, .moveToWorkspace:
            // Places come from the Mac's list (the phone's list has no panes to move in).
            break
        }
    }

    /// The chat menu's Fork and Archive (the Mac's agent pane labels).
    private func chatItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        return [
            // The Mac's Fork Conversation destinations (AgentActionCatalog): beside the chat,
            // in a new tab, or in a new workspace. Its glyph is the pack's agent.fork split arrow, as on the Mac.
            TabsKitMenuItem(id: "fork-conversation", title: "Fork Conversation…", systemImage: CmuxSymbol.fork,
                            symbolBundle: CmuxSymbol.bundle) { [weak self] in
                self?.forkingTab = tab
            },
            TabsKitMenuItem(title: "Archive", systemImage: "archivebox") { [weak self] in Task { await self?.archive(tab.id) } },
        ]
    }

    /// Fork: a copy of the chat opens in a new tab and comes to the front, as on the Mac.
    /// acpmux's refusal (a Claude chat the Mac started) shows in its own words.
    public func fork(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent, pendingTabTitle == nil else { return }
        pendingTabTitle = "Fork"
        defer { pendingTabTitle = nil }
        do {
            let copy = try await creator.backend.forkAgentChat(tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == copy.id }) != true {
                store.appendTab(copy, to: workspaceID)
            }
            refreshTabs()
            activate(copy.id)
            openedTab = copy.id
        } catch {
            show(error, doing: "fork", tab.title)
        }
    }

    /// Edit and Resend of an earlier prompt (the Mac's, cx-ncc.60): a copy of the chat through the
    /// turn before it opens in a new tab and comes to the front, then gets the edited prompt; the
    /// chat itself stays as it was. acpmux's refusal (a Claude chat the Mac started) shows in its
    /// own words. False when no copy was made.
    public func editAndResend(_ id: TabsKitTab.ID, through seq: Int, prompt: String) async -> Bool {
        // Another tab is opening: the copy is made right after it.
        guard await waitForPendingTab() else { return false }
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent else { return false }
        pendingTabTitle = "Fork"
        defer { pendingTabTitle = nil }
        let copy: WorkspaceTab
        do {
            copy = try await creator.backend.forkAgentChat(tab, through: seq, in: workspace)
        } catch {
            show(error, doing: "fork", tab.title)
            return false
        }
        if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == copy.id }) != true {
            store.appendTab(copy, to: workspaceID)
        }
        refreshTabs()
        activate(copy.id)
        openedTab = copy.id
        // The copy's own chat sends it, as a prompt typed there would go.
        chatStore(copy, workspace).send(prompt: prompt)
        return true
    }

    /// Archive: the chat is archived on the Mac (its sidebar's Archived list) and its tab closes.
    public func archive(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent else { return }
        do {
            try await creator.backend.archiveAgentChat(tab, in: workspace)
        } catch {
            return show(error, doing: "archive", tab.title)
        }
        let next = removeTabHere(id)
        refreshTabs()
        dropDraft(id)
        surfaces[id] = nil
        if selectedTabID == id || selectedTabID == nil { selectedTabID = next?.id }
        if self.workspace?.tabs.isEmpty ?? true { exit() }
    }

    // MARK: Agent chats (Search Agent Chats, Open Chat Folder in Terminal)

    /// The backend's agent chats (nil: this backend has none).
    var chatsBackend: (any AgentChatsBackend)? { creator?.backend as? any AgentChatsBackend }

    /// Whether the Mac's chats can be listed now.
    public var canListAgentChats: Bool {
        guard let workspace, let chatsBackend else { return false }
        return chatsBackend.canListAgentChats(on: workspace.macID)
    }

    /// The Chats list is pushed over the workspace.
    public var showsAgentChats = false

    /// The command palette's sheet, and which list it opened on (nil: closed).
    public var palette: PaletteScope?
    /// The palette row picked: it runs once the sheet is gone (its content's `onDisappear`), so a row
    /// that pushes a page or opens a dialog never races the sheet's dismissal.
    @ObservationIgnored var pendingPaletteRun: (@MainActor () -> Void)?
    /// The palette's action rows, taken when it opened (`openPalette`).
    @ObservationIgnored public internal(set) var paletteActionRows: [PaletteCommand] = []

    /// Opens another workspace (the Chats list's Open in New Workspace); set by the screen.
    @ObservationIgnored public var openWorkspace: (@MainActor (Workspace) -> Void)?

    /// The Chats list's Open: the chat as a tab here (the tab already showing it, else a new
    /// one), made active once the Mac lists it. Nil on success, else what to tell the person.
    public func openAgentChat(_ chat: AgentChatListing) async -> String? {
        guard let workspace, let chatsBackend else { return "Connect to \(macName) first." }
        do {
            let tab = try await chatsBackend.openAgentChat(chat, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == tab.id }) != true {
                store.appendTab(tab, to: workspaceID)
            }
            activate(tab.id)
            openedTab = tab.id
            return nil
        } catch {
            CmuxMobileTheme.standard.haptics.error()
            return Self.personMessage(error, macName: macName)
        }
    }

    /// The Chats list's Open in New Workspace: a new workspace whose only tab is the chat,
    /// shown once the Mac lists it. Nil on success, else what to tell the person.
    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing) async -> String? {
        guard let workspace, let chatsBackend else { return "Connect to \(macName) first." }
        do {
            let created = try await chatsBackend.openAgentChatInNewWorkspace(chat, on: workspace.macID)
            if let tab = created.tabs.first { store.requestOpen(tabID: tab.id, in: created.id) }
            openWorkspace?(created)
            return nil
        } catch {
            CmuxMobileTheme.standard.haptics.error()
            return Self.personMessage(error, macName: macName)
        }
    }

    /// A refusal in the person's words: the phone's or the Mac's own sentence, else the
    /// Mac's reason after a plain lead-in.
    static func personMessage(_ error: any Error, macName: String) -> String {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            return error.message.replacingOccurrences(of: "your Mac", with: macName).replacingOccurrences(of: "this Mac", with: macName)
        }
        return "\(macName) couldn't do that: \(message(error))"
    }

    /// The Mac's Open Chat Folder in Terminal (`agentPane.openCwdInTerminal`): a new terminal
    /// tab beside the chat, in the chat's folder, which then comes to the front.
    public func openChatFolderInTerminal(_ id: TabsKitTab.ID) async {
        guard let workspace, let chatsBackend, let tab = workspaceTab(id), tab.kind == .agent, pendingTabTitle == nil else { return }
        pendingTabTitle = "New Terminal"
        defer { pendingTabTitle = nil }
        do {
            let terminalTab = try await chatsBackend.openChatFolderInTerminal(tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == terminalTab.id }) != true {
                store.appendTab(terminalTab, to: workspaceID)
            }
            activate(terminalTab.id)
            openedTab = terminalTab.id
        } catch {
            show(error, doing: "open a terminal for", tab.title)
        }
    }

    /// Launch Claude Teams / Launch Codex Teams: a new terminal beside the tab shown, in its
    /// folder (the Mac's focused tab's), that runs the team's line.
    public func launchAgentTeams(_ teams: AgentTeamsLaunch) async {
        // Another tab is opening: the team's terminal opens right after it.
        guard await waitForPendingTab(), let workspace, let chatsBackend else { return }
        let current = selectedTabID.flatMap { workspaceTab($0) }
        let shown: String? = switch current?.kind {
        case .terminal: current?.subtitle
        case .agent: AgentSessionDirectory.shared.existingStore(id: current?.id ?? "", macID: workspace.macID)?.summary.cwd
        default: nil
        }
        // The shown tab's folder when it is one on this Mac, else the workspace's.
        let folder = [shown, workspace.directory].compactMap { $0 }.first { $0.hasPrefix("/") || $0.hasPrefix("~/") }
        pendingTabTitle = teams.title
        defer { pendingTabTitle = nil }
        do {
            let terminalTab = try await chatsBackend.launchAgentTeams(teams, beside: current, folder: folder, in: workspace)
            if store.workspace(id: workspaceID)?.tabs.contains(where: { $0.id == terminalTab.id }) != true {
                store.appendTab(terminalTab, to: workspaceID)
            }
            activate(terminalTab.id)
            openedTab = terminalTab.id
        } catch {
            show(error, doing: "open a terminal for", teams.title)
        }
    }

    /// The page menu's Search Agent Chats (the Mac's `agentPane.searchChats`).
    private var chatsItems: [TabsKitMenuItem] {
        guard canListAgentChats else { return [] }
        return [TabsKitMenuItem(title: "Search Agent Chats", systemImage: "bubble.left.and.text.bubble.right") { [weak self] in
            self?.showsAgentChats = true
        }]
    }

    // MARK: Saved tab groups (Reopen / Delete Saved Tab Group…)

    /// Reopen Saved Tab Group… or Delete Saved Tab Group…: the chooser that is open, with the
    /// Mac's saved groups and the tab whose pane a reopened group goes to.
    public struct SavedGroupsChooser: Identifiable {
        public let action: SavedTabGroupAction
        public let tab: WorkspaceTab
        public var groups: [SavedTabGroup]
        public var id: String { action.rawValue }
    }

    public var savedGroupsChooser: SavedGroupsChooser?

    /// Reads the Mac's saved groups and opens the chooser (a line instead when it has none).
    public func openSavedGroups(_ action: SavedTabGroupAction, from id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        do {
            let groups = try await creator.backend.savedTabGroups(on: workspace.macID)
            if groups.isEmpty { return show("No saved tab groups on \(macName). Pin Group saves one.") }
            savedGroupsChooser = SavedGroupsChooser(action: action, tab: tab, groups: groups)
        } catch {
            savedGroupFailed(error, action)
        }
    }

    /// Reopen Saved Tab Group…: the Mac reopens it in this tab's pane; its tabs arrive with
    /// the Mac's list.
    public func reopenSaved(_ saved: SavedTabGroup, besides id: TabsKitTab.ID) async {
        savedGroupsChooser = nil
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        if saved.isOpen { return show(SavedTabGroupAction.alreadyOpen) }
        do {
            try await creator.backend.reopenSavedTabGroup(saved, besides: tab, in: workspace)
            show("Reopened \(saved.displayName).")
            CmuxMobileTheme.standard.haptics.success()
        } catch {
            savedGroupFailed(error, .reopen)
        }
    }

    /// Delete Saved Tab Group…: the record goes on the Mac; an open group stays, unpinned (the
    /// Mac's list says so).
    public func deleteSaved(_ saved: SavedTabGroup) async {
        savedGroupsChooser = nil
        guard let workspace, let creator else { return }
        do {
            try await creator.backend.deleteSavedTabGroup(saved, on: workspace.macID)
            show("Deleted \(saved.displayName).")
        } catch {
            savedGroupFailed(error, .delete)
        }
    }

    private func savedGroupFailed(_ error: any Error, _ action: SavedTabGroupAction) {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            show(named(error.message))
        } else if TabNotice.cause(of: Self.message(error)) == .gone {
            show(SavedTabGroupAction.gone)
        } else {
            show(TabNotice(action: .group(action.title), macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
    }

    /// The Mac's palette rows for saved groups, in the page menu (the Mac targets the pane).
    private func savedGroupItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        return [
            TabsKitMenuItem(title: SavedTabGroupAction.reopen.title, systemImage: "bookmark.fill") { [weak self] in
                Task { await self?.openSavedGroups(.reopen, from: tab.id) }
            },
            TabsKitMenuItem(title: SavedTabGroupAction.delete.title, systemImage: "trash") { [weak self] in
                Task { await self?.openSavedGroups(.delete, from: tab.id) }
            },
        ]
    }

    /// A refusal: the phone's or the Mac's own sentence when it is written for the person,
    /// else one short line ("Couldn't fork Claude.").
    func show(_ error: any Error, doing verb: String, _ title: String) {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            show(named(error.message))
        } else {
            show(TabNotice(action: .other(verb: verb, title: title), macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
    }

    /// The Mac's New Tab rows on a tab: New Tab to the Right and of the Same Kind (its tab
    /// menu), at Start and at End (its palette). A phone tab is the Mac's to open.
    private func newTabItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs, tab.kind != .simulator else { return [] }
        let symbols: [NewTabPosition: String] = [.afterCurrent: "plus.square", .sameKind: "square.on.square.dashed",
                                                 .start: "backward.end", .end: "forward.end"]
        return [NewTabPosition.afterCurrent, .sameKind, .start, .end].map { position in
            TabsKitMenuItem(id: "tab.new.\(position.rawValue)", title: position.title, systemImage: symbols[position] ?? "plus") { [weak self] in
                Task { await self?.newTab(besides: tab.id, at: position) }
            }
        }
    }

    /// The Mac's Copy rows on a tab: Copy Tab Link, Copy Tab ID, Copy Pane Link, Copy Pane ID
    /// and Copy IDs, each only when the Mac sent the id it writes.
    private func copyItems(_ tab: WorkspaceTab, in workspace: Workspace) -> [TabsKitMenuItem] {
        let rows: [(title: String, symbol: String, text: String?)] = [
            ("Copy Tab Link", "link", tab.copyLinkText),
            ("Copy Tab ID", "number", tab.copyIDText),
            ("Copy Pane Link", "link.circle", tab.copyPaneLinkText),
            ("Copy Pane ID", "number.square", tab.copyPaneIDText),
            ("Copy IDs", "number.circle", tab.copyIDsText(in: workspace)),
        ]
        return rows.compactMap { row -> TabsKitMenuItem? in
            guard let text = row.text else { return nil }
            return TabsKitMenuItem(title: row.title, systemImage: row.symbol) { UIPasteboard.general.string = text }
        }
    }

    /// The Mac's tab menu, top rows: Rename Tab…, Clear Tab Name (a named tab), Pin Tab or
    /// Unpin Tab, Duplicate Tab.
    private func editItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        let clear = tab.hasCustomName == true
            ? [TabsKitMenuItem(title: "Clear Tab Name", systemImage: "pencil.slash") { [weak self] in Task { await self?.clearName(tab.id) } }]
            : []
        return [
            TabsKitMenuItem(title: "Rename Tab…", systemImage: "pencil") { [weak self] in self?.startRename(tab.id) },
        ] + clear + [
            TabsKitMenuItem(title: tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin") { [weak self] in
                Task { await self?.setPinned(tab.id, !tab.isPinned) }
            },
            TabsKitMenuItem(title: "Duplicate Tab", systemImage: "plus.square.on.square") { [weak self] in
                Task { await self?.duplicate(tab.id) }
            },
        ]
    }

    /// The Mac's group section (New Tab Group, Add Tab to Group…, Remove Tab from Group),
    /// then the tab's group itself, whose actions the Mac puts on the group's chip.
    private func groupItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        var items: [TabsKitMenuItem] = []
        if let group = tab.group {
            items.append(TabsKitMenuItem(title: TabGroupEdit.remove.title, systemImage: "rectangle.badge.minus") { [weak self] in
                Task { await self?.editGroup(.remove, tab.id) }
            })
            items.append(TabsKitMenuItem(id: "tab-group-actions", title: "Tab Group: \(group.displayName)…", systemImage: "folder") { [weak self] in
                self?.route = .tabGroup(group.id)
            })
        } else if !tab.isPinned {
            items.append(TabsKitMenuItem(title: TabGroupEdit.create.title, systemImage: "rectangle.badge.plus") { [weak self] in
                Task { await self?.editGroup(.create, tab.id) }
            })
            if !groups(besides: tab).isEmpty {
                items.append(TabsKitMenuItem(title: TabGroupEdit.add(group: "").title, systemImage: "rectangle.stack.badge.plus") { [weak self] in
                    self?.addingToGroupTab = tab
                })
            }
        }
        return items
    }

    /// Move Tab to Workspace… (another workspace on this Mac) and Move Tab to New Workspace.
    /// Home's tabs stay in Home: as the Mac (`TabPromotion`), a Home tab's menu leaves out the
    /// promotion Move Tab to New Workspace, and keeps Move Tab to Workspace….
    private func moveItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        var items: [TabsKitMenuItem] = []
        if !otherWorkspaces.isEmpty {
            items.append(TabsKitMenuItem(title: "Move Tab to Workspace…", systemImage: "arrow.right.square") { [weak self] in
                self?.movingTab = tab
            })
        }
        if workspace?.isHome == true { return items }
        items.append(TabsKitMenuItem(title: "Move Tab to New Workspace", systemImage: "rectangle.portrait.and.arrow.right") { [weak self] in
            Task { await self?.move(tab.id, to: nil) }
        })
        return items
    }

    /// The card's long-press menu: the Mac's top tab rows and its group rows. TabsKit adds
    /// Close Tab and Close Other Tabs itself; the moves (the Mac's More) are in the page menu,
    /// which has room for them.
    public func cardMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let tab = workspaceTab(kit.id) else { return [] }
        return [editItems(tab), groupItems(tab), sideCloseItems(tab)].filter { !$0.isEmpty }
    }

    /// Close Tabs to the Left / to the Right (the Mac's tab menu), each only when it has a tab
    /// to close.
    private func sideCloseItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        // Home's tabs never close (the Mac's `isClosable`).
        guard canEditTabs, let workspace, !workspace.isHome else { return [] }
        return [true, false].compactMap { left in
            guard !Self.closedBySide(of: tab, left: left, in: workspace.tabs).isEmpty else { return nil }
            return TabsKitMenuItem(title: left ? Self.closeLeftTitle : Self.closeRightTitle,
                                   systemImage: left ? "arrow.left.to.line.compact" : "arrow.right.to.line.compact",
                                   isDestructive: true) { [weak self] in
                Task { await self?.closeSide(of: tab.id, left: left) }
            }
        }
    }

    /// The Mac's Toggle Prompt Queueing: on, a message sent while the agent works waits for the
    /// turn; off, it steers the turn now (acpmux `_meta.acpmux.steer`). One choice for every chat,
    /// as on the Mac (Settings → Composer shows it too).
    static func queueingItem(_ defaults: UserDefaults = .standard) -> TabsKitMenuItem {
        let queueing = !CmuxMobilePreferences.steersFollowUps(defaults)
        return TabsKitMenuItem(id: "chat.toggleQueueing", title: queueing ? "Turn Off Prompt Queueing" : "Turn On Prompt Queueing",
                               systemImage: queueing ? "tray.full" : "tray") {
            CmuxMobilePreferences.setQueueing(!queueing, defaults)
            CmuxMobileTheme.standard.haptics.selection()
        }
    }

    /// The Mac's titles (`action.closeTabsToLeft`, `action.closeTabsToRight`).
    public static let closeLeftTitle = "Close Tabs to the Left"
    public static let closeRightTitle = "Close Tabs to the Right"

    /// Send Message… for `tab`, while the shell can message the Chief and the Mac named the tab.
    private func messageItems(_ tab: WorkspaceTab, in workspace: Workspace) -> [TabsKitMenuItem] {
        guard ChiefMessenger.shared.isAvailable, let subject = ChiefMessageAbout(tab: tab, in: workspace) else { return [] }
        return [TabsKitMenuItem(id: "tab.messageAbout", title: "Send Message…", systemImage: "paperplane") {
            ChiefMessenger.shared.messageAbout(subject)
        }]
    }

    public func pageMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        if kit.id == Self.screenSharingTabID { return screenSharingPageMenu }
        guard let workspace, let tab = workspaceTab(kit.id) else { return [] }
        let edit = editItems(tab) + newTabItems(tab) + groupItems(tab) + moveItems(tab) + savedGroupItems(tab)
        // Panes and Screens: the workspace's layout pages; Send Message… (the Mac's tab and
        // chat row action): a message to the Chief with a link to this tab; the Copy rows.
        // Command Palette…: every row of these menus, searchable (Cmd-Shift-P, Cmd-K).
        let layoutPages = paletteItems + panesItems() + screensItems(tab) + messageItems(tab, in: workspace) + copyItems(tab, in: workspace)
        let close = TabsKitMenuItem(title: "Close Tab", systemImage: "xmark", isDestructive: true) { [weak self] in Task { _ = await self?.close(kit.id) } }
        let closes = [close] + sideCloseItems(tab)
        let leave = TabsKitMenuItem(title: "All Workspaces", systemImage: "square.stack.3d.up") { [weak self] in self?.exit() }
        // The Mac's Reveal Workspace in Sidebar: back to the list, this workspace's row shown and flashed.
        let reveal = TabsKitMenuItem(id: "workspace.reveal", title: "Reveal in Workspaces List", systemImage: "scope") { [weak self] in
            guard let self else { return }
            self.store.requestReveal(self.workspaceID)
            self.exit()
        }
        switch tab.kind {
        case .agent:
            let store = chatStore(tab, workspace)
            let surface = surface(tab.id)
            return [
                terminalChatItems(tab, in: workspace),
                [
                    TabsKitMenuItem(title: "Agent Edits", systemImage: "plus.forwardslash.minus",
                                    isEnabled: AgentChatSurface.hasAgentEdits(store)) { surface.openAllChanges(of: store) },
                    TabsKitMenuItem(title: "Files and Artifacts", systemImage: "folder") { surface.showArtifacts = true },
                    TabsKitMenuItem(id: "chat.sessionInfo", title: "Session Info", systemImage: "info.circle") { surface.parityRoute = .sessionInfo },
                    // The Mac's Copy rows (Agent Name, Session ID, Harness Session ID, Conversation as
                    // Markdown, Session Details, Working Directory, Chat Host), one sheet for the menu.
                    TabsKitMenuItem(id: "chat.copy", title: "Copy…", systemImage: "doc.on.doc") { surface.showCopyChoices = true },
                ],
                [
                    TabsKitMenuItem(title: store.subagents.isEmpty ? "Subagents" : "Subagents (\(store.subagents.count))",
                                    systemImage: "person.2.wave.2") { surface.parityRoute = .subagents },
                ] + (store.source.supportsCheckpoints
                    ? [TabsKitMenuItem(title: "Checkpoints", systemImage: "clock.arrow.circlepath") { surface.parityRoute = .checkpoints }]
                    : []) + [
                    TabsKitMenuItem(title: "Continue in…", systemImage: "arrow.triangle.branch") { surface.parityRoute = .handoff },
                ] + chatItems(tab) + muteItems(tab),
                [
                    TabsKitMenuItem(title: "Find in Chat…", systemImage: "magnifyingglass", isEnabled: !store.turns.isEmpty) {
                        surface.openFind()
                    },
                    TabsKitMenuItem(id: "chat.jumpToTurn", title: "Jump to Turn…", systemImage: "arrow.up.arrow.down", isEnabled: !store.turns.isEmpty) {
                        surface.openTurnNavigator()
                    },
                    TabsKitMenuItem(id: "chat.textAndWidth", title: "Text and Width…", systemImage: "textformat.size") {
                        surface.showDisplaySettings = true
                    },
                    Self.queueingItem(),
                ] + (canEditTabs && chatsBackend != nil
                    ? [TabsKitMenuItem(title: "Open Chat Folder in Terminal", systemImage: "apple.terminal") { [weak self] in
                        Task { await self?.openChatFolderInTerminal(tab.id) }
                    }] : []) + chatsItems,
                layoutPages,
                edit,
                [leave, reveal],
                [
                    TabsKitMenuItem(title: "Stop Agent", systemImage: "stop.circle", isEnabled: store.isRunning, isDestructive: true) { store.cancel() },
                ] + closes,
            ].filter { !$0.isEmpty }
        case .terminal:
            let own = terminal.actions(for: tab, in: workspace).map { action in
                TabsKitMenuItem(title: action.title, systemImage: action.systemImage, isEnabled: action.isEnabled,
                                isDestructive: action.isDestructive) { action.perform() }
            }
            let copy = TabsKitMenuItem(title: "Copy Directory", systemImage: "doc.on.doc") { UIPasteboard.general.string = tab.subtitle ?? workspace.directory }
            // The Mac shows Restart Shell Here only on a tab whose shell ended.
            let restart = tab.hasEndedShell && canEditTabs
                ? [TabsKitMenuItem(title: Self.restartShellTitle, systemImage: "arrow.counterclockwise") { [weak self] in
                    Task { await self?.restartShell(tab.id) }
                }] : []
            // Files and Links, Paste, Find, Clear, Scroll to Bottom | Copy Directory | chats,
            // Panes and Screens, edit rows | the close rows: no
            // "All Workspaces" (Back leaves the workspace; design/terminal P1). Show Chat / Show
            // Terminal leads on half of a pair, as the Mac's tab right-click leads with Toggle.
            return [terminalChatItems(tab, in: workspace), restart, own, [copy], chatsItems, layoutPages, edit, [reveal], closes]
                .filter { !$0.isEmpty }
        case .browser:
            let model = browser(tab)
            let streamedPage = model as? StreamedBrowserModel
            // Open in Safari: the page's web address on this iPhone (the Mac's Open in Default Browser).
            let web = model.url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
            // Linked: the page is the Mac's, mirrored; Open on iPhone loads it here instead.
            let placement: [TabsKitMenuItem] = nativeBrowser(tab) != nil
                ? !canMirror(tab) ? [] : [TabsKitMenuItem(id: "browser.mirrorFromMac", title: "Mirror from \(macName)", systemImage: "macbook") { [weak self] in
                    self?.mirrorFromMac(tab.id)
                }]
                : canOpenOnPhone(tab)
                ? [TabsKitMenuItem(id: "browser.openOnPhone", title: "Open on iPhone", systemImage: "iphone") { [weak self] in
                    self?.openOnPhone(tab.id)
                }]
                : []
            return [
                [
                    TabsKitMenuItem(title: "Copy Link", systemImage: "link", isEnabled: model.url != nil) { UIPasteboard.general.url = model.url },
                    // retry-prompt-ok: a browser's deliberate Reload (it may resubmit a form or lose page state)
                    TabsKitMenuItem(title: "Reload", systemImage: "arrow.clockwise") { model.reloadOrStop() },
                ] + (streamedPage.map { page in
                    [
                        TabsKitMenuItem(title: "Hard Reload", systemImage: "arrow.clockwise.circle") { page.hardReload() },
                        // The Mac's Find… (Cmd-F): the find bar over the page; the Mac's browser finds.
                        TabsKitMenuItem(id: "browser.find", title: "Find…", systemImage: "magnifyingglass") { page.showFind() },
                    ]
                } ?? []) + [
                    TabsKitMenuItem(title: "Open in Safari", systemImage: "safari", isEnabled: web != nil) {
                        if let web { UIApplication.shared.open(web) }
                    },
                ],
                placement,
                chatsItems,
                layoutPages,
                edit,
                [leave, reveal],
                closes,
            ].filter { !$0.isEmpty }
        case .simulator:
            let model = simulator(tab)
            return [
                [
                    TabsKitMenuItem(title: "Home", systemImage: "circle", isEnabled: model != nil) { model?.pressButton("home") },
                    TabsKitMenuItem(title: "Lock", systemImage: "lock", isEnabled: model != nil) { model?.pressButton("lock") },
                ],
                layoutPages,
                edit,
                [leave, reveal],
                closes,
            ].filter { !$0.isEmpty }
        }
    }
}

/// A tab's live page, by kind.
struct WorkspaceTabPage: View {
    let source: WorkspaceTabsSource
    let tabID: String
    let context: TabsKitContentContext

    /// Settings → Terminal → Terminal and Chat Toggle: the pill's Show Chat / Show Terminal
    /// button comes and goes with it at once (the tab fields read the key unobserved).
    @AppStorage(CmuxMobilePreferences.Key.terminalChatToggle)
    private var terminalChatToggleOn = CmuxMobilePreferences.defaultTerminalChatToggle

    var body: some View {
        content
            .onChange(of: terminalChatToggleOn) { _, _ in source.refreshTabs(preparingCards: false) }
    }

    @ViewBuilder private var content: some View {
        // The tab's own entry, not the workspace: a Mac publish re-runs the
        // page only when this tab changed.
        if tabID == WorkspaceTabsSource.screenSharingTabID {
            ScreenSharingTabPage(source: source, context: context)
        } else if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            page(tab, workspace)
                .onAppear {
                    source.remember(context.safeAreaInsets, pageSize: context.pageSize)
                    source.pageAppeared(tabID)
                    ScreenSharingOrientation.shared.tabPage(tabID, shows: context.isOnPage)
                }
                // Every tab page turns with the phone while it is full screen (Leo, 2026-11-23:
                // "why do we not have a horizontal mode?"): a swipe to a browser or chat tab,
                // or an address-bar edit, keeps the phone sideways; the tab grid is portrait.
                .onChange(of: context.isOnPage) { _, onPage in
                    ScreenSharingOrientation.shared.tabPage(tabID, shows: onPage)
                }
                .onDisappear { ScreenSharingOrientation.shared.tabPage(tabID, shows: false) }
        }
    }

    @ViewBuilder
    private func page(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
        let insets = context.safeAreaInsets
        // What scrolls under the chrome follows it (a collapsed top bar gives its band back);
        // a surface with a fixed size (the streamed browser and simulator) keeps the resting insets.
        let chromeInsets = context.chromeInsets
        switch tab.kind {
        case .agent:
            let surface = source.surface(tab.id)
            AgentChatTranscript(
                store: source.chatStore(tab, workspace), surface: surface,
                topInset: chromeInsets.top + 8,
                onUserScroll: { context.reportScroll(fingerDelta: $0) }
            )
            .background(CmuxMobileChatBackdrop())
            // A page built during a zoom or swipe is laid out before its
            // composer is measured; once it settles, a following chat lands
            // on its newest turn above the composer.
            .onChange(of: context.isInteractive) { _, interactive in
                if interactive, surface.following { surface.scrollToBottom(animated: false) }
            }
        case .terminal:
            // Claude Code and Codex: the terminal and a View Only chat of its session, both parked;
            // the page menu's Show Chat / Show Terminal row swaps them.
            TerminalChatPage(source: source, tab: tab, workspace: workspace, topInset: chromeInsets.top,
                             reportScroll: { context.reportScroll(fingerDelta: $0) }) {
                terminalPage(tab, workspace)
            }
        case .browser:
            if let model = source.nativeBrowser(tab) {
                NativeBrowserPage(model: model, macName: source.macName, insets: chromeInsets,
                                  isZoomGestureActive: context.isZoomGestureActive,
                                  reportScroll: { context.reportScroll(fingerDelta: $0) },
                                  canMirror: source.canMirror(tab), mirror: { source.mirrorFromMac(tab.id) })
            } else if let model = source.browser(tab) as? StreamedBrowserModel {
                StreamedBrowserPage(model: model, insets: insets, lastKnown: source.snapshotEntry(tab.id)?.image?.cgImage,
                                    reportScroll: { context.reportScroll(fingerDelta: $0) })
            } else {
                BrowserPage(model: source.localBrowser(tab), insets: chromeInsets, isZoomGestureActive: context.isZoomGestureActive,
                            reportScroll: { context.reportScroll(fingerDelta: $0) })
            }
        case .simulator:
            if let model = source.simulator(tab) {
                StreamedSimulatorPage(model: model, insets: insets)
            } else {
                Text("Connect to \(source.macName) to see this simulator.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    /// A terminal tab's terminal face.
    private func terminalPage(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
        source.terminal.page(for: tab, in: workspace, context: terminalContext)
            .overlay {
                // The Mac's dead-tab overlay: the shell ended; its button restarts it.
                if tab.hasEndedShell {
                    VStack(spacing: 12) {
                        Text("The shell ended.").font(.headline)
                        Button(WorkspaceTabsSource.restartShellTitle, systemImage: "arrow.counterclockwise") {
                            Task { await source.restartShell(tab.id) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!source.canEditTabs)
                    }
                    .padding(20)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
    }

    /// A card's space under its newest turn: the page's own at rest, above the composer
    /// (`AgentChatSurface.restingTranscriptBottomInset`), so the card opens into its page
    /// without a jump (Leo 2026-11-17: the card had 4 pt more, and 66 pt less for a tab
    /// whose composer was not measured yet).
    static func bottomInset(surface: AgentChatSurface) -> CGFloat {
        surface.restingTranscriptBottomInset
    }

    private var terminalContext: TerminalTabContext {
        let context = context
        let tabID = tabID
        return TerminalTabContext(safeAreaInsets: context.safeAreaInsets, chromeTop: context.chromeInsets.top,
                                  isInteractive: context.isInteractive,
                                  isZoomGestureActive: context.isZoomGestureActive,
                                  reportScroll: { context.reportScroll(fingerDelta: $0) },
                                  openLink: { [weak source] url in Task { await source?.openLink(url, fromTab: tabID) } },
                                  isOnPage: context.isOnPage)
    }
}

/// The row above the toolbar: the agent's composer (or permission bar), the
/// terminal's key bar. Browser tabs have none.
struct WorkspaceTabAccessory: View {
    let source: WorkspaceTabsSource
    let tabID: String
    let context: TabsKitContentContext

    var body: some View {
        row.modifier(AccessoryFloor(context: context))
    }

    @ViewBuilder private var row: some View {
        if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            switch tab.kind {
            case .agent:
                AgentChatBottomStack(store: source.chatStore(tab, workspace), surface: source.surface(tab.id))
            case .terminal where source.showsChatFace(tab, in: workspace):
                // The regular chat's composer; its prompts are typed into the terminal
                // (`terminalChatStore`). No key bar over the chat (the terminal face has it).
                if let store = source.terminalChatStore(tab, in: workspace) {
                    AgentChatBottomStack(store: store, surface: source.surface("\(tab.id)#chat"))
                }
            case .terminal:
                let context = context
                source.terminal.accessory(for: tab, in: workspace, context: TerminalTabContext(
                    safeAreaInsets: context.safeAreaInsets, isInteractive: context.isInteractive,
                    isZoomGestureActive: context.isZoomGestureActive, reportScroll: { context.reportScroll(fingerDelta: $0) }))
            case .browser:
                EmptyView()
            case .simulator:
                if let model = source.simulator(tab) { StreamedSimulatorAccessory(model: model) }
            }
        }
    }
}

/// Keeps the accessory row from going below its resting place above the
/// expanded toolbar. TabsKit places the row at the keyboard's height while
/// the keyboard is up; an interactive dismissal drags the keyboard under the
/// toolbar before it reports 0, so the row followed it down, then jumped
/// back up. This lifts the row by however far it would sink, as a render
/// effect (no layout feedback). A collapsed bottom toolbar rests lower, so
/// there the floor applies only with it expanded; a top toolbar's collapse
/// leaves the bottom alone, so the floor always holds
/// (`PageChromeInsets.accessoryRestsOnBar`).
struct AccessoryFloor: ViewModifier {
    let context: TabsKitContentContext

    func body(content: Content) -> some View {
        let floor = context.pageSize.height - context.safeAreaInsets.bottom
        let applies = PageChromeInsets.accessoryRestsOnBar(edge: context.toolbarEdge, collapsed: context.isToolbarCollapsed)
            && floor > 0
        content.visualEffect { effect, proxy in
            effect.offset(y: applies ? -Self.overshoot(maxY: proxy.frame(in: .global).maxY, floor: floor) : 0)
        }
    }

    /// Points the row's bottom sits below the floor (0 when above it).
    nonisolated static func overshoot(maxY: CGFloat, floor: CGFloat) -> CGFloat {
        max(0, maxY - floor)
    }
}

/// A tab's card in the grid: the page as it looks at rest.
struct WorkspaceTabCard: View {
    let source: WorkspaceTabsSource
    @Environment(\.tabsKitCardPageSize) private var kitPageSize
    let tabID: String
    let insets: EdgeInsets
    @AppStorage(CmuxMobilePreferences.Key.tabCardMonograms) private var monograms = CmuxMobilePreferences.defaultTabCardMonograms

    var body: some View {
        // Its last-known picture read from disk as it appears: a tab past the list's first warm,
        // or one evicted from memory since, still shows its picture (not a stand-in).
        face.onAppear { source.warmSnapshot(tabID) }
    }

    @ViewBuilder
    private var face: some View {
        // Its own tab's entry (one card re-runs when its tab changes), and
        // values only: no host or store is made here.
        if tabID == WorkspaceTabsSource.screenSharingTabID {
            ScreenSharingTabCard(insets: insets)
        } else if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            #if DEBUG
            if ListStressSettings.shared.plainCards.contains(tab.kind.rawValue) {
                Color.cmuxMobileBackground
            } else {
                card(tab, workspace)
            }
            #else
            card(tab, workspace)
            #endif
        } else {
            Color.cmuxMobileBackground
        }
    }

    @ViewBuilder
    private func card(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
            preview(tab, workspace)
                // The card shows the top of the page, scaled down: the chip sits there, sized
                // in page points so it reads like the card's title.
                // Under the group chip: which of the Mac's screens the tab is on, when the workspace
                // has more than one (the card shows only the top of the page).
                // Under those, gallery variant (off by default): where the tab sits among its screen's
                // splits. Here, not top-trailing: the kit's close button covers that corner.
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let group = tab.group { TabGroupChip(group: group) }
                        if let screen = workspace.screenLabel(ofTab: tab.id) { ScreenChip(title: screen) }
                        if TabSplitMapBadge.isEnabled, let map = workspace.layout?.splitMap(ofTab: tab.id) {
                            TabSplitMapBadge(map: map)
                        }
                    }
                    .padding(.leading, 16).padding(.top, 14)
                }
                // The page size the kit lays the grid's cards out at (the full page, scaled down):
                // a grid shown before any page, or rotated with the grid up, gives it. Never the
                // card's own size, which its long-press and drag previews lay it out at (nil there).
                .onChange(of: kitPageSize, initial: true) { _, size in if let size { source.rememberPageSize(size) } }
    }

    @ViewBuilder
    private func preview(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
            switch tab.kind {
            case .agent:
                let surface = source.surface(tab.id)
                // A picture of the preview once drawn (`AgentCardRasterizer`), the live preview until then.
                AgentTabCard(feed: source.cardFeed(tab, workspace), rasterizer: source.rasterizer, cardScale: source.cardScale,
                             page: CGSize(width: source.pageWidth, height: source.pageHeight), topInset: insets.top + 8,
                             bottomInset: WorkspaceTabPage.bottomInset(surface: surface),
                             snapshot: source.snapshotEntry(tab.id), macScreen: source.macCardEntry(tab.id)?.screen)
            case .terminal:
                source.terminal.card(for: tab, in: workspace)
            case .browser:
                // A page not shown in this launch has no snapshot of its own: its last-known picture stands in.
                let snapshot = source.snapshotEntry(tab.id)
                let lastKnown = snapshot?.image
                if source.isNativeBrowser(tab) {
                    // Only reuse an already-instantiated phone web view: a card never makes a web view.
                    let model = source.existingNativeBrowser(tab)
                    let url = model?.url ?? source.native.savedURL(tab: tab.id, macID: workspace.macID) ?? tab.url
                    BrowserCard(model: model, insets: insets, lastKnown: lastKnown,
                                lastKnownPixelWidth: snapshot?.pixelWidth ?? 0,
                                lastKnownPixelHeight: snapshot?.pixelHeight ?? 0,
                                tabID: tab.id, host: url?.host())
                } else if let model = source.streamedBrowser(tab) {
                    // Site monograms (off by default) stand in for the globe until the first frame.
                    if model.snapshot == nil, lastKnown == nil, snapshot?.hasKnownPicture != true,
                       monograms, SiteMonogram.letter(tab.url?.host()) != nil {
                        SiteMonogramFace(host: tab.url?.host())
                            .modifier(TabCardFaceRecord(tabID: tab.id, face: "placeholder"))
                    } else {
                        // Laid out as its page is: the card covers an opening page (`isContentReady`).
                        StreamedBrowserCard(model: model, insets: insets, lastKnown: lastKnown?.cgImage,
                                            lastKnownSize: snapshot?.knownPictureSize)
                            .modifier(TabCardFaceRecord(tabID: tab.id, face: model.snapshot != nil ? "snapshot" : lastKnown != nil || snapshot?.hasKnownPicture == true ? "lastKnown" : "placeholder"))
                    }
                } else {
                    // The tab's model only if its page was shown: a card never makes a web view.
                    let model = source.existingBrowser(tab.id)
                    BrowserCard(model: model, insets: insets, lastKnown: lastKnown,
                                lastKnownPixelWidth: snapshot?.pixelWidth ?? 0,
                                lastKnownPixelHeight: snapshot?.pixelHeight ?? 0,
                                tabID: tab.id, host: (model?.url ?? tab.url)?.host())
                }
            case .simulator:
                let snapshot = source.snapshotEntry(tab.id)
                if let model = source.simulator(tab) {
                    let lastKnown = snapshot?.image
                    StreamedBrowserCard(model: model, fit: true, lastKnown: lastKnown?.cgImage,
                                        lastKnownSize: snapshot?.knownPictureSize)
                        .modifier(TabCardFaceRecord(tabID: tab.id, face: model.snapshot != nil ? "snapshot" : lastKnown != nil || snapshot?.hasKnownPicture == true ? "lastKnown" : "placeholder"))
                } else if let image = snapshot?.image {
                    ZStack { Color.black; Image(uiImage: image).resizable().interpolation(.medium).scaledToFit() }
                        .accessibilityHidden(true)
                        .modifier(TabCardFaceRecord(tabID: tab.id, face: "lastKnown"))
                } else if snapshot?.hasKnownPicture == true {
                    TabSnapshotPicture(image: nil, pixelWidth: snapshot?.pixelWidth ?? 0,
                                       pixelHeight: snapshot?.pixelHeight ?? 0)
                        .background(Color.black)
                        .modifier(TabCardFaceRecord(tabID: tab.id, face: "lastKnown"))
                } else {
                    // No picture yet: the card's background, never a stand-in glyph.
                    Color.cmuxMobileBackground
                        .modifier(TabCardFaceRecord(tabID: tab.id, face: "placeholder"))
                }
            }
    }
}

/// Calls `step` once per display frame until it returns false.
@MainActor
final class FrameStepper: NSObject {
    private var link: CADisplayLink?
    private let step: @MainActor () -> Bool

    init(step: @escaping @MainActor () -> Bool) {
        self.step = step
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame() {
        if !step() { stop() }
    }
}

/// An agent card's turns: the chat's last two, copied when they change
/// while the card may follow (`follows`), else marked stale and copied on
/// `catchUp()`. Changes coalesce to one copy per main-queue turn.
@MainActor
@Observable
final class AgentCardFeed {
    private(set) var turns: [AgentTurn] = []
    /// The card's picture and what it was drawn from (`AgentCardRasterizer`).
    var raster: (key: AgentCardRasterKey, image: UIImage)?
    @ObservationIgnored let store: AgentChatStore
    /// The chat changed since the last copy.
    @ObservationIgnored private(set) var stale = false
    @ObservationIgnored private var generation = 0
    /// Copies made (tests).
    @ObservationIgnored private(set) var pulls = 0
    /// The chat went stale (once per copy): the source schedules a catch-up.
    @ObservationIgnored var onStale: (@MainActor () -> Void)?
    /// Whose tab this is in `TabCardSnapshots` (nil: signed out, nothing is kept).
    @ObservationIgnored var snapshotKey: TabSnapshotKey?
    /// No turns yet because the chat's history is still loading: not an empty chat.
    var awaitingHistory: Bool { turns.isEmpty && store.isLoadingHistory }

    init(store: AgentChatStore) {
        self.store = store
        pull()
    }

    /// Copies the chat's turns if they changed since the last copy. The
    /// source calls this at most once a second after a change while the grid
    /// rests (`WorkspaceTabsSource.chatChanged`): a card is a still of its page,
    /// like a terminal's, not a live view of a streaming chat.
    func catchUp() {
        if stale { pull() }
    }

    private func pull() {
        generation += 1
        let generation = generation
        pulls += 1
        stale = false
        let latest = withObservationTracking {
            Array(store.turns.suffix(2))
        } onChange: { [weak self] in
            // Only a flag: no work per streamed token.
            MainActor.assumeIsolated {
                guard let self, self.generation == generation, !self.stale else { return }
                self.stale = true
                self.onStale?()
            }
        }
        if latest != turns { turns = latest }
    }
}

/// A tab group's name on its member's card, in the group's color (the Mac's group chip).
struct TabGroupChip: View {
    let group: WorkspaceTab.TabGroupRef

    var body: some View {
        HStack(spacing: 8) {
            if let icon = group.icon { TabGroupIcon(icon: icon) }
            Text(group.displayName)
        }
            .font(.system(size: 26, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Self.fill(group.color), in: .capsule)
            .accessibilityLabel("In tab group \(group.displayName)")
    }

    /// The nine Mac group colors (its vibrant palette, light or dark), or a custom `#RRGGBB`:
    /// dots and swatches, as the Workspaces list draws them. SwiftUI's system yellow and red did
    /// not match the Mac's group, and grey was not a case (it fell back to `Color.gray`).
    static func color(_ token: String) -> Color {
        WorkspaceSwatch.color(stored: token) ?? WorkspaceSwatch.color(.grey)
    }

    /// The chip's background, carrying white text over a card: the Mac's dark chip fill. Raw
    /// system yellow (or a light custom color) left the white name unreadable.
    static func fill(_ token: String) -> Color {
        let rgb = WorkspaceColor(stored: token)?.vibrant(dark: true) ?? WorkspaceSwatch.hex(token) ?? WorkspaceColor.grey.vibrant(dark: true)
        return Color(uiColor: WorkspaceSwatch.rgb(WorkspaceColor.darkFill(rgb)))
    }
}
#endif
