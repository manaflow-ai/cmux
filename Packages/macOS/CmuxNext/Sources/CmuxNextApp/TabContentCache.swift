import AppKit
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextMacScreen
import CmuxNextMobileHost
import CmuxNextRemote
import CmuxNextRemoteLocalhostService
import CmuxNextTerminal
import CmuxNextWakeups
import Observation
import os

private let fallbackLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser.engine")

/// Owns every terminal surface and browser page in the process (architecture.md 4). Surfaces are keyed by tab,
/// reparented on tab moves (`SurfaceLedger`), and evicted to a 32 MB preview LRU past the hidden warm budget.
final class TabContentCache {
    private let daemon: DaemonService
    var terminals: [String: TerminalEntry] = [:]
    var browsers: [String: BrowserEntry] = [:] {
        didSet { if browsers.count != oldValue.count { pageRequests.media.tabsChanged(); pageInstalls.bump(Set(browsers.keys).symmetricDifference(oldValue.keys), installed: false); for key in oldValue.keys where browsers[key] == nil { openTabFeed.stop(key); pageRequests.media.toolbar.stop(key) } } } // a page that left takes its Switch to Tab row and its media hub count
    }
    let openTabFeed = OmniboxOpenTabFeed() // the omnibar engines' open-tab indexes, kept as pages open, navigate and close
    var ledger = SurfaceLedger<String, ObjectIdentifier>(capacity: WarmSetBudget.standard.terminalCapacity)
    var presenters: [ObjectIdentifier: WeakPresenter] = [:]
    var withdrawnBy: [String: WeakPresenter] = [:] // the pane that last withdrew each tab (`release`)
    var lifecycle = ContentLifecycle<String>() // content phase and visibility generation (tab-lifecycle.md)
    var pendingMounts: [String: ContentLifecycle<String>.Token] = [:]
    var warmBudget = WarmSetBudget.standard
    var evictsAtOnce = false
    var onRelease: ((String) -> Void)?
    var onConceal: ((String) -> Void)?
    var hibernation: BrowserHibernation?
    let dormantTabs = DormantTabs()
    let previews = PreviewImageCache()
    var lastFrames = TerminalLastFrames()
    var pageFrames: BrowserPageFrames? // browser pages' last pictures, shown on a restored tab's first show
    var cardPictures: BrowserPageFrames?; lazy var terminalCards = TerminalCardPictures { [weak self] key, image in if self?.terminals[key] != nil { self?.keepCardPicture(image, for: key) } } // terminals' and chats' last card pictures on disk, for a tab not shown since the relaunch (#56159)
    let goneTabs = GoneTabWatch(); let attachAhead = TerminalAttachAhead<DaemonTerminalIO> { $0.close() }
    let pageThumbnails = PreviewImageCache(capacityBytes: 16 << 20)
    var pageThumbnailVersions: [String: Int] = [:], pageThumbnailURLs: [String: String] = [:]
    var pageCapturesInFlight: Set<String> = []
    var pageCaptureDeadline: Duration = .seconds(2)
    var shownPages: Set<String> = []; let owedHides = OwedPageHides { InputJournal.shared.append(window: nil, .content(tab: $0, event: $1)) } // a leaving page's hide while its pane's paint hold still shows it (`PaneController.showSelected`)
    let webKit: WebKitEngine
    let cef: CEFEngine
    let history = InMemoryBrowserHistory()
    private(set) lazy var suggestionEngine = makeSuggestionEngine(history: history, profile: .default)
    var onSuggestionEngineCreated: ((OmniboxSuggestionEngine, BrowserProfileID) -> Void)? // bookmark feed, settings
    var onRevealTab: ((String) -> Void)? // a Switch to Tab row was chosen
    var omniboxConfiguration = OmniboxConfiguration() // browser.searchEngine, browser.omnibar.*
    let localEcho = TerminalLocalEchoPreference() // terminal.predictiveLocalEcho, every terminal follows it
    /// History and suggestions of each non-default browser profile.
    var profileHistories: [BrowserProfileID: ProfileHistory] = [:]
    /// A profile's omnibar history was created or dropped (`HistoryService`).
    var onProfileHistoryCreated: ((BrowserProfileID, InMemoryBrowserHistory) -> Void)?
    var onProfileHistoryDropped: ((BrowserProfileID) -> Void)?
    /// Incognito pages' history and page installs (`TabContentCache+Incognito`).
    var incognitoMemory = IncognitoPageMemory()
    let pageInstalls = PageInstallCounter()
    /// Tab `key`'s browser profile: an incognito window's, else nil (default).
    var browserProfile: ((String) -> BrowserProfileID?)?
    let browserTabs: BrowserTabService
    /// Page-originated tab requests (new-tab links, popups, window.close).
    let pageRequests = BrowserPageRequests()
    /// Chromium pages being created (ChromiumWarmup waits for none, `onPagesSettled`).
    private(set) var pendingBrowsers: Set<String> = [] {
        didSet { if pendingBrowsers.isEmpty, !oldValue.isEmpty { onPagesSettled?() } }
    }
    /// No Chromium page is being created any more (ChromiumWarmup's spare window).
    var onPagesSettled: (@MainActor () -> Void)?
    private var framedStandIns: Set<String> = [] // stand-in tabs whose page waited for their first frame
    /// Runs work after the current pass's frame committed (`AfterFrameCommit`); tests pass their own.
    private let afterFrame: (@escaping @MainActor () -> Void) -> Void
    lazy var standInTerminals = AfterKeyFrameGate(afterFrame: afterFrame) // a stand-in terminal's surface waits for its key's frame
    /// Restored tabs whose page waits for Reload (`DeferredBrowserTab`, one notice on that tab):
    /// the pages a run that ended early in a restart loop had started (`LaunchRecovery.crashedPages`).
    /// Every other restored tab loads when it shows.
    var crashedPages: Set<String> = []
    /// A restored tab (not opened in this run) started its page (`AppRunMarker.notePageStarted`).
    var onRestoredPageStart: ((String) -> Void)?
    /// A web page was mounted for a tab, whatever opened it (a daemon tab or a pane's local tab, a
    /// link, a popup, a duplicate, an agent, a restore): the app notes that the browser was used
    /// (AgentPaneFeatureTipRecords). Called from ``mount(_:as:)``, the one place every page passes,
    /// for ``isBrowserPage(_:)`` pages only: the app's own pages in a browser tab (History,
    /// Bookmarks, Agent Activity, Screenshots, Vault, Remote View, a machine's not-ready page) are
    /// not browser use.
    var onBrowserTab: (() -> Void)?

