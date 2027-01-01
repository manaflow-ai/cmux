#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import CmuxTelemetryUplink
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

let tabsLog = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Drives one workspace's `TabsView`: the workspace's tabs (agent chats,
/// terminals, browsers) as TabsKit tabs, opening on the tab the open asked for, else
/// the tab left on screen in this workspace in this launch, else the active tab of the
/// leftmost, topmost pane of the Mac's layout (`AppStore.openingTab`). Every activation
/// is remembered (`AppStore.noteOpened`), so going back in, or a relaunch, restores the
/// tab on screen.
@MainActor
@Observable
public final class WorkspaceTabsSource: TabsDataSource {
    public let workspaceID: String
    /// The tab chosen on this screen. When it disappears (a new workspace
    /// whose placeholder tab became the Mac's real tab), the active tab
    /// falls back to the workspace's opening tab.
    var selectedTabID: String? {
        // Every path that changes the active tab while the grid shows (a tap, the active
        // tab closed there, a Mac publish dropping it): the new one holds its frame too.
        didSet {
            if freezesStreams, selectedTabID != oldValue { freezeStreams(true) }
            if selectedTabID != oldValue { noteUsage() }
            // The cards around the new tab are the ones the grid would show now.
            if selectedTabID != oldValue { scheduleCardsAhead() }
            // A tab opens: a browser card's capture in flight ends at once (+BrowserCards).
            if selectedTabID != oldValue { scheduleBrowserCards() }
        }
    }
    /// Which feature this screen shows now, for usage counters (WorkspaceTabsSource+Usage.swift).
    @ObservationIgnored let usageSlot = FeatureUsage.Slot()
    @ObservationIgnored var usageOnScreen = false
    /// Agent cards made ready before the grid opens (WorkspaceTabsSource+CardsAhead.swift): the
    /// pass, when each tab's card was last drawn ahead (`CACurrentMediaTime`), and how many were.
    @ObservationIgnored var cardsAheadTask: Task<Void, Never>?
    @ObservationIgnored var cardsAheadDrawnAt: [String: Double] = [:]
    @ObservationIgnored var cardsAheadDraws = 0
    /// Browser cards' pictures taken from the Mac for tabs never opened
    /// (WorkspaceTabsSource+BrowserCards.swift): the pass, how many captures this visit of the
    /// grid started, when a tab's capture last failed, and the browser cards built in the grid.
    @ObservationIgnored var browserCardsTask: Task<Void, Never>?
    @ObservationIgnored var browserCardsStarted = 0
    @ObservationIgnored var browserCardFailures: [String: Double] = [:]
    @ObservationIgnored var browserCardsBuilt: Set<String> = []
    /// A zoom heads from the grid to a page.
    @ObservationIgnored private var leavingGrid = false
    /// The last picture of each page this iPhone shows itself, read from disk: its card shows it
    /// until the page takes its own.
    var phoneCardStills: [String: UIImage] = [:]
    /// What a browser card's capture may do now.
    var browserCardConditions: BrowserCardQueue {
        BrowserCardQueue(onScreen: usageOnScreen, sceneActive: sceneActive, gridShown: gridShown, gridIdle: gridIdle,
                         gridScrolling: gridScrolling, leavingGrid: leavingGrid,
                         lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                         hot: ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
    }
    /// From the published tabs (`tabs`), not the workspace: a Mac publish
    /// that changes nothing the kit shows does not re-run the tabs screen.
    public var activeTabID: String? {
        if let selectedTabID, tabs.contains(where: { $0.id == selectedTabID }) { return selectedTabID }
        return openingTabID
    }
    /// The workspace's opening tab as of the last `refreshTabs()`.
    private(set) var openingTabID: String?
    /// The selected tab as last published, and where: kept on screen through a Mac publish that
    /// leaves it out (WorkspaceTabsSource+StickySelection.swift).
    @ObservationIgnored var heldTab: (tab: WorkspaceTab, index: Int)?
    /// The hold's clock: runs only while the Mac link is up; done means the tab is gone for good.
    @ObservationIgnored var heldGraceTask: Task<Void, Never>?
    @ObservationIgnored var heldGraceDone = false
    /// Tabs this screen itself removed (closed, moved, archived, closed by the Mac's group close):
    /// never held.
    @ObservationIgnored var removedHere: Set<String> = []
    /// What closed on the Mac under this screen, said once over the page (+ClosedUnderYou).
    var closeNotice: CloseNotice?
    /// The notice's clock: it runs only while the notice can be read (`armCloseNoticeClock`).
    @ObservationIgnored var closeNoticeClock: Task<Void, Never>?
    /// The workspace closed (or nothing of it is left): the screen is going back to Workspaces.
    @ObservationIgnored var leavingClosed = false
    /// Tabs this phone asked the Mac to close, until it answers: their close events are this
    /// phone's own, said nothing about (the Mac's events can come before its answer).
    @ObservationIgnored var closingHere: Set<String> = []
    /// Lets the keyboard go (the closed page's field); kit tests have no app to ask.
    @ObservationIgnored var dismissKeyboard: @MainActor () -> Void = {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    /// The workspace missing from a linked Mac's list without a close: its grace (+ClosedUnderYou).
    @ObservationIgnored var missingWorkspaceTask: Task<Void, Never>?
    /// New tabs opened here before their Mac made them (WorkspaceTabsSource+NewTabNow.swift), by
    /// local id, in the order they opened.
    @ObservationIgnored var newTabsNow: [String: NewTabNow] = [:]
    @ObservationIgnored var newTabsNowOrder: [String] = []
    /// The workspace's tabs when the first of them opened: a tab the Mac lists that is not here
    /// is one of theirs, hidden until its answer says which.
    @ObservationIgnored var newTabsNowBaseline: Set<String>?
    /// The Mac's tab id to the local tab it took over: its views keep the local identity.
    @ObservationIgnored var newTabViewIDs: [String: String] = [:]
    /// The Mac's tab id to the tab it was picked over, until the Mac lists it in a pane.
    @ObservationIgnored var newTabPanes: [String: String] = [:]
    /// The Mac's reason for refusing a local tab (+NewTabNow), read once by `askMac`. Never drawn
    /// over the tab: a chat shows it on its line over the composer when a send comes back (I17).
    @ObservationIgnored var newTabNowRefusals: [String: String] = [:]
    /// A browser tab opened here whose address field opens for typing once it shows.
    @ObservationIgnored var addressEditingRequest: String?
    /// Mac tabs logged as hidden until their answer (once each).
    @ObservationIgnored var newTabsHiddenLogged: Set<String> = []
    @ObservationIgnored let store: AppStore
    @ObservationIgnored let terminal: any TerminalTabContent
    @ObservationIgnored let sessions: AgentSessionDirectory
    /// Opens and closes tabs on the workspace's Mac (nil: nothing to open them on).
    @ObservationIgnored let creator: WorkspaceCreator?
    /// The grid's own timers sleep on this (tests advance a test clock).
    @ObservationIgnored let clock: any Clock<Duration>
    /// Leaves the workspace (back to the list).
    @ObservationIgnored public var exit: @MainActor () -> Void = {}
    /// Set while the page is the detail of the Workspaces split view, with the list beside it
    /// (a regular-width window: iPhone Duo's inner display): Back, All Workspaces and Reveal in
    /// Workspaces List show or hide the list there, as the Mac's sidebar toggle does, and the
    /// page stays. Nil on a pushed page, where they `exit`.
    @ObservationIgnored public var listBeside: (@MainActor (ListRequest) -> Void)?

    /// What a way back asks of the list beside the page (``listBeside``).
    public enum ListRequest: Sendable {
        /// Back: hide the list when it shows, show it when hidden.
        case toggle
        /// All Workspaces, Reveal in Workspaces List: show it.
        case show
    }

    /// Back to the list: closes a pushed page (unless a close is already taking it back:
    /// `exitAsked`), or shows (or toggles) the list beside a split's.
    func leaveForList(_ request: ListRequest) {
        if let listBeside { listBeside(request) } else { exitAsked() }
    }
    @ObservationIgnored var surfaces: [String: AgentChatSurface] = [:]
    /// Each chat tab's composer draft, kept across rebuilds and launches (nil: not kept).
    @ObservationIgnored var drafts: ComposerDraftStore? = .shared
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
    /// The Terminal and Chat toggle (`CmuxMobilePreferences.terminalChatToggle`, on by default); tests set it.
    @ObservationIgnored var terminalChatToggleOn: @MainActor () -> Bool = { CmuxMobilePreferences.terminalChatToggle() }
    /// Whether a New Tab pick opens its tab here at once (`opensNewTabsNow`,
    /// WorkspaceTabsSource+NewTabNow.swift): Settings › Horizontal Tabs and `tabs.newTabNow`, both
    /// on by default. Tests set it, so a test names the path it covers instead of reading the
    /// simulator's defaults.
    @ObservationIgnored var newTabNowOn: @MainActor () -> Bool = { WorkspaceTabsSource.opensNewTabsNowInSettings() }
    /// Created with their tabs (never during a view update); each model is
    /// itself observable, so toolbar state follows the page.
    @ObservationIgnored var browsers: [String: BrowserTabModel] = [:]
    /// Streamed browser tabs while linked to a Mac.
    @ObservationIgnored let streamed: StreamedBrowserDirectory
    /// Browser tabs this iPhone shows itself instead of the Mac's page (Open on iPhone).
    @ObservationIgnored let native: NativeBrowserTabs
    /// Neighbour pages' web views built so far (WorkspaceTabsSource+NeighbourWebView.swift):
    /// observed, so a waiting page and its card follow its web view.
    var neighbourWebViewsBuilt = 0
    /// When the last neighbour's web view was built, to space them apart.
    @ObservationIgnored var lastNeighbourWebView: ContinuousClock.Instant?
    /// The chrome insets the pages were last laid out with, for cards. Observed, as the page size
    /// is: a card (and the dock's still of it, `TabsKitStillWatch`) reads them in its own body and is
    /// drawn again when they settle or change (a cold launch's first pass, a rotation, iPhone Duo
    /// folded or unfolded, its Workspaces list shown or hidden). A still drawn before the page's
    /// first insets kept the terminal's rows at the page's leading edge, under the list, for good.
    private(set) var lastInsets = EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)
    /// The page's top inset (the status bar and the page's top bar): the page notice sits under it.
    private(set) var pageTopInset: CGFloat = 62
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
    var hasAppearedOnScreen: Bool { hasAppeared }

    public init(store: AppStore, workspaceID: String, terminal: any TerminalTabContent = PlaceholderTerminalTabContent(),
                sessions: AgentSessionDirectory = .shared, creator: WorkspaceCreator? = nil,
                native: NativeBrowserTabs = .shared, streamed: StreamedBrowserDirectory = .shared,
                clock: any Clock<Duration> = ContinuousClock(), cardPictures: AgentCardPictureStore? = .standard) {
        self.store = store
        rasterizer = AgentCardRasterizer(pictures: cardPictures)
        self.clock = clock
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
            // The phone-side Screen Sharing tab is never a stand-in: it lists only once the screen
            // offers Screen Sharing, and while that feature is hidden it never does.
            if let chosen = store.chosenTab(for: workspace), chosen != Self.screenSharingTabID,
               !workspace.tabs.contains(where: { $0.id == chosen }) {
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
    }

    public var workspace: Workspace? { store.workspace(id: workspaceID) }

    /// The screen appeared (an action, outside any view update): remembers
    /// the opening tab and consumes this workspace's focus request. `init`
    /// already armed `focusOnOpen` from it; a page that appeared first may
    /// have used it, so this only consumes (re-arming would raise the
    /// keyboard on the next page shown).
    public func opened() {
        hasAppeared = true
        usageOnScreen = true
        noteUsage()
        rasterizer.kept?.quiet = { [weak self] in self.map { !$0.gridShown || $0.gridIdle } ?? false }
        preloadCardPictures()
        scheduleCardsAhead()
        browserCardsStarted = 0
        scheduleBrowserCards()
        // Only a listed choice is remembered: a stand-in shown while the chosen tab is missing
        // (a partial list after a lag) would replace it for good.
        if let selectedTabID, selectedTabID != Self.screenSharingTabID, isListed(selectedTabID) {
            store.noteOpened(tabID: selectedTabID, in: workspaceID)
        }
        store.workspaceOnScreen = store.resolvedWorkspaceID(workspaceID)
        // Back from a page pushed over this one: a notice's clock runs again.
        armCloseNoticeClock()
        // `init` already opened on the requested tab: the next open starts where this screen is left.
        store.takeRequestedTab(workspaceID)
        _ = store.takeFocusOnOpen(workspaceID)
        if !watchingLinkedTabs {
            watchingLinkedTabs = true
            watchLinkedTabs()
        }
        #if DEBUG
        runNewTabProbe()
        #endif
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
    public var tabs: [TabsKitTab] {
        flushStale()
        return listedTabs
    }
    private var listedTabs: [TabsKitTab] = []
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
            // A close the Mac said (`AppStore.noteClosed`) lands what shows at once.
            _ = store.closedRevision
            // The link is read too: the held tab (`holdSelectedTab`) is let go only while it is up,
            // and a missing workspace (+ClosedUnderYou) only once its Mac is linked.
            let macID = workspace?.macID ?? workspaceSnapshot?.macID
            return (workspace, workspace.flatMap { store.openingTab(for: $0)?.id },
                    macID.map { store.macConnection[$0] == .connected } ?? false)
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
        // What shows closed on the Mac: the page lands, or the screen leaves (+ClosedUnderYou).
        guard landIfClosed(published, linked: linked) else { return }
        // A notice waiting under the connection's line gets its clock when the Mac is back.
        syncCloseNoticeClock()
        // A request that arrives while the screen is up is taken here only when the tab on screen
        // is gone (a new workspace's placeholder tab became the Mac's real one). Otherwise it is
        // for the next screen of this workspace, which opens on it and takes it in `opened()`. A
        // link or notification to this workspace while this screen is up never builds that next
        // screen: it comes as `AppStore.showInPlace` (`showLinkedTab`).
        if hasAppeared, let published, let opening, store.requestedTabByWorkspace[published.id] == opening,
           !published.tabs.contains(where: { $0.id == selectedTabID }) {
            selectedTabID = opening
            // Taken outside this rebuild (an action), so the next open starts where this screen is left.
            Task { @MainActor [store] in store.takeRequestedTab(published.id) }
        }
        // A terminal the Mac lists under another tab id is the same tab: before the hold reads it as closed.
        followMovedTerminals(in: published)
        let workspace = holdSelectedTab(in: withNewTabsNow(published), linked: linked)
        workspaceSnapshot = workspace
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
        // The phone-side Screen Sharing tab (Open as Tab), after the Mac's tabs.
        if isScreenSharingTabListed { next.append(screenSharingKitTab) }
        if next != listedTabs { listedTabs = next }
        if isSingleTab != (next.count == 1) { isSingleTab = next.count == 1 }
        if preparingCards { prepareTerminalCards(workspace.tabs) }
        noteUsage()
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
    /// entry, as on the Mac (New Agent Chat: its default agent); another agent or
    /// model is the new chat's own composer picker.
    public var newTabOptions: [TabsKitNewTabOption] {
        guard let workspace = workspaceSnapshot, let creator else { return [] }
        let kinds = creator.backend.tabKinds(on: workspace.macID)
        var options: [TabsKitNewTabOption] = []
        for kind in kinds {
            var option = Self.option(kind)
            // The Mac's default agent: the person's most used agents' trio (none: buddy stays).
            if kind == .agentChat { option.agents = newChatTrios.agents(mac: workspace.macID) }
            options.append(option)
        }
        // Launch Claude Teams and Launch Codex Teams (the Mac's palette rows): a terminal that
        // runs the team, while this Mac opens terminals for the phone. Each only while its
        // feature shows (UnfinishedFeature, hidden for v1).
        options += Self.teamsOptions(opensTerminals: kinds.contains(where: { if case .terminal = $0 { true } else { false } }),
                                     launchesTeams: chatsBackend != nil, defaults: featureDefaults)
        for (kind, _) in creator.backend.unavailableTabKinds(on: workspace.macID)
        where !kinds.contains(where: { $0.family == kind.family }) {
            var option = Self.option(kind)
            option.id = Self.unavailablePrefix + option.id
            options.append(option)
        }
        if offersScreenSharing { options.append(Self.screenSharingOption) }
        return options
    }

    /// Each Mac's New Agent Chat trio (+ › New Agent Chat, the palette's rows); tests set their own.
    @ObservationIgnored var newChatTrios: NewChatTrios = .shared

    static let teamsPrefix = "teams:"
    /// Where the unfinished features' DEV switches are read (`UnfinishedFeature`); tests set their own.
    @ObservationIgnored var featureDefaults: UserDefaults = .standard

    /// + › Launch Claude Teams and Launch Codex Teams: while the Mac opens terminals for the phone
    /// and launches teams, each whose feature shows (`AgentTeamsLaunch.offered`).
    static func teamsOptions(opensTerminals: Bool, launchesTeams: Bool, defaults: UserDefaults) -> [TabsKitNewTabOption] {
        guard opensTerminals, launchesTeams else { return [] }
        return AgentTeamsLaunch.offered(in: defaults).map(teamsOption)
    }

    static func teamsOption(_ teams: AgentTeamsLaunch) -> TabsKitNewTabOption {
        TabsKitNewTabOption(id: teamsPrefix + teams.rawValue, title: teams.title, systemImage: teams.systemImage, kind: .terminal)
    }

    /// Signed in with Screen Sharing set up: + offers the Mac's screen. Signed out, an open
    /// Screen Sharing tab is not listed.
    public var offersScreenSharing = false {
        didSet {
            guard offersScreenSharing != oldValue else { return }
            refreshTabs()
            if !offersScreenSharing { screenSharingHidden() }
        }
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

    static func option(_ kind: NewTabKind) -> TabsKitNewTabOption {
        switch kind {
        case .agent(let start):
            let id = start == .macDefault ? "agent" : "agent:\(start.harness ?? "")|\(start.model ?? "")"
            // An explicit agent draws its logo; the Mac's default agent, buddy.
            return TabsKitNewTabOption(id: id, title: newAgentChatTitle,
                                       systemImage: WorkspaceTab.agentMark(start.harness) ?? CmuxSymbol.agent, kind: TabsKitTabKind("agent"))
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

    // MARK: The Mac's agents

    /// The Mac's agents as this workspace read them last (``agentChoices()``), when, the read in
    /// flight, and the chats reading them.
    @ObservationIgnored private var knownAgents: [AgentHarnessChoice] = []
    @ObservationIgnored private var agentsAskedAt: Date?
    @ObservationIgnored private var agentsReader: NewChatPicker?
    @ObservationIgnored private var agentListeners: [UUID: AsyncStream<[AgentHarnessChoice]>.Continuation] = [:]

    /// The Mac's agents and their models (``agentChoices()``).
    public func agentCatalog() async throws -> AgentCatalog {
        guard let workspace, let creator else { throw WorkspaceCreationError("Connect to \(macName) first.") }
        return try await creator.backend.agentCatalog(on: workspace.macID)
    }

    func kitTab(_ tab: WorkspaceTab, in workspace: Workspace) -> TabsKitTab {
        var kit = kitFields(tab, in: workspace)
        // A Mac tab that took over a tab opened here keeps that tab's views: nothing moves.
        if let viewID = newTabViewIDs[tab.id] { kit.viewID = viewID }
        return kit
    }

    private func kitFields(_ tab: WorkspaceTab, in workspace: Workspace) -> TabsKitTab {
        switch tab.kind {
        case .agent:
            // A new session takes its title from the agent, or its first prompt, after a turn.
            let session = AgentSessionDirectory.shared.existingStore(id: tab.id, macID: workspace.macID)?.displayTitle ?? tab.subtitle ?? tab.title
            return TabsKitTab(
                id: tab.id, kind: TabsKitTabKind("agent"), title: session, subtitle: "\(tab.title) · \(workspace.title)",
                systemImage: tab.isPinned ? "pin.fill" : tab.systemImage,
                address: .title(session, subtitle: "\(tab.title) · \(workspace.title)"),
                // Back leaves the workspace: the tab has no history of its own.
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu],
                pageColor: CmuxMobileChatBackdrop.topColor()
            )
        case .terminal:
            let directory = tab.subtitle ?? workspace.directory
            // "Reattaching…" replaces the directory in the pill only after a slow reattach (P5).
            let status = terminal.statusSubtitle(for: tab)
            return TabsKitTab(
                id: tab.id, kind: .terminal, title: tab.title, subtitle: directory,
                systemImage: tab.isPinned ? "pin.fill" : tab.systemImage,
                address: .title(tab.title, subtitle: status ?? directory, monospaced: status == nil),
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu],
                statusBarStyle: .lightContent,
                // Its chat face (Show Chat) is the chat's backdrop.
                pageColor: showsChatFace(tab, in: workspace) ? CmuxMobileChatBackdrop.topColor()
                    : terminal.pageBackground(for: tab, in: workspace)
            )
        case .browser:
            // A tab opened here before its Mac made it (+NewTabNow) has only its local page.
            let model: (any BrowserTabState)? = tab.isProvisional ? browsers[tab.id]
                : native.model(tab: tab.id, macID: workspace.macID)
                ?? streamed.model(tab: tab.id, url: tab.url, macID: workspace.macID) ?? browsers[tab.id]
            // A new tab's about:blank is no address: the field reads "Search or enter website",
            // never "about:blank" (VoiceOver read it after a navigation, parity finding 4).
            let url = (model?.url ?? tab.url).flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            // Safari's short label: the host, or a local file's name (a file: URL has no host,
            // and its full path overflowed the collapsed pill).
            let host = url.map(TabsKitAddress.displayLabel(for:)) ?? ""
            // A streamed page's own background (`rb.page` `background`, one steady color).
            let streamedColor = (model as? StreamedBrowserModel)?.topColor
            return TabsKitTab(
                id: tab.id, kind: .web, title: Self.browserTitle(model?.title, fallback: tab.title, url: url, label: host),
                subtitle: host, systemImage: tab.isPinned ? "pin.fill" : "globe",
                address: url == nil ? .placeholder("Search or enter website") : .url(display: host, editingText: url?.absoluteString ?? ""),
                // Back walks the page history first, then leaves the workspace.
                navigation: TabsKitNavigationState(canGoBack: true, canGoForward: model?.canGoForward ?? false,
                                                   isLoading: model?.isLoading ?? false, progress: model?.progress ?? 1,
                                                   canGoBackInPage: model?.canGoBack ?? false),
                // With the horizontal tabs the bottom row (`BrowserBottomRow`) has the page's ‹ ›.
                features: [.web, .accessoryHistory],
                // The status bar sits over a streamed page's background: its clock reads over it.
                statusBarStyle: streamedColor.map { TabsKitStatusBarStyle(over: UIColor(cgColor: $0)) },
                // The page's own top color runs up under the horizontal tabs' bar.
                pageColor: (model as? BrowserTabModel)?.topColor.map { Color(uiColor: $0) }
                    // A streamed page's background, as the Mac reads it from the page.
                    ?? streamedColor.map { Color(cgColor: $0) }
            )
        case .simulator:
            // A Mac phone tab: no address or page history; Back leaves the workspace.
            return TabsKitTab(
                id: tab.id, kind: .web, title: tab.title, subtitle: "Simulator",
                systemImage: tab.isPinned ? "pin.fill" : "iphone",
                address: .title(tab.title, subtitle: "Simulator on \(macName)"),
                navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
                features: [.history, .pageMenu],
                statusBarStyle: .lightContent,
                pageColor: .black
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
        selectedTabID = id
        store.noteOpened(tabID: id, in: workspaceID)
        if heldTranscriptTab != nil { holdActiveTranscript(true) }
        CmuxMobileTheme.standard.haptics.selection()
    }

    /// Watches for a link or a tapped notification to a tab of this workspace while this screen
    /// is up (`AppStore.showInPlace`), from its first appearance until it goes.
    @ObservationIgnored private var watchingLinkedTabs = false

    private func watchLinkedTabs() {
        let linked = withObservationTracking { store.shownTab(in: workspaceID) } onChange: { [weak self] in
            // Outside the change, and outside any view update: showing the tab writes state the screen reads.
            Task { @MainActor [weak self] in self?.watchLinkedTabs() }
        }
        if let linked { showLinkedTab(linked) }
    }

    /// A link or a tapped notification to a tab of this workspace while this screen is up: the
    /// tab shows here, in place, as the palette's Go to Tab shows one, with nothing of the
    /// workspace's own over it (the grid, a pushed page, a sheet). The shell never builds a second
    /// screen of this workspace for it (`WorkspacePageStep`): that screen would share this one's
    /// terminal hosts and size claims, and this one's teardown would end them.
    func showLinkedTab(_ id: String) {
        store.takeShownTab(workspaceID)
        // Shown here: the next screen of this workspace opens where this one is left.
        store.takeRequestedTab(workspaceID)
        if workspaceTab(id) == nil { refreshTabs() }
        guard workspaceTab(id) != nil else { return }
        closeCovers()
        if selectedTabID != id {
            ConnectTimeline.shared.event("tab_activate", detail: id)
            selectedTabID = id
            if heldTranscriptTab != nil { holdActiveTranscript(true) }
        }
        store.noteOpened(tabID: id, in: workspaceID)
        // The screen leaves the grid for it (`WorkspaceScreen`).
        openedTab = id
    }

    /// Closes what of this workspace is over its page, as leaving the page would: a pushed page
    /// (Screens, Panes, a group's page, the Chats list) with its own questions, and every sheet,
    /// alert and dialog `sheetCoversPage` counts. Each is cancelled, never confirmed.
    func closeCovers() {
        if route != nil { route = nil }
        if renamingScreen != nil { renamingScreen = nil }
        if pendingLayoutUndo != nil { pendingLayoutUndo = nil }
        if showsAgentChats { showsAgentChats = false }
        if palette != nil { palette = nil }
        if showingScreenSharing { showingScreenSharing = false }
        if movingTab != nil { movingTab = nil }
        if addingToGroupTab != nil { addingToGroupTab = nil }
        if savedGroupsChooser != nil { savedGroupsChooser = nil }
        if renamingTab != nil { renamingTab = nil }
        // The grid's More, about the workspace: its questions go unanswered too.
        if renamingWorkspace != nil { renamingWorkspace = nil }
        if groupingWorkspace != nil { groupingWorkspace = nil }
        if closingWorkspace != nil { closingWorkspace = nil }
        if choosingWorkspaceIcon != nil { choosingWorkspaceIcon = nil }
        // The close's question waits on the person's answer: answered "no", the tab stays.
        resolvePendingClose(false)
        if forkingTab != nil { forkingTab = nil }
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
        guard await confirmClose([tab], in: workspace) else { return false }
        return await closeConfirmed(tab, in: workspace)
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
        closingHere.insert(id)
        defer { closingHere.remove(id) }
        guard let creator else {
            show("Connect to \(macName) first.")
            CmuxMobileTheme.standard.haptics.error()
            return false
        }
        do {
            try await creator.backend.closeTab(tab, in: workspace)
        } catch {
            show(TabNotice(action: .close(title: tab.title), macName: macName, reason: Self.message(error)))
            CmuxMobileTheme.standard.haptics.error()
            return false
        }
        let next = removeTabHere(id)
        // The kit reads `tabs` as soon as this returns (Safari's timing).
        refreshTabs()
        dropDraft(id)
        surfaces[id] = nil
        browsers[id] = nil
        streamed.drop(tab: id, macID: store.workspace(id: workspaceID)?.macID)
        native.drop(tab: id, macID: store.workspace(id: workspaceID)?.macID)
        if tab.kind == .agent { dropCardPicture(id, macID: workspace.macID) }
        // Only the closed tab moves the choice: one that is only missing for now (a partial
        // list) comes back on screen when it is listed again.
        if selectedTabID == id || selectedTabID == nil {
            selectedTabID = next?.id
            if let next { store.noteOpened(tabID: next.id, in: workspaceID) }
        }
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
    @ObservationIgnored private(set) var sceneActive = true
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
    /// The symbol before ``toastText``: the warning triangle for a tab that could not be opened,
    /// closed or moved (most of what it says), a checkmark or an info circle for a line that
    /// reports what was done ("Moved “zsh” to “cmux”.") or a plain fact (T64).
    public private(set) var toastSymbol = ToastSymbol.warning
    /// TabsKit's own toast is never used: it draws at the top, over the title and Back
    /// (upstream request U6), so the kit always sees no notice.
    public var notice: String? { nil }
    public func clearNotice() { toastText = nil }

    /// `symbol`: ``ToastSymbol/warning`` unless the line reports something done or a plain fact.
    func show(_ text: String, symbol: String = ToastSymbol.warning) {
        toastSymbol = symbol
        toastText = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: ToastDismissal.lifetime(for: text))
            if self?.toastText == text { withAnimation(.default.unlessReduceMotion) { self?.clearNotice() } }
        }
    }

    #if DEBUG
    /// `-cmux-mobile-toast-demo`: a workspace toast that stays until dismissed (placement and
    /// gesture captures). Never a refusal: a refused tab shows no toast (I37).
    func showDemoToast() {
        toastSymbol = ToastSymbol.done
        toastText = "Opened in a new tab."
    }
    #endif

    /// The short line in the toast; the Mac's reason goes to the log only.
    func show(_ notice: TabNotice) {
        tabsLog.error("tab request refused on \(self.macName, privacy: .public): \(notice.detail, privacy: .public)")
        show(notice.text)
    }

    /// A new tab the Mac would not open (New Tab beside a tab, Duplicate Tab, a page's or a
    /// terminal's link, Open Address in New Tab): nothing is added and nothing is drawn, no
    /// toast, card or alert (Aziz, I37 2026-12-03: "I don't like these designs and use of these
    /// alerts"). The Mac's New Tab shows nothing either. The error haptic says it didn't
    /// happen; the Mac's reason goes to the log.
    func refusedTab(_ title: String, _ error: any Error) {
        tabsLog.error("\(title, privacy: .public) refused on \(self.macName, privacy: .public): \(Self.message(error), privacy: .public)")
        CmuxMobileTheme.standard.haptics.error()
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
    func beginTab(_ option: TabsKitNewTabOption) -> TabsKitTab.ID? {
        if option.id == Self.screenSharingOption.id {
            // Hidden (UnfinishedFeature.screenSharing) or signed out: + never lists it; a stale
            // option opens nothing.
            guard offersScreenSharing else { return nil }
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
        // The paged strip's pick opens its tab here now; the Mac's takes it over (+NewTabNow).
        if opensNewTabsNow, let kind = Self.openableNow(option), creator != nil {
            if let id = openNewTabNow(option, kind: kind) { openedTab = id }
            return nil
        }
        // One tab at a time; a second request says so instead of doing nothing (full verify D8).
        if let pending = pendingTabTitle {
            tabsLog.info("tab request \(option.id, privacy: .public) while \(pending, privacy: .public) is opening")
            show(Self.stillOpening(pending))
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

    /// The new-tab option being created on the Mac ("New Claude Chat"), or nil. When it ends, opened
    /// or refused, the "Still opening" toast a second request got while it waited is withdrawn: it
    /// no longer holds, and a refused tab shows no toast (I37).
    public internal(set) var pendingTabTitle: String? {
        didSet {
            if pendingTabTitle == nil, let oldValue, toastText == Self.stillOpening(oldValue) { clearNotice() }
        }
    }

    /// The toast a request gets while `pending` opens: one tab at a time (full verify D8).
    static func stillOpening(_ pending: String) -> String { "Still opening \(pending). Try again once it's open." }
    /// A tab the Mac just created and this phone made active: the screen leaves the
    /// grid for it, then clears this.
    public var openedTab: TabsKitTab.ID?

    /// Asks the Mac for the tab and waits for it. Nothing is added here before the Mac
    /// answers; a refusal changes nothing and draws no card, alert or toast (Aziz, I37). The Mac's
    /// reason goes to the log.
    /// `provisional`: the local tab (+NewTabNow) the Mac's tab takes over; the reason is kept for
    /// it (`newTabNowRefusals`), and a chat says it when a send comes back to its composer.
    func requestTab(_ option: TabsKitNewTabOption, openingAs provisional: String? = nil) async -> TabsKitTab.ID? {
        func refuse(_ text: String) {
            tabsLog.error("tab request \(option.id, privacy: .public) refused on \(self.macName, privacy: .public): \(text, privacy: .public)")
            if let provisional { newTabNowRefusals[provisional] = text }
        }
        guard let workspace = store.workspace(id: workspaceID) else {
            refuse("This workspace is no longer on \(macName).")
            return nil
        }
        guard let creator, !creator.backend.tabKinds(on: workspace.macID).isEmpty else {
            refuse("Connect to \(macName) first.")
            return nil
        }
        let kind = Self.kind(of: option)
        let tab: WorkspaceTab
        let asked = Self.uptime
        do {
            // A chat the Mac refused for its folder's trust asks the person first (T45).
            tab = try await creator.askingTrust { try await creator.backend.createTab(kind, in: workspace) }
            #if DEBUG
            // The live rig holds the answer, so the Mac's list names the tab first (+NewTabNow).
            if provisional != nil, let delay = Double(ProcessInfo.processInfo.environment["CMUX_MOBILE_NEWTAB_ANSWER_DELAY"] ?? "") {
                try? await Task.sleep(for: .seconds(delay))
            }
            #endif
            // T-TABS-06 timing: the Mac's create and list (the page's attach
            // and first output follow in the terminal log).
            if let provisional { TabLaunchTrace.shared.mark(provisional, "mac_listed") }
            tabsLog.notice("new tab \(tab.id, privacy: .public) (\(option.id, privacy: .public)) listed by the Mac \(Int((Self.uptime - asked) * 1000), privacy: .public) ms after the pick")
        } catch let error as WorkspaceCreationError where error.isForPerson {
            refuse(named(error.message))
            if provisional == nil { CmuxMobileTheme.standard.haptics.error() }
            return nil
        } catch {
            // Words for no person (a transport or daemon line): the log has them; the chat's line
            // says only that the Mac didn't start it (`askMac`'s plain line).
            tabsLog.error("tab request \(option.id, privacy: .public) failed on \(self.macName, privacy: .public): \(Self.message(error), privacy: .public)")
            if provisional == nil { CmuxMobileTheme.standard.haptics.error() }
            return nil
        }
        // The mock keeps tabs in its own store; a live Mac's list already has it.
        if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == tab.id }) != true {
            store.appendTab(tab, to: workspaceID)
        }
        let id = tab.id
        if let provisional {
            // Gone meanwhile (the person closed it): the Mac's tab stays a tab like any other.
            guard newTabsNow[provisional] != nil else { refreshTabs(); return id }
            if tab.kind == .browser, streamed.isLive { placeNewBrowserTab(tab, announce: false) }
            bindNewTabNow(provisional, to: tab)
            return id
        }
        if tab.kind == .browser, !streamed.isLive, browsers[id] == nil { browsers[id] = BrowserTabModel(url: tab.url) }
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
                surface.text = Self.carriedDraft(early.text, into: surface.text)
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

    /// The placeholder's draft carried into the Mac's tab's composer: both kept (the placeholder's
    /// first), never one dropped. Before, a composer that already held text lost the placeholder's.
    nonisolated static func carriedDraft(_ early: String, into current: String) -> String {
        if current.isEmpty { return early }
        if early.isEmpty || current == early { return current }
        return early + "\n\n" + current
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
        // `/fork` and an earlier prompt's Edit and Resend open their copy as a tab beside it.
        surface.tabActions = AgentChatTabActions(
            fork: { [weak self] in await self?.fork(id) },
            editAndResend: { [weak self] seq, prompt in await self?.editAndResend(id, through: seq, prompt: prompt) ?? false },
            // The who-else card's session chips: that chat as a tab here, as the Chats list opens one.
            openSession: { [weak self] sessionID, harness, title in
                let chat = AgentChatListing(id: sessionID, title: title, harness: harness, cwd: "", status: "idle", updatedAt: nil, archived: false)
                if let refusal = await self?.openAgentChat(chat) { self?.show(refusal) }
            },
            // The composer's Fork Conversation…: the tab menu's question of where the copy opens.
            forkTo: { [weak self] in self?.askForkDestination(id) },
            // A started chat's message on another agent's model: this tab goes on there.
            switchAgent: { [weak self] start, request, prompt, attachments in
                await self?.switchAgent(id, to: start, request: request, prompt: prompt, attachments: attachments) ?? false
            },
            agents: { [weak self] in self?.agentChoices() ?? AsyncStream { $0.finish() } }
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

    private func scheduleTabRefresh(_ id: String) {
        if gridShown, !gridIdle {
            heldTabRefreshes.insert(id)
            return
        }
        Task { @MainActor [weak self] in self?.refreshTab(id) }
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
        if tab.isProvisional { return localBrowser(tab) }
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
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            if !streamed.isLive, browsers[opened.id] == nil { browsers[opened.id] = BrowserTabModel(url: opened.url) }
            if streamed.isLive { placeNewBrowserTab(opened, announce: !request.opensInBackground) }
            if request.opensInBackground {
                show("Opened in a new tab.", symbol: ToastSymbol.done)
            } else {
                activate(opened.id)
                openedTab = opened.id
            }
            return opened.id
        } catch {
            refusedTab("New Browser Tab", error)
        }
        return nil
    }

    /// A Mac phone tab's simulator, streamed while linked (nil otherwise).
    func simulator(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        streamed.simulatorModel(tab: tab.id, macID: store.workspace(id: workspaceID)?.macID)
    }

    func existingBrowser(_ id: String) -> BrowserTabModel? { browsers[id] }

    func localBrowser(_ tab: WorkspaceTab) -> BrowserTabModel {
        if let model = browsers[tab.id] { return model }
        let model = BrowserTabModel(url: tab.url)
        watchPhoneCard(model, tabID: tab.id)
        browsers[tab.id] = model
        // Its title and progress feed the tab (`kitTab`), which was built without it.
        scheduleTabRefresh(tab.id)
        return model
    }

    private func dropLocalBrowser(_ id: String) {
        browsers.removeValue(forKey: id)?.pause()
    }

    /// A browser tab opened here (+NewTabNow): its page, blank, ready for an address.
    func openLocalBrowser(_ id: String) { browsers[id] = BrowserTabModel(url: nil) }

    /// The local tab `from`'s page is the Mac's tab `to`'s: kept when the page is this phone's,
    /// let go when the Mac streams it.
    func moveLocalBrowser(from: String, to: String) {
        guard browsers[from] != nil else { return }
        if streamed.isLive { return dropLocalBrowser(from) }
        browsers[to] = browsers.removeValue(forKey: from)
    }

    /// The local tab `from`'s chat composer (text, focus, attachments) is the Mac's tab `to`'s,
    /// and so is its draft.
    func moveSurface(from: String, to: String) {
        guard let surface = surfaces.removeValue(forKey: from) else { return }
        surfaces[to] = surface
        guard let drafts, let macID = store.workspace(id: workspaceID)?.macID else { return }
        let old = ComposerDraftStore.key(macID: macID, tabID: from)
        let key = ComposerDraftStore.key(macID: macID, tabID: to)
        drafts.clear(old)
        drafts.save(surface.text, for: key)
        surface.onTextChange = { [weak drafts] text in drafts?.save(text, for: key) }
        // The local chat goes; the Mac's chat is made for the tab on its next read.
        sessions.invalidate(id: from, macID: macID)
    }

    /// A local tab closed before its Mac made it: its composer, page and chat go.
    func surfacesDrop(_ id: String) {
        surfaces.removeValue(forKey: id)
        dropLocalBrowser(id)
        dropDraft(id)
        if let macID = store.workspace(id: workspaceID)?.macID { sessions.invalidate(id: id, macID: macID) }
    }

    // MARK: Content

    public func content(for kit: TabsKitTab, context: TabsKitContentContext) -> some View {
        WorkspaceTabPage(source: self, tabID: kit.id, context: context)
    }

    public func card(for kit: TabsKitTab) -> some View {
        WorkspaceTabCard(source: self, tabID: kit.id)
    }

    public func accessory(for kit: TabsKitTab, context: TabsKitContentContext) -> some View {
        WorkspaceTabAccessory(source: self, tabID: kit.id, context: context)
    }

    func remember(_ insets: EdgeInsets, pageSize: CGSize) {
        if insets != lastInsets { lastInsets = insets }
        if insets.top != pageTopInset { pageTopInset = insets.top }
        rememberPageSize(pageSize)
        // The page size is known: the browser cards' pictures kept for it are read (+BrowserCards).
        loadBrowserCards()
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
    @ObservationIgnored let rasterizer: AgentCardRasterizer
    /// A grid card's width over the page's (TabsKit's two-column card, or a
    /// lone tab's larger card): the resolution an agent card's picture is drawn at.
    var cardScale: CGFloat {
        let w = max(1, pageWidth)
        return isSingleTab ? (w * 2 / 3).rounded() / w : ((w - 48) / 2).rounded(.down) / w
    }
    /// One tab listed (TabsKit draws its card larger).
    private(set) var isSingleTab = false
    @ObservationIgnored var gridShown = false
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
        // Under a page: the card is drawn ahead of the grid, when the page rests.
        if !gridShown { scheduleCardsAhead() }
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
        if let feed = cardFeeds[tab.id], feed.store === store { return feed }
        let feed = AgentCardFeed(store: store)
        feed.onStale = { [weak self] in self?.chatChanged() }
        cardFeeds[tab.id] = feed
        // Its picture on disk, read ahead of the card (`preloadCardPictures`), is its picture at once.
        feed.pictureID = cardPictureID(tab.id, macID: workspace.macID)
        rasterizer.made(feed)
        return feed
    }

    /// The pictures kept on disk for the chats nearest the open tab are read into memory ahead
    /// of their cards, off the main thread and one at a time, as many as memory holds
    /// (`AgentCardRasterizer.limit`): the first grid of a launch shows them from its first
    /// frame. No chat is read for it. The open tab's own card is its page, zooming.
    func preloadCardPictures() {
        guard let kept = rasterizer.kept, let workspace = workspaceSnapshot else { return }
        if kept.quiet() == false { return }
        let tabs = workspace.tabs
        let active = tabs.firstIndex { $0.id == activeTabID } ?? 0
        let ids = AgentCardsAhead.order(agent: tabs.map { $0.kind == .agent }, active: active, limit: rasterizer.limit)
            .filter { cardFeeds[tabs[$0].id] == nil }
            .compactMap { cardPictureID(tabs[$0].id, macID: workspace.macID) }
        kept.preload(ids, looks: nil, made: { [weak self] id in self?.cardFeeds[id.tabID] != nil },
                     room: { [weak self] in self?.rasterizer.hasRoom ?? false })
    }

    private func setCardsFollow(shown: Bool? = nil, scrolling: Bool? = nil) {
        if let shown { gridShown = shown }
        if let scrolling { gridScrolling = scrolling }
        if shown != nil { noteUsage() }
        let open = Set(workspaceSnapshot?.tabs.map(\.id) ?? [])
        for id in cardFeeds.keys where !open.contains(id) {
            if let feed = cardFeeds.removeValue(forKey: id) { rasterizer.drop(feed) }
        }
        // Following resumes one card per frame (`followCards`).
    }

    public func overviewWillAppear() {
        // The cards show their chats as they are now from the first frame.
        setCardsFollow(shown: true)
        stopCardsAhead()
        // A new visit of the grid: its zoom runs with no capture, and its captures count from here.
        stopBrowserCards()
        browserCardsStarted = 0
        leavingGrid = false
        loadBrowserCards()
        holdActiveTranscript(true)
        // Nearest the open tab first (the grid opens scrolled to it): the order their cards
        // ask the Mac for a screen with no frame, one at a time.
        let all = workspace?.tabs ?? []
        let open = all.firstIndex { $0.id == activeTabID } ?? 0
        let inactive = all.indices.filter { all[$0].kind == .terminal && all[$0].id != activeTabID }
            .sorted { (abs($0 - open), $0) < (abs($1 - open), $1) }.map { all[$0] }
        if !inactive.isEmpty { terminal.overviewWillAppear(inactive: inactive) }
        guard let id = activeTabID else { freezeStreams(true); return }
        let active = workspaceTab(id)
        // A streamed page holds still from the first shrinking frame; its snapshot
        // below is the held frame.
        freezeStreams(true)
        // A page opened on this iPhone takes its picture as it is held (`holdNativePage`).
        if let tab = active, tab.kind == .browser, ownWebPage(tab) == nil { browser(tab).takeSnapshot() }
        if let tab = active, tab.kind == .simulator, let model = simulator(tab) { model.takeSnapshot() }
        if let tab = workspaceTab(id), tab.kind == .terminal { terminal.overviewWillAppear(active: tab) }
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
        holdNativePage(freeze)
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

    /// The page opened on this iPhone that holds its frame while the grid shows.
    @ObservationIgnored private var heldNativePage: BrowserTabModel?

    /// The tab's page when it is this iPhone's own web view and already made: a page the person
    /// put on the iPhone, or a tab's local page while the Mac streams none. Never makes one.
    func ownWebPage(_ tab: WorkspaceTab) -> BrowserTabModel? {
        guard tab.kind == .browser else { return nil }
        if let native = nativeBrowser(tab) { return native }
        return streamModel(tab) == nil ? existingBrowser(tab.id) : nil
    }

    /// The active tab's own web page holds the picture it shows (`BrowserTabModel.holdFrame`)
    /// from the page's first shrinking frame and through the grid. Before, it was the one page
    /// that stayed live as its card: a video kept playing inside the card on the grid.
    private func holdNativePage(_ hold: Bool) {
        let page = hold ? activeTabID.flatMap(workspaceTab).flatMap(ownWebPage) : nil
        if let held = heldNativePage, held !== page { held.holdFrame(false) }
        heldNativePage = page
        page?.holdFrame(true)
    }

    /// A zoom heads from the grid to a page: the web page is live again as it starts to grow, as
    /// Safari's is. Turned back to the grid, it holds a new picture. The streamed pages keep
    /// theirs until a page has settled (`freezeStreams`).
    public func overviewLeavingChanged(_ leaving: Bool) {
        // A card opens: the capture in flight ends before its page asks the Mac for anything.
        leavingGrid = leaving
        if leaving { stopBrowserCards() }
        terminal.overviewLeavingChanged(leaving)
        guard freezesStreams else { return }
        if leaving {
            heldNativePage?.holdFrame(false)
        } else {
            holdNativePage(true)
        }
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
        guard let tab = workspaceTab(id), tab.kind == .browser else { return true }
        // A neighbour waiting for its web view shows its card (+NeighbourWebView).
        if defersWebView(tab) { return false }
        guard let model = streamModel(tab) else { return true }
        return !model.coversWithSnapshot
    }

    /// A web page on this iPhone (its own web view: opened here, or never the Mac's) that can still
    /// zoom out keeps a pinch that starts on it, as Safari does; read as the fingers come down. The
    /// Mac's mirrored page, a terminal and a chat answer false: their pinch keeps opening the grid.
    public func contentCanZoomOut(_ id: TabsKitTab.ID) -> Bool {
        guard let tab = workspaceTab(id), tab.kind == .browser else { return false }
        // The page on screen, picked as `kitFields` picks it: a tab opened here before its Mac made
        // it has only its local page, even in a linked workspace.
        let model = tab.isProvisional ? browsers[tab.id]
            : nativeBrowser(tab) ?? (streamModel(tab) == nil ? browsers[tab.id] : nil)
        guard let scroll = model?.webView.scrollView else { return false }
        return Self.canZoomOut(scroll)
    }

    static func canZoomOut(_ scroll: UIScrollView) -> Bool {
        TabsKitPageZoom.canZoomOut(zoomScale: scroll.zoomScale, minimumZoomScale: scroll.minimumZoomScale)
    }

    /// A card touched or lifted, or a toolbar swipe heading to `id`: a terminal tab starts its
    /// Mac attach now (`TerminalTabContent.attachAhead`), so its page shows the Mac's screen
    /// in its first frames. A tab that shows its chat face needs no terminal attach.
    public func warmAhead(_ id: TabsKitTab.ID) {
        // A browser neighbour still waiting for its web view builds it now, ahead of the landing.
        // Not from the grid: a card's touch is the start of its zoom, and the first web view of a
        // launch held the main thread 280 ms between the finger and the zoom's first frame
        // (2026-12-14). The card zooms as its picture and the page, web view included, is built
        // once the zoom has landed (TabsKit's `LandingPage`).
        if workspaceTab(id)?.kind == .browser {
            if !freezesStreams { buildNeighbourWebView(id) }
            return
        }
        guard let workspace, let tab = workspaceTab(id), tab.kind == .terminal,
              !showsChatFace(tab, in: workspace) else { return }
        terminal.attachAhead(for: tab, in: workspace)
    }

    /// `id` was left while its page may still be drawn beside the strip's new tab: its card is
    /// taken again from that page (a terminal's still off the main thread, a browser's snapshot)
    /// and an agent card catches up with its chat, so the quick slide's frozen preview of it is
    /// the tab as it was left, not as the grid last saw it.
    /// A chat: its preview is a page of transcript (80 to 110 ms to build) that changes with every
    /// token of a streaming answer, and its page is plain views the screen copy holds whole.
    public func capturesLivePage(for id: TabsKitTab.ID) -> Bool {
        workspaceTab(id)?.kind == .agent
    }

    public func refreshCardStill(for id: TabsKitTab.ID) {
        guard let tab = workspaceTab(id) else { return }
        switch tab.kind {
        case .terminal: terminal.refreshCardStill(for: tab)
        case .agent: cardFeeds[id]?.catchUp()
        // Only a page that exists: a card never makes a web view or a stream.
        case .browser: existingBrowser(id)?.takeSnapshot()
        case .simulator: simulator(tab)?.takeSnapshot()
        }
    }

    /// The overview scrolled under the finger that touched a card: that tab is not opening.
    public func letGoWarmAhead() {
        terminal.letGoAttachAhead()
    }

    public func overviewVisibilityChanged(_ visible: Bool) {
        setCardsFollow(shown: visible)
        if !visible {
            gridIdle = false
            holdActiveTranscript(false)
            freezeStreams(false)
            followCards(false)
            flushHeldTabRefreshes()
            // A page covers the grid: the cards around it are kept ready from here, and the
            // pictures drawn in the grid's last moments go to disk.
            rasterizer.kept?.drain()
            preloadCardPictures()
            scheduleCardsAhead()
            leavingGrid = false
            scheduleBrowserCards()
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
        // Browser cards with no picture take one while the grid rests (+BrowserCards).
        if idle { scheduleBrowserCards() } else if gridShown { stopBrowserCards() }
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
        // Pictures drawn before the grid moved go to disk now that it rests.
        if idle { rasterizer.kept?.drain() }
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
                scale: template.scale, layoutScale: template.layoutScale, textSize: template.textSize)
            if !rasterizer.isDone(feed, key), rasterizer.hasRoom(for: feed) { return (feed, key) }
        }
        return nil
    }

    /// The app went to the background (false) or came back (true): `WorkspaceScreen`'s
    /// scene phase. The grid's view stays "visible" while the app is in the background.
    /// The workspace screen went away: TabsView sends no `overviewVisibilityChanged(false)`
    /// when it is removed with the grid up, and the streamed models outlive this source
    /// (the shared directory), so the next screen of the tab must not find it frozen.
    public func screenDisappeared() {
        usageOnScreen = false
        noteUsage()
        stopCardsAhead()
        stopBrowserCards()
        freezeStreams(false)
        closedScreenGone()
    }

    public func sceneActiveChanged(_ active: Bool) {
        guard active != sceneActive else { return }
        sceneActive = active
        terminal.sceneActiveChanged(active)
        if active {
            // Output in the background was not read: the grid reads as it opens.
            prefetchPrograms(gridShown)
            followCards(cardsFollowChats)
            scheduleCardsAhead()
            scheduleBrowserCards()
        } else {
            stopCardsAhead()
            stopBrowserCards()
            prefetchPrograms(false)
            // Programs may change unheard while away: only the Mac's answer counts after.
            programCache = TabProgramCache()
            followCards(false)
        }
        // A close notice's time counts while it can be read (+ClosedUnderYou).
        armCloseNoticeClock()
    }

    public func overviewScrollingChanged(_ scrolling: Bool) {
        setCardsFollow(scrolling: scrolling)
        if scrolling { stopBrowserCards() }
        // Chats that changed during the scroll catch up when it ends.
        if !scrolling, cardsFollowChats { followCards(true) }
        terminal.overviewScrollingChanged(scrolling)
    }

    /// A terminal's card ends just under its newest rows (the card places its still there itself),
    /// and its page moves there as it zooms onto the card (`TerminalTabContent.cardContentOffset`);
    /// every other card shows its page's top. Read for the zooming tab only: the answer reads the
    /// terminal's frame, so asked for every card it made the whole grid depend on every
    /// terminal's frame and draw again when one arrived, also in mid-zoom.
    public func zoomContentOffset(for id: TabsKitTab.ID, visibleHeight: CGFloat) -> CGFloat {
        guard let tab = entry(id)?.tab, tab.kind == .terminal else { return 0 }
        return terminal.cardContentOffset(for: tab, pageWidth: pageWidth, visibleHeight: visibleHeight, insets: lastInsets)
    }

    /// What a card between the page's bars ends above (`TabsKitCardShape.viewport`): the bottom
    /// bar's inset and a terminal's key row and composer at rest. A chat's composer rests at about
    /// the same height and a web page's address bar under it, so one line serves every kind and
    /// the grid's cards stay one shape.
    public func cardBottomChrome(pageSize: CGSize, insets: EdgeInsets) -> CGFloat {
        terminal.cardBottomChrome(insets: insets)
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
        surface(id).zoomCardScale = cardScale
        surface(id).holdsTranscript = true
        surface(id).onHeldChange = { [weak self] in self?.chatChanged() }
        heldTranscriptTab = id
    }

    // MARK: Toolbar actions

    public func goBack(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser, browser(tab).canGoBack {
            browser(tab).goBack()
        } else {
            leaveForList(.toggle)
        }
    }

    public func goForward(_ id: TabsKitTab.ID) {
        if let tab = workspaceTab(id), tab.kind == .browser { browser(tab).goForward() }
    }

    // MARK: Page history (TabsKitHistoryStyle: the Thumb Dock ships)

    /// Back under a style that keeps it for leaving: the workspace list, whatever the page's history.
    public func leave(_ id: TabsKitTab.ID) { leaveForList(.toggle) }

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
        if tab.isProvisional { noteNewTabAddress(id, text) }
        browser(tab).navigate(to: text)
    }

    // MARK: Tab edits (the Mac's Rename Tab…, Duplicate Tab, drag to reorder)

    var canEditTabs: Bool {
        guard let workspace = workspaceSnapshot, let creator else { return false }
        return creator.backend.canEditTabs(on: workspace.macID)
    }

    /// The tab whose name the person is editing (the screen shows the field).
    public var renamingTab: WorkspaceTab?
    /// The grid's More asked about the workspace itself (+WorkspaceMenu): Rename…'s
    /// field, Move Workspace to New Group's, and Close Workspace's question. The screen shows them.
    var renamingWorkspace: Workspace?
    var groupingWorkspace: Workspace?
    var closingWorkspace: Workspace?
    /// The grid's More's Set Icon…: the Workspaces row's icon picker, over the screen.
    var choosingWorkspaceIcon: Workspace?
    /// The grid's More asked for one of the kit's own steps (New Tab, Select Tabs, Close All
    /// Tabs): `TabsView`'s `overviewRequest`, which takes it and sets it back to nil.
    public var overviewRequest: TabsKitOverviewRequest?
    /// Where Copy Link puts its text: the system pasteboard (tests read what was copied here).
    @ObservationIgnored var copyText: (String) -> Void = { UIPasteboard.general.string = $0 }
    /// The titles tabs had before this phone named them (Rename Tab…), by tab: what Clear Tab Name
    /// shows again until the Mac's list arrives.
    @ObservationIgnored private var titlesBeforeNaming: [String: String] = [:]

    public func startRename(_ id: TabsKitTab.ID) {
        renamingTab = workspaceTab(id)
    }

    /// Renames at once; the old title comes back if the Mac refuses.
    public func rename(_ id: TabsKitTab.ID, to title: String) async {
        renamingTab = nil
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let workspace, let creator, let tab = workspaceTab(id), title != tab.title,
              let old = store.renameTab(id, in: workspaceID, to: title) else { return }
        // Named at once, as the title is: the tab's menu lists Clear Tab Name before the Mac's
        // list says the tab has a name, and Clear Tab Name has the title to go back to.
        let wasNamed = tab.hasCustomName == true
        store.updateTab(id, in: workspaceID) { $0.hasCustomName = true }
        if !wasNamed { titlesBeforeNaming[id] = old }
        refreshTabs()
        do {
            try await creator.backend.renameTab(tab, in: workspace, to: title)
        } catch {
            store.renameTab(id, in: workspaceID, to: old)
            store.updateTab(id, in: workspaceID) { $0.hasCustomName = tab.hasCustomName }
            if !wasNamed { titlesBeforeNaming[id] = nil }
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
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            if !streamed.isLive, browsers[opened.id] == nil { browsers[opened.id] = BrowserTabModel(url: url) }
            if streamed.isLive {
                var typed = opened
                if typed.url == nil { typed.url = url }
                placeNewBrowserTab(typed, announce: true)
            }
            return opened.id
        } catch {
            refusedTab(Self.openAddressTitle, error)
        }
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
            let created = try await creator.askingTrust { try await creator.backend.newTab(besides: tab, at: position, in: workspace) }
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == created.id }) != true {
                store.appendTab(created, to: workspaceID)
            }
            if created.kind == .browser, !streamed.isLive, browsers[created.id] == nil { browsers[created.id] = BrowserTabModel(url: created.url) }
            if created.kind == .browser, streamed.isLive { placeNewBrowserTab(created, announce: true) }
            refreshTabs()
            if created.kind == .agent { surface(created.id).composerFocused = true }
            activate(created.id)
            openedTab = created.id
        } catch {
            refusedTab(position.title, error)
        }
    }

    /// The Mac's Clear Tab Name: the tab's own title comes back once the Mac lists it.
    public func clearName(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        do {
            try await creator.backend.clearTabName(tab, in: workspace)
            // Unnamed at once, under the title it had before this phone named it; the Mac's list
            // then brings the title its program or page gives it.
            let before = titlesBeforeNaming.removeValue(forKey: id)
            store.updateTab(id, in: workspaceID) {
                $0.hasCustomName = false
                if let before { $0.title = before }
            }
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
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == copy.id }) != true {
                store.appendTab(copy, to: workspaceID)
            }
            refreshTabs()
            activate(copy.id)
            openedTab = copy.id
        } catch {
            refusedTab("Duplicate Tab", error)
        }
    }

    /// Opens a web link on this iPhone (Safari) when there is no Mac to open it on; tests watch it.
    @ObservationIgnored public var openOnPhone: @MainActor (URL) async -> Void = { await UIApplication.shared.open($0) }

    /// A terminal link that opens in the in-app browser: one the selection's Open Link picked
    /// (any link, a file on the Mac included), or a tapped one only the Mac reaches (its dev
    /// server on `localhost`, a LAN or tailnet host). The terminal decides which
    /// (`TerminalLinkRoute`, from the Rust `link_open_side`): a public page tapped in the
    /// terminal opens on the phone and never comes here. The Mac's Cmd-click: a cmux browser
    /// tab at `url` beside the terminal on the Mac, shown here once the Mac lists it.
    public func openLink(_ url: URL, fromTab id: TabsKitTab.ID) async {
        // No Mac to open it on (the workspace went away, the Mac is offline or doesn't let
        // this iPhone open tabs): Safari, never nothing. A file is only on the Mac: it says so.
        guard canEditTabs, let workspace, let creator, let tab = workspaceTab(id) else {
            if url.isFileURL {
                show("Connect to \(macName) to open \(url.lastPathComponent).")
            } else {
                await openOnPhone(url)
            }
            return
        }
        if let pending = pendingTabTitle {
            show(Self.stillOpening(pending))
            return
        }
        let title = WorkspaceTabsSource.option(.browser).title
        pendingTabTitle = title
        defer { pendingTabTitle = nil }
        do {
            let opened = try await creator.backend.openLink(url, besides: tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == opened.id }) != true {
                store.appendTab(opened, to: workspaceID)
            }
            // A browser tab like any other: Open New Pages places it (a Mac-only address streams
            // under every choice).
            if streamed.isLive {
                var linked = opened
                if linked.url == nil { linked.url = url }
                placeNewBrowserTab(linked, announce: true)
            }
            activate(opened.id)
            openedTab = opened.id
        } catch {
            refusedTab(title, error)
        }
    }

    /// The Mac's wording (`terminal.restart.button`, `action.tab.restart`).
    public static let restartShellTitle = "Restart Shell Here"

    /// Whether the page shows `tab` as a shell that ended ("Process exited" in the top toast, with
    /// Restart Shell Here, as on the Mac): its Mac's live list says so. Last-known rows (a cold
    /// launch, a link still coming up) may name a shell the Mac has started again since: until
    /// the Mac answers, the page shows the terminal opening (its last frame).
    public func showsEndedShell(_ tab: WorkspaceTab) -> Bool {
        tab.hasEndedShell && !awaitsMacList
    }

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
    public func moveTab(_ id: TabsKitTab.ID, to index: Int) {
        // The Screen Sharing tab lists after the Mac's tabs: a drop on its slot is the Mac's last.
        guard let workspace, !workspace.tabs.isEmpty else { return }
        let index = min(index, workspace.tabs.count - 1)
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
        // The Mac's events for it can come before its answer: this phone's own, nothing to say.
        closingHere.insert(id)
        defer { closingHere.remove(id) }
        do {
            let landed = try await creator.backend.moveTab(tab, from: workspace, toWorkspace: destination)
            if landed?.id == workspaceID { return }
            let next = removeTabHere(id)
            refreshTabs()
            // The mock keeps tabs in its own store; a live Mac's list already moved it.
            if let landed, store.workspace(id: landed.id)?.tabStubs.contains(where: { $0.id == id }) == false {
                store.appendTab(tab, to: landed.id)
            }
            surfaces[id] = nil
            if selectedTabID == id { selectedTabID = next?.id }
            show("Moved \(tab.title) to \(landed?.title ?? destination?.title ?? "a new workspace").", symbol: ToastSymbol.done)
            CmuxMobileTheme.standard.haptics.success()
            if self.workspace?.tabs.isEmpty ?? true { exitOnce() }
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
        // Close Tab Group: its tabs' close events are this phone's own, nothing to say.
        let closing = edit == .close ? Set(before.filter { $0.group?.id == tab.group?.id && tab.group != nil }.map(\.id)) : []
        closingHere.formUnion(closing)
        defer { closingHere.subtract(closing) }
        apply(edit, to: tab)
        refreshTabs()
        do {
            try await creator.backend.editTabGroup(edit, tab: tab, in: workspace)
            if edit == .close, let group = tab.group {
                dropClosedTabs(before.filter { $0.group?.id == group.id }.map(\.id))
            }
            if case .moveToWorkspace(let destination) = edit, let group = tab.group {
                route = nil
                show("Moved \(group.displayName) to \(store.workspace(id: destination)?.title ?? "the workspace").", symbol: ToastSymbol.done)
                CmuxMobileTheme.standard.haptics.success()
            } else if edit == .moveToNewWorkspace, let group = tab.group {
                route = nil
                show("Moved \(group.displayName) to a new workspace.", symbol: ToastSymbol.done)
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
            browsers[id] = nil
            streamed.drop(tab: id)
            native.drop(tab: id, macID: workspace?.macID)
            dropCardPicture(id, macID: workspace?.macID)
        }
        // `workspaceTab` reads the listed copy: list the removals before reading it.
        refreshTabs()
        // The neighbour of the tab that went (Safari's close), not the first tab: that is often a browser.
        // Only a closed choice moves: one only missing for now (a partial list) comes back when listed.
        if selectedTabID.map(ids.contains) ?? true { selectedTabID = Self.neighbour(at: shownIndex ?? 0, in: workspace?.tabs ?? [])?.id }
        if workspace?.tabs.isEmpty ?? true { exitOnce() }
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
    func chatItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        return [
            // The Mac's Fork Conversation destinations (AgentActionCatalog): beside the chat,
            // in a new tab, or in a new workspace.
            TabsKitMenuItem(id: "fork-conversation", title: "Fork Conversation…", systemImage: "arrow.triangle.branch") { [weak self] in
                self?.forkingTab = tab
            },
            TabsKitMenuItem(title: "Archive", systemImage: "archivebox") { [weak self] in Task { await self?.archive(tab.id) } },
        ]
    }

    /// Fork Conversation… from inside the chat (its composer's picker): the tab menu's question of
    /// where the copy opens; while the Mac is not connected it says so instead.
    func askForkDestination(_ id: TabsKitTab.ID) {
        guard let tab = workspaceTab(id), tab.kind == .agent else { return }
        guard canEditTabs else {
            show("Connect to \(macName) first.")
            return
        }
        forkingTab = tab
    }

    /// The Mac's agents with their models, for a started chat's picker: what this workspace read
    /// last at once, then the Mac's answer. One read serves every chat of the workspace, at most
    /// every five minutes (``refreshAgents()``); the stream ends when the chat stops reading.
    func agentChoices() -> AsyncStream<[AgentHarnessChoice]> {
        let (stream, continuation) = AsyncStream<[AgentHarnessChoice]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        if !knownAgents.isEmpty { continuation.yield(knownAgents) }
        let key = UUID()
        agentListeners[key] = continuation
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.agentListeners[key] = nil } }
        refreshAgents()
        return stream
    }

    /// Reads the Mac's agents unless this workspace did in the last five minutes: as an empty tab's
    /// picker reads them (``AgentSessionDirectory/newChatPicker``: the copy this phone kept for the
    /// Mac, then the Mac's `_acpmux/harnesses` and `_acpmux/models`), else (mock data) the
    /// backend's catalog. A read that got nothing is tried again by the next chat that shows.
    private func refreshAgents() {
        if let asked = agentsAskedAt, Date().timeIntervalSince(asked) < 300 { return }
        guard let macID = store.workspace(id: workspaceID)?.macID else { return }
        agentsAskedAt = Date()
        if let picker = AgentSessionDirectory.shared.newChatPicker?(macID, nil) {
            agentsReader = picker
            picker.onChange = { [weak self, weak picker] _ in
                guard let self, let picker else { return }
                if let list = picker.choices?.harnesses, !list.isEmpty {
                    self.publishAgents(list)
                } else if !picker.loading {
                    self.agentsAskedAt = nil
                }
            }
            picker.start()
            if let list = picker.choices?.harnesses, !list.isEmpty { publishAgents(list) }
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let catalog = try? await self.agentCatalog(), !catalog.harnesses.isEmpty else {
                self.agentsAskedAt = nil
                return
            }
            self.publishAgents(catalog.harnesses)
        }
    }

    private func publishAgents(_ list: [AgentHarnessChoice]) {
        knownAgents = list
        for continuation in agentListeners.values { continuation.yield(list) }
    }

    /// Fork: a copy of the chat opens in a new tab and comes to the front, as on the Mac.
    /// acpmux's refusal (a Claude chat the Mac started) shows in its own words.
    public func fork(_ id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent, pendingTabTitle == nil else { return }
        pendingTabTitle = "Fork"
        defer { pendingTabTitle = nil }
        do {
            let copy = try await creator.backend.forkAgentChat(tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == copy.id }) != true {
                store.appendTab(copy, to: workspaceID)
            }
            refreshTabs()
            activate(copy.id)
            openedTab = copy.id
        } catch {
            show(error, doing: "fork", tab.title)
        }
    }

    /// The next message on another agent or model (the Mac's `chat.switchModel`): the chat forks onto
    /// `start` in this same tab, which then sends `prompt`. False when it didn't, with the Mac's
    /// reason shown: the composer keeps the message and the pick.
    func switchAgent(_ id: TabsKitTab.ID, to start: AgentChatStart, request: String, prompt: String,
                     attachments: [AgentAttachment]) async -> Bool {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent else { return false }
        let left = sessions.existingStore(id: id, macID: workspace.macID)
        let forked: String
        do {
            forked = try await creator.backend.switchAgentChat(tab, from: left?.source.boundSessionID, to: start, request: request, in: workspace)
        } catch {
            showSwitchFailed(error)
            return false
        }
        // The Mac's list rebuilds a tab's chat when its session changes, but a long list waits
        // (`WorkspaceSync.topologyInterval`): until then this tab's store still sends to the chat it left.
        if let left, sessions.existingStore(id: id, macID: workspace.macID) === left {
            sessions.invalidate(id: id, macID: workspace.macID)
        }
        guard let workspace = self.workspace, let tab = workspaceTab(id) else { return false }
        let chat = chatStore(tab, workspace)
        // Only a mock's chats name no session; a chat on no session yet would start a new one.
        let bound = chat.source.boundSessionID
        guard chat !== left, bound == forked || (bound == nil && left?.source.boundSessionID == nil) else {
            showSwitchFailed(WorkspaceCreationError("The chat didn't open"))
            return false
        }
        chat.send(prompt: prompt, attachments: attachments)
        refreshTabs()
        return true
    }

    /// Edit and Resend of an earlier prompt (the Mac's, cx-ncc.60): a copy of the chat through the
    /// turn before it opens in a new tab and comes to the front, then gets the edited prompt; the
    /// chat itself stays as it was. acpmux's refusal (a Claude chat the Mac started) shows in its
    /// own words. False when no copy was made.
    public func editAndResend(_ id: TabsKitTab.ID, through seq: Int, prompt: String) async -> Bool {
        guard let workspace, let creator, let tab = workspaceTab(id), tab.kind == .agent else { return false }
        guard pendingTabTitle == nil else {
            show(named("Another tab is opening. Try again in a moment."))
            return false
        }
        pendingTabTitle = "Fork"
        defer { pendingTabTitle = nil }
        let copy: WorkspaceTab
        do {
            copy = try await creator.backend.forkAgentChat(tab, through: seq, in: workspace)
        } catch {
            show(error, doing: "fork", tab.title)
            return false
        }
        if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == copy.id }) != true {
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
        // Its tab's close can come before the Mac's answer: this phone's own, nothing to say.
        closingHere.insert(id)
        defer { closingHere.remove(id) }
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
        if self.workspace?.tabs.isEmpty ?? true { exitOnce() }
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

    public var savedGroupsChooser: SavedGroupsChooser?

    // Agent chats' actions: WorkspaceTabsSource+AgentChats.swift. Saved tab groups and the menus:
    // WorkspaceTabsSource+Menus.swift.
}

extension EnvironmentValues {
    /// The live page's insets, for a tab card laid out as its page is (`WorkspaceTabCard`).
    @Entry public var workspaceTabCardInsets: EdgeInsets?
    /// The card is a frozen preview of its page (TabsKit's quick slide dock): a terminal shows its
    /// page's own last frame where it has one, never the Mac's screen as plain text over it.
    @Entry public var workspaceTabCardPrefersFrame = false
}
#endif