    /// Whether `page` is a web page on a browser engine (WebKit, Chromium, or a Chromium tab waiting
    /// for Chromium to start), decided by its kind, never by its address.
    static func isBrowserPage(_ page: any BrowserTab) -> Bool {
        page is WebKitTab || page is CEFTab || page is DeferredBrowserTab
    }
    var startedDeferred: Set<String> = []
    var agentMarks = TabAgentMarks()
    lazy var makeCEFTab: (BrowserTabConfiguration) async throws -> any BrowserTab = { [cef] in try await cef.makeUserTab($0) }
    lazy var chromiumNow = ChromiumNow(cef)
    var configureBrowser: SignInBrowserRouting.Configure?
    let browserRouting: SignInBrowserRouting
    var profileBadge: ((String) -> BrowserProfileBadge?)?
    var machineBadge: ((String, URL?) -> (text: String, help: String)?)?
    var findTab: ((String) -> TabModel?)?
    var onBrowserReady: ((String) -> Void)?
    let presentationChanges = PresentationChangeSubscribers()
    weak var sessionDelegate: (any TerminalSessionDelegate)?
    weak var keyRouter: KeyRouter?
    var onPageFocusRequest: ((String) -> Void)?
    var onTerminalConfirmed: ((TabModel, DaemonService) -> Void)?
    var onBrowserEntryCreated: ((BrowserEntry) -> Void)?
    var makeExtensionMenuHandler: ((String) -> (any ExtensionMenuHandling)?)?
    var onDevToolsChange: ((String, BrowserDevToolsState, Bool) -> Void)?
    let resizes: ResizeCoordinator
    var guestTerminals: [ObjectIdentifier: (tab: String, entry: TerminalEntry)] = [:]

    init(daemon: DaemonService, cef: CEFEngine = CEFEngine(stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()), fileInput: any WebFileInputAnswering,
         afterFrame: @escaping (@escaping @MainActor () -> Void) -> Void = { AfterFrameCommit().run($0) },
         resizes: ResizeCoordinator = ResizeCoordinator(), memoryPressure: MemoryPressureEvents? = nil, localhost: RemoteLocalhostService? = nil) {
        self.daemon = daemon
        self.cef = cef
        webKit = WebKitEngine(fileInput: fileInput, stores: cef.stores, spareTab: WebKitSpareTab(memoryPressure: memoryPressure))
        self.afterFrame = afterFrame
        self.resizes = resizes
        browserRouting = SignInBrowserRouting(localhost: localhost, offTheRecord: cef.stores.offTheRecord)
        browserTabs = BrowserTabService(daemon: daemon, cef: cef, privacy: BrowserTabPrivacy { [weak localhost] in
            localhost?.isSignInApprovalTab($0) == true
        })
        browserTabs.onIncognitoStartURLStored = { [weak self] tabID in self?.pageInstalls.bump([tabID], installed: false) }
        browserTabs.isShown = { [weak self] key in self?.shownPages.contains(key) ?? false }
        wireNotices()
    }

    var liveTerminalCount: Int { terminals.count }
    /// True when `key` has a live surface or page (showing it is cheap).
    func hasContent(for key: String) -> Bool { terminals[key] != nil || browsers[key] != nil }

    func existingTerminal(_ key: String) -> TerminalEntry? { terminals[key] }

    // MARK: Terminals

    /// The surface for a daemon terminal tab, created (attached) on demand
    /// over `daemon`'s socket (the local daemon, or a Cloud machine's link).
    func terminal(for tab: TabModel, daemon: DaemonService, targetSize: CellSize? = nil,
                  initialFrame: NSRect? = nil, initialScale: CGFloat? = nil) -> TerminalEntry {
        let validity = daemon.terminalViewValidity(of: tab)
        // A provisional split's view stays: its own tab's confirm attaches it (`awaitConfirm`).
        if let entry = terminals[tab.id], entry.validity == validity || entry.gate != nil {
            if entry.gate != nil, entry.confirming !== tab { awaitConfirm(entry, of: tab, daemon: daemon) } // a new record of the tab
            return entry
        }
        let identity = daemon.terminalIdentity(of: tab), carried = terminals[tab.id]?.session.carriedFrame(for: identity)
        var heldInput: [Data] = []
        if let stale = terminals.removeValue(forKey: tab.id) {
            // Daemon restarted or the tab's surface changed: the old pane lets the view go first; a new view of the same terminal shows its frame.
            if let owner = ledger.remove(tab.id) { presenters[owner]?.value?.surfaceWasDisplaced(tab.id) }
            applyLifecycle(lifecycle.send(.removed(tab.id)))
            pendingMounts[tab.id] = nil
            heldInput = stale.close(handingOffInput: true) // keys typed while it attached (a launch's snapshot view) go to the new view
        }
        // Paused (and not claiming geometry) until a visible pane presents it; a visible pane that waited for its surface attached it ahead (``attachAhead(_:daemon:)``).
        let render = ledger.isRendering(tab.id)
        let gate = ProvisionalTab.isProvisional(surface: tab.surface) ? TerminalTargetGate() : nil
        let io = gate == nil ? attachAhead.take(tab.id, validity: validity).map { io in io.setVisible(render); return io } ?? newIO(for: tab, daemon: daemon, visible: render, gate: nil, targetSize: targetSize) : newIO(for: tab, daemon: daemon, visible: render, gate: gate, targetSize: targetSize)
        io.carry(heldInput)
        let session = makeSession(io: io, tab: tab, daemon: daemon, initialFrame: initialFrame, initialScale: initialScale)
        session.showsTerminal(identity, carrying: carried)
        let entry = TerminalEntry(validity: validity, session: session, io: io,
                                  store: daemon.store, surface: tab.surface, gate: gate)
        terminals[tab.id] = entry
        // The delegate builds a machine-aware link filter. Install it only
        // after this session can be resolved back to its owning tab.
        session.delegate = sessionDelegate
        goneTabs.track(tab.id, in: daemon.store) { [weak self] in self?.release($0) }
        if gate != nil { awaitConfirm(entry, of: tab, daemon: daemon) }
        session.isRenderingSuspended = !render
        contentDidMount(tab.id)
        return entry
    }

    /// startup-tti: a visible pane waiting for its surface starts its attach now (`visible == false` sends `size: nil` so hidden prewarm never resizes the PTY).
    @discardableResult func attachAhead(_ tab: TabModel, daemon: DaemonService, visible: Bool = true, targetSize: CellSize? = nil) -> Bool { guard terminals[tab.id] == nil, tab.kind == .pty, !tab.dead, !ProvisionalTab.isProvisional(surface: tab.surface) else { return false }; return attachAhead.start(tab.id, validity: daemon.terminalViewValidity(of: tab)) { newIO(for: tab, daemon: daemon, visible: visible, gate: nil, targetSize: visible ? targetSize : nil) } }
    private func newIO(for tab: TabModel, daemon: DaemonService, visible: Bool, gate: TerminalTargetGate?, targetSize: CellSize? = nil) -> DaemonTerminalIO {
        DaemonTerminalIO(target: DaemonTerminalIO.Target(attachment: TerminalAttachment.Target(surface: tab.surface, terminalResourceID: tab.terminalResourceID, generation: daemon.store.generation), initialSize: targetSize ?? tab.size ?? CellSize(cols: 80, rows: 24), targetSize: visible ? targetSize : nil, cursorDefault: .user),
                         resizes: resizes, visible: visible, gate: gate, creatingInput: gate.flatMap { gate in daemon.creatingInput(tab.terminalID) { gate.isResolved } }, remoteShell: !daemon.isLocal, uploadsPasteboardFiles: daemon.machineID != "local", viewer: ServerReach.isJoinedMac(machineID: daemon.machineID) && gate == nil, startsNothing: ServerReach.isJoinedMac(machineID: daemon.machineID),
                         burstTrace: pageRequests.services?.burstTrace, policyBlocked: daemon.policyBlock.check, endpoint: { [id = tab.id] in let endpoint = try await daemon.attachEndpoint(); try await ParkedTerminal.refuse(.tab(id), in: daemon.store, viewer: ServerReach.isJoinedMac(machineID: daemon.machineID)); return endpoint })
    }
    var focusedTerminalTabs: [String] { terminals.filter { $0.value.session.model.isFocused }.map(\.key).sorted() }
    func tabKey(for session: TerminalSession) -> String? { guestTerminals[ObjectIdentifier(session)]?.tab ?? terminals.first { $0.value.session === session }?.key }

    // MARK: Browsers

    func browser(for key: String, url: URL?, profile: BrowserProfileID? = nil, loadsAfterFrame: Bool = false) -> BrowserEntry {
        if let entry = browsers[key] ?? webKit.takeTabAhead(BrowserTabID(rawValue: key)).map({ install($0, for: key) }) { return entry } // a stand-in's page, loading since its key's turn
        let profile = profile ?? browserProfile?(key) ?? .default
        if let page = MachineBrowserPages(cache: self).page(key: key, url: url, profile: profile) { return install(page, for: key) }
        let tab = webKit.makeWebKitTab(id: BrowserTabID(rawValue: key), profile: profile, initialURL: pageRequests.staysOffThisMacLocalhost(key) ? nil : url, loadsAfter: loadsAfterFrame ? afterFrame : nil)
        return install(tab, for: key)
    }

    func existingBrowser(_ key: String) -> BrowserEntry? { browsers[key] }

    func browser(for tab: TabModel, loadInBackground: Bool = false) -> BrowserEntry? {
        let key = tab.id
        let daemon = browserTabs.daemon(for: tab)
        claimAgentDriven(surface: tab.surface, key: key, pane: daemon.store.pane(containing: tab.surface)?.resourceID?.rawValue,
                         machine: daemon.machineID)
        // A close the daemon makes (`cmux tab close`, another client) frees the page too.
        goneTabs.track(key, in: browserTabs.daemon(for: tab).store) { [weak self] in self?.release($0) }
        if let entry = browsers[key] ?? daemon.store.creations.standIn(replacedBy: tab.surface).flatMap({ moveBrowser($0, to: tab) ? browsers[key] : nil }) { if loadInBackground, let cefTab = entry.tab as? CEFTab { CEFBackgroundLoad.start(cefTab, inPane: ChromiumNewTabNow.paneID(for: tab, on: daemon, services: pageRequests.services)) }; return entry } // a stand-in's daemon tab takes its page, whichever asks first: one page, no blank frame (ask-08552f8ea0)
        if pageRequests.claimCloseOnArrival(tab.surface) {
            // Its page closed before the tab appeared (BrowserPageRequests).
            Task { @MainActor [weak self] in self?.pageRequests.closeTab(key) }
            return nil
        }
        if let adopted = pageRequests.takeAdoption(for: tab) { return tracked(install(adopted, for: key), tab) }
        let url = browserTabs.waitingURL(tab) != nil ? nil : MachineBrowserPages(cache: self).recordURL(tab) ?? recordURL(tab), isStandIn = ProvisionalTab.isProvisional(surface: tab.surface)
        if let url, MacScreenRecord.matches(url) { pageRequests.services?.macScreenTabs.replaceBrowserTab(key, url: url); return nil }
        if let page = appPage(for: tab, url: url) { return page }
        // Ready Chromium stand-in: pure-Swift CEFTab (`createAfterCommit` defers `createWindow`/`tab_add`), atomic chrome bind in Turn 0.
        if isStandIn, !loadInBackground, tab.browserEngine == BrowserEngineTag.cef.rawValue, browserTabs.cefUnavailable() == nil,
           !pendingBrowsers.contains(key), let page = ChromiumNewTabNow(cache: self).page(tab, url: url) { return tracked(install(page, for: key), tab) }
        // Cold Chromium or WebKit stand-ins defer page creation until after the key's frame commits.
        if isStandIn, !loadInBackground, framedStandIns.insert(key).inserted, pendingBrowsers.insert(key).inserted {
            if tab.browserEngine != BrowserEngineTag.cef.rawValue, let url, MachineBrowserRecord(url: url) == nil, !pageRequests.staysOffThisMacLocalhost(key) { webKit.makeTabAhead(id: BrowserTabID(rawValue: key), profile: browserProfile?(key) ?? .default, url: url) }; afterFrame { [weak self] in if self?.pendingBrowsers.remove(key) != nil { self?.onBrowserReady?(key) } } // a WebKit page loads from this turn; the pane takes it after the frame
            return nil
        }
        if !browserTabs.wasOpenedHere(tab) {
            if crashedPages.contains(key), !startedDeferred.contains(key) { return deferred(tab, url: url) }
            onRestoredPageStart?(key)
        }
        guard tab.browserEngine == BrowserEngineTag.cef.rawValue else { return tracked(browserTabs.historyStarts.page(tab, url: url, cache: self) ?? browser(for: key, url: url, loadsAfterFrame: ProvisionalTab.isProvisional(surface: tab.surface)), tab) }
        if let reason = browserTabs.cefUnavailable() { return chromiumUnavailable(tab, url: url, reason: reason) }
        if !pendingBrowsers.contains(key), let page = ChromiumNewTabNow(cache: self).page(tab, url: url, pane: loadInBackground ? ChromiumNewTabNow.paneID(for: tab, on: daemon, services: pageRequests.services) : nil, startsInBackground: loadInBackground) { return tracked(install(page, for: key), tab) }
        guard pendingBrowsers.insert(key).inserted, cef.notePoint("page_task") else { if loadInBackground { chromiumNow.pendingBackgroundLoads.insert(key) }; return nil }
        let standIn = restoringStandIn(tab, url: url) // a restored tab's address while its page is made
        Task {
            defer { pendingBrowsers.remove(key); chromiumNow.pendingBackgroundLoads.remove(key) }
            let page: any BrowserTab
            do {
                page = try await makeCEFTab(cef.noted("history", await browserTabs.historyStarts.chromium(tab, cef.noted("configured", await chromiumConfiguration(for: tab, key: key, url: url, pane: loadInBackground ? ChromiumNewTabNow.paneID(for: tab, on: daemon, services: pageRequests.services) : nil, startsInBackground: loadInBackground)), cache: self)))
            } catch {
                if let standIn, browsers[key]?.tab === standIn { browsers.removeValue(forKey: key)?.close() }
                guard let tab = browserTabs.tabModel(key), browsers[key] == nil else { return }
                _ = chromiumUnavailable(tab, url: url, reason: browserTabs.cefUnavailable() ?? .startFailed(String(describing: error)))
                onBrowserReady?(key)
                return
            }
            guard goneTabs.tracks(key) else { return page.close() } // closed while it started (release forgot it)
            (page as? CEFTab)?.refusesDownloadsUntilGesture = !browserTabs.wasOpenedHere(tab) // a restored page's own load downloads nothing
            if chromiumNow.pendingBackgroundLoads.remove(key) != nil, let cefTab = page as? CEFTab { CEFBackgroundLoad.start(cefTab, inPane: ChromiumNewTabNow.paneID(for: tab, on: daemon, services: pageRequests.services)) }
            if let standIn, browsers[key]?.tab === standIn {
                swapPage(key, with: page, asleep: standIn.state); standIn.handOver(to: page)
                if let tab = browserTabs.tabModel(key), let notice = browserTabs.takeNotice(for: tab) { browsers[key]?.state.showNotice(notice) }
                return
            }
            let entry = install(page, for: key)
            // By id, not the captured TabModel: a tab moved while its page
            // started (`cmux browser open` then split) has a new model.
            browserTabs.track(page, tabID: key)
            if let tab = browserTabs.tabModel(key), let notice = browserTabs.takeNotice(for: tab) { entry.state.showNotice(notice) }
            onBrowserReady?(key)
        }
        return standIn == nil ? nil : browsers[key]
    }

    /// The URL a browser record may open here. A record from a remote
    /// machine's tree opens only web pages (`RemoteRelayPolicy`): a remote
    /// host must not make this Mac load `file:` or `javascript:` content or
    /// launch an app through a custom scheme.
    private func recordURL(_ tab: TabModel) -> URL? {
        guard let services = pageRequests.services, !services.machines.daemon(forTab: tab).isLocal else {
            return browserTabs.startURL(for: tab).flatMap(URL.init(string:))
        }
        return RemoteRelayPolicy.remoteBrowserURL(tab.url)
    }

    /// The Chromium configuration of `tab` showing `url`, with its
    /// remote-localhost store. A failed proxy start leaves the page blank.
    private func chromiumConfiguration(for tab: TabModel, key: String, url: URL?, pane: BrowserPaneID? = nil, startsInBackground: Bool = false) async -> BrowserTabConfiguration {
        await chromiumConfiguration(for: tab, base: BrowserTabConfiguration(
            id: BrowserTabID(rawValue: key), profile: browserProfile?(key) ?? .default, initialURL: url, pane: pane, startsInBackground: startsInBackground))
    }

    /// `base` with the remote-localhost store of `tab` (every Chromium page a
    /// tab gets goes through here, a hibernated page waking included). A
    /// failed proxy start leaves the page blank, never on this Mac's localhost.
    func chromiumConfiguration(for tab: TabModel?, base: BrowserTabConfiguration) async -> BrowserTabConfiguration {
        await browserRouting.configuration(for: tab, base: base, configure: configureBrowser)
    }

    /// The tab with durable id `key` on any machine.
    func tabModel(_ key: String) -> TabModel? {
        browserTabs.tabModel(key) ?? findTab?(key)
    }

    /// Re-creates Chromium page `key` in the other store (`SignInBrowserRouting.reroute`).
    func reroute(_ key: String, to url: URL?, closesImmediately: Bool = false) {
        browserRouting.reroute(key, to: url, closesImmediately: closesImmediately, hooks: .init(
            hasTab: { [weak self] in self?.tabModel(key) != nil }, entry: { [weak self] in self?.browsers[key] },
            setPending: { [weak self] on in on ? (self?.pendingBrowsers.insert(key).inserted ?? false) : (self?.pendingBrowsers.remove(key) != nil) },
            dropEntry: { [weak self] in self?.browserTabs.untrack(key); self?.browsers.removeValue(forKey: key)?.close() },
            make: { [weak self] target in
                guard let self, let tab = tabModel(key) else { return nil }
                return try await makeCEFTab(await chromiumConfiguration(for: tab, key: key, url: target))
            },
            install: { [weak self] page, hadOld in
                guard let self else { return nil }
                if hadOld { browserTabs.untrack(key) }
                let installed = install(page, for: key)
                if hadOld { pageRequests.media.tabsChanged() }
                browserTabs.track(page, tabID: key); return installed
            },
            ready: { [weak self] in self?.onBrowserReady?(key) }))
    }

    /// Move Tab to Browser Profile (data-model.md 5): an engine fixes a page's store when it makes it, so `key`'s page is
    /// re-made in `profile` (its record already names it) and loads `url`; the old page closes now. History and form input
    /// stay with the old profile. A page made later (deferred, asleep, none yet) takes the profile from the record.
    func recreatePage(_ key: String, in profile: BrowserProfileID, url: URL) {
        guard let old = browsers[key]?.tab, !(old is DeferredBrowserTab), !(old is HibernatedBrowserTab) else { return }
        if old.engineKind == .cef { return reroute(key, to: url) }  // a new browser in the record's request context
        swapPage(key, with: webKit.makeWebKitTab(id: old.id, profile: profile, initialURL: url, zoom: old.state.zoom))
    }

    /// A WebKit page for a Chromium record, with the fallback recorded and
    /// the one-time notice shown when this is the first.
    func fallBack(_ tab: TabModel, url: URL?, reason: CEFUnavailableReason) -> BrowserEntry {
        // The page loads again in WebKit, without Chromium's cookies (a second copy of the app,
        // whose Chromium cannot start while the first holds its profile, shows signed-out pages).
        let tabID = tab.id, code = reason.code
        fallbackLogger.notice("tab \(tabID, privacy: .public) loads in WebKit: Chromium unavailable (\(code, privacy: .public)); its page reloads without Chromium's cookies")
        let fallbacks = browserTabs.fallbacks
        fallbacks.record(reason, source: .recordedTab, machine: browserTabs.daemon(for: tab).machineID, surface: tab.surface)
        return tracked(browserTabs.historyStarts.page(tab, url: url, cache: self) ?? browser(for: tab.id, url: url), tab)
    }

    /// Starts the record write-back and shows a pending fallback notice.
    private func tracked(_ entry: BrowserEntry, _ tab: TabModel) -> BrowserEntry {
        browserTabs.track(entry.tab, for: tab)
        if let notice = browserTabs.fallbacks.takeNotice(machine: browserTabs.daemon(for: tab).machineID, surface: tab.surface) {
            cef.runtimeSource.waitingNotice.show(notice, on: entry.state)
        }
        if let notice = browserTabs.takeNotice(for: tab) { entry.state.showNotice(notice) }
        return entry
    }

    /// Wraps a live page in chrome, keyed by tab id. Pages route their
    /// requests (links in new tabs, popups, `window.close()`) to
    /// `pageRequests`; Chromium pages route app shortcuts to `keyRouter`
    /// (their page window is key, so `ShellWindow` never sees the key).
    @discardableResult
    func install(_ page: any BrowserTab, for key: String) -> BrowserEntry {
        page.delegate = pageRequests
        if let cef = page as? CEFTab { cef.keyRouter = keyRouter; cef.devToolsObserver = self }
        browserRouting.adopt(page, for: key)
        let incognito = cef.stores.offTheRecord.isOffTheRecord(page.profileID) ? incognitoMemory : nil
        let history = browserTabs.privacy.historySource(for: key, incognito?.history ?? history(for: page.profileID))
        let entry = BrowserEntry(tab: page, suggestionEngine: suggestionEngine(forPage: page), history: history)
        pageRequests.routeOmnibarOpens(of: entry.state, page: page)
        mount(entry, as: key)
        if let rerouteURL = (page as? CEFTab)?.takePendingRerouteURL() { reroute(key, to: rerouteURL) }
        return entry
    }

    /// Binds `entry` to tab id `key`: everything of the chrome and the cache that names the tab,
    /// the app's hooks (`onBrowserEntryCreated`, which capture the tab) included. Runs again when a
    /// stand-in's entry moves to its daemon tab (`moveBrowser`): each hook replaces what it set.
    private func mount(_ entry: BrowserEntry, as key: String) {
        let page = entry.tab
        entry.state.tabKey = key
        showPendingNotice(on: entry, key: key); MachineBrowserPages(cache: self).wireChip(entry, page: page, key: key)
        entry.state.onReturnFocusToPage = { [weak self] in self?.onPageFocusRequest?(key) }; entry.state.onNewDocument = { [weak self, weak page] url, replaces in if page?.picturesAtHide == false, let self, self.pageThumbnailURLs[key].map({ $0 != url.absoluteString }) ?? replaces { self.forgetPagePicture(key, kept: true) } } // a page pictured only while shown keeps no picture of a page it left (a stale picture is worse than none): its picture names another URL, or none and the new document replaced a page
        serveAppPages(entry, key: key)
        entry.state.profileBadge = profileBadge?(key)
        onBrowserEntryCreated?(entry)
        if Self.isBrowserPage(page) { onBrowserTab?() }
        if page.engineKind == .cef, let handler = makeExtensionMenuHandler?(key) {
            entry.extensionMenuHandler = handler
            entry.state.extensionMenuHandler = handler
        }
        if agentDrivenTabs.contains(key) { page.markAgent(reading: false, session: agentMarks.sessions[key]) } else if page.isAgentDriven { agentDrivenTabs.insert(key) }
        pageRequests.proxiedTabs.adopt(store: (page as? CEFTab)?.machineStore, key: key)
        pageRequests.siteEngines.follow(entry.state, page: page) // browser.siteEngines for the pages it reaches (#45018)
        browsers[key] = entry
        openTabFeed.follow(page, key: key) { [weak self] page in self?.suggestionEngine(forPage: page) }; pageRequests.media.toolbar.follow(page, key: key) // and the toolbars' media hub summary
        if let tab = page as? CEFTab { (tab.onReadyForKeys, tab.onLaunchMark) = ({ [weak self] in self?.onBrowserReady?(key) }, { DebugTimings.markLaunch($0) }) } // ready for keys (a restored page: its document loaded); its launch marks
        pageInstalls.bump([key])
        // Pages are kept by hibernation, never by the terminal warm set.
        ledger.setRetained(key, false)
        contentDidMount(key)
    }

    /// Stand-in tab `key`'s page and chrome become daemon tab `tab`'s (`PaneBrowserTabOpener.openStandIn`), in the
    /// turn the store swaps the two: nothing is rebuilt or reloaded, and the pane that shows the
    /// stand-in keeps the same view when it moves to `tab`, and its omnibar what was typed into it. False when the stand-in
    /// has no entry (yet) or `tab` has one: `tab` then makes its own.
    func moveBrowser(_ key: String, to tab: TabModel) -> Bool {
        guard browsers[tab.id] == nil, let entry = browsers.removeValue(forKey: key) else { return false } // its entry moves also while its page is pending (a cold Chromium, its first frame): release ends that wait
        release(key, displacing: false)
        mount(entry, as: tab.id)
        goneTabs.track(tab.id, in: browserTabs.daemon(for: tab).store) { [weak self] in self?.release($0) }
        _ = tracked(entry, tab)
        return true
    }

    /// Swaps `tab`'s page for `page` (an adopted popup that arrived after
    /// the tab's placeholder page was created).
    func replacePage(of tab: TabModel, with page: any BrowserTab) {
        let key = tab.id
        browserTabs.untrack(key)
        browsers.removeValue(forKey: key)?.close()
        _ = tracked(install(page, for: key), tab)
        onBrowserReady?(key)
    }

    /// Replaces `key`'s page (hibernation, restore): the old page closes,
    /// the record write-back follows the new one, and panes showing `key`
    /// re-show with the new view. A page woken from hibernation passes the
    /// state it slept on (`asleep`): its omnibar shows that address from the
    /// first frame, not the new page's blank one.
    func swapPage(_ key: String, with page: any BrowserTab, asleep: BrowserTabState? = nil) {
        browserTabs.untrack(key)
        let previous = browsers.removeValue(forKey: key)
        previous?.close()
        install(page, for: key)
        if let asleep { browsers[key]?.state.holdAddress(whileWaking: asleep) }
        if !(page is HibernatedBrowserTab) { browserTabs.track(page, tabID: key) }
        onBrowserReady?(key)
    }

    /// The tab id whose page is `page`.
    func key(of page: any BrowserTab) -> String? {
        browsers.first { $0.value.tab === page }?.key
    }
    /// The tab closed: free everything it held (a conversation tab's view: `onRelease`).
    func release(_ key: String, displacing: Bool = true) { // displacing false: the pane keeps its view (a stand-in's moved to its daemon tab)
        if displacing, terminals[key] != nil, browsers[key] == nil, ((presenter(of: key) ?? withdrawnBy[key]?.value) as? PaneController)?.holdsRelease(of: key, { [weak self] in self?.release(key) }) == true { return } // F1: every release of a closing pane's terminal waits for its landing (its presenter first, else the pane that owned and withdrew it: Cmd-W withdraws first); a page goes now
        withdrawnBy[key] = nil
        onRelease?(key)
        // A closed tab is mirrored nowhere any more (`TabMirrors`); a stand-in moving to its daemon tab keeps nothing to drop.
        if displacing { pageRequests.services?.tabMirrors.remove(key) }
        if let owner = ledger.remove(key), displacing { presenters[owner]?.value?.surfaceWasDisplaced(key) }
        applyLifecycle(lifecycle.send(.removed(key)))
        pendingMounts[key] = nil; framedStandIns.remove(key); pendingBrowsers.remove(key); chromiumNow.pendingBackgroundLoads.remove(key); browserRouting.forgetReroute(key); standInTerminals.forget(key); webKit.takeTabAhead(BrowserTabID(rawValue: key))?.close()
        if displacing { pageFrames?.remove(key); cardPictures?.remove(key); terminalCards.forget(key) } // a closed tab's last pictures go with it
        hibernation?.forget(key)
        agentMarks.forget(key)
        pageRequests.services?.remoteViewPages.forget(key)
        terminals.removeValue(forKey: key)?.close(); attachAhead.drop(key)
        goneTabs.forget(key)
        if let browser = browsers.removeValue(forKey: key) {
            if displacing {
                AfterFrameCommit().run { browser.close() }
            } else {
                browser.close()
            }
        }
        pageInstalls.forget(key)
        browserTabs.untrack(key)
        previews.remove(key); if displacing { lastFrames.remove(key) } // a closed tab's last frame goes with it (#32315)
        forgetPagePicture(key)
        shownPages.remove(key)
        presentationChanges.notify(changed: [key])
    }
}

/// A pane that shows cached content.
@MainActor
protocol SurfacePresenter: AnyObject {
    /// `key`'s view now belongs to another presenter, or its surface was
    /// destroyed. Drop the view if it is still installed here; do not
    /// withdraw or pause it.
    func surfaceWasDisplaced(_ key: String)
    /// `key`, which another presenter took from this one, has no presenter now (it went, or showed another tab):
    /// show it again if it is still the selected tab and nothing shows here.
    func surfaceIsFree(_ key: String)
}

struct WeakPresenter {
    weak var value: (any SurfacePresenter)?
}
