import AppKit
import Foundation
import CmuxNextWakeups

/// One Chromium `Browser` (tabbed window) per cmux pane and profile
/// (browser.md, Decision 1). The first CEF tab shown in the pane creates the
/// window in `hostView`; later tabs join it with `cmux_tab_add`, so
/// extensions see one Chromium window with N tabs. Showing a tab reparents the
/// shared `hostView` into that tab's content view and activates the tab; the
/// fork's tracker follows the reparent and clips the page to the visible
/// part of the view.
final class CEFPaneHost {
    /// Changes only when a pane takes the spare window (`rekey`, CEFSpareWindow).
    var key: CEFPaneKey
    let hostView = CEFHostView()
    unowned let runtime: CEFRuntime

    enum WindowState: Equatable {
        case none
        case creating(request: Int32)
        case live(window: Int32)
    }

    var window: WindowState = .none
    /// Tabs of this host, in creation order.
    private(set) var tabs: [CEFTab] = []
    /// The tab whose creation created the window.
    private var windowTab: CEFTab?
    /// The tab currently shown in `hostView`.
    private(set) weak var visibleTab: CEFTab? { didSet { if let visibleTab { runtime.extensionActionReads.tabShown(visibleTab) } } }
    /// The tab `present` showed while this host's page window was out of the window (`holdFirstFrameIfAppeared`), and any warm same-turn switch tab.
    private(set) weak var shownWithWindowOut: CEFTab?; private(set) weak var sameTurnSwitch: CEFTab?
    /// The browser this host last made Chromium's active tab (its own
    /// `cmux_tab_activate`, or the window's first tab). Chromium echoes an
    /// activation for it, often after the user has moved on.
    var lastActivated: Int32?
    /// This host's active Chromium tab that left Chromium's tab strip, until Chromium reports the tab it
    /// activated in its place (`takesClosedActivesPlace`) or that browser closes (`stripLossEnded`).
    private(set) var closedActive: Int32?
    /// A popup host's about:blank browser that created its Chromium window;
    /// it closes once the popup moved in (`CEFPaneHost+Popups`).
    var placeholder: CEFTab?
    /// The placeholder's page is frozen as soon as its browser exists (the spare window, `CEFSpareWindow`):
    /// it is never shown, so Chromium never learns it is hidden and would run its frames and timers.
    var freezesPlaceholder = false
    /// How long a page that took the placeholder's browser (`adoptPlaceholder`) waits for its first navigation to
    /// commit before it loads once more (CMUX-1004).
    var adoptedCommitBudget: Duration = .milliseconds(1500)
    /// The placeholder's browser is made with no URL (no navigation, so no history entry) and the first
    /// page that joins this window takes it as its own browser (`adoptPlaceholder`), with no `tab_add`:
    /// the cmux pages' spare window (`CEFRuntime.pageSpareWindow`).
    var adoptablePlaceholder = false
    /// An extension's popup window (chrome.windows.create type popup, fork
    /// API 11): the hidden Chromium window this popup host attaches to its
    /// view when the panel first shows it (`CEFPaneHost+PopupWindows`).
    var popupWindow: Int32?
    /// Closes `popupWindow`'s tab when no panel attached the window in time (`closeUnattachedPopupWindow`).
    var popupAttachDeadline: DemandTimer?

    let lifecycleTrace: BrowserLifecycleTrace
    let contextMenus: BrowserContextMenuBuilder

    init(key: CEFPaneKey, runtime: CEFRuntime, lifecycleTrace: BrowserLifecycleTrace = .shared,
         contextMenus: BrowserContextMenuBuilder = .shared) {
        self.key = key
        self.runtime = runtime
        self.lifecycleTrace = lifecycleTrace
        self.contextMenus = contextMenus
        hostView.liveResizeWillStart = { [weak self] in self?.visibleTab?.samplePageBackdrop() }
        hostView.inTree.onAttached = { [weak self] in self?.visibleTab?.applyPageBackground(); self?.visibleTab?.grantPendingFocusIfShown() }
        hostView.fileDrag.target = { [weak self] in self?.visibleTab }
        // The page holds the keyboard: its window is key, or its focus ask waits (a resize motion keeps it attached).
        hostView.layerHosting.holdsFocus = { [weak self] in
            guard let self else { return false }
            return self.visibleTab?.pendingFocus == true || CEFLayerHosting.pageWindowIsKey(over: self.hostView)
        }
        // A first-frame hold that a window change began ends with the grant of the tab shown then (as `holdFirstFrameIfAppeared`).
        hostView.layerHosting.heldGrant = { [weak self] in self?.visibleTab?.grantPendingFocusIfShown() }
    }

    /// The viewport of a tab no pane has shown (Playwright's default page
    /// size, the WebKit render window's too).
    static let hiddenTabViewport = NSSize(width: 1280, height: 800)

    var targetCreationSize: NSSize?
    static func creationSize(for bounds: NSSize, targetSize: NSSize? = nil) -> NSSize {
        if bounds.width >= 1, bounds.height >= 1 { return bounds }
        if let targetSize, targetSize.width >= 1, targetSize.height >= 1 { return targetSize }
        return hiddenTabViewport
    }

    func add(_ tab: CEFTab) {
        tabs.append(tab)
    }

    /// True when Chromium window `id` is this host's (never window 0).
    func owns(window id: Int32) -> Bool {
        let recorded: Int32? = if case .live(let window) = window { window } else { nil }
        return CEFWindowIdentity.owns(recorded: recorded, reported: id) { liveWindowIDs }
    }

    /// The windows this host's tabs are in now.
    private var liveWindowIDs: [Int32] {
        guard let shim = runtime.shim else { return [] }
        return tabs.compactMap { tab in tab.awaitsWindowMove ? nil : tab.browserID.map { shim.tabWindowID($0) } }
    }

    var isCreatingWindow: Bool {
        if case .creating = window { return true }
        return false
    }

    var isLive: Bool {
        if case .live = window { return true }
        return false
    }

    /// A browser of this window, to address it (cmux_tab_add, moves). A
    /// popup still in its opener's window is not one, nor a closing tab's browser: its close (`CEFTab.close`) is
    /// sent and Chromium refuses a `tab_add` next to it once the window is going (`liveAnchor`).
    var anchorBrowser: Int32? { tabs.lazy.filter { !$0.awaitsWindowMove && !$0.isClosed }.compactMap(\.browserID).first }

    /// A live browser of this window a new tab joins next to (`addToWindow`). A closed tab keeps its browser
    /// and its place in `tabs` until Chromium reports the close (`CEFTab.browserDidClose`), so closing a pane's
    /// Chromium tabs and opening one again within that time (Leo, NIGHTLY 2026-12-09: "i closed a few chromium
    /// tabs then reopned them real quick") addressed a browser Chromium was closing: `tab_add` returned 0 and the
    /// tab showed "The Chromium engine is not available in this build" (`CEFTab.creationFailed`).
    private var liveAnchor: Int32? { tabs.lazy.filter { !$0.isClosed }.compactMap(\.browserID).first }

    /// True while this host's window holds only browsers whose close was sent: Chromium ends the window with them.
    var windowIsClosing: Bool {
        liveAnchor == nil && tabs.contains { $0.isClosed && $0.browserID != nil }
    }

    /// Tabs that asked for a browser while the window was closing (`waitForClosingWindow`); they get a new
    /// window once its last browser closed (`removed`), or at `closingWindowWaitBound`.
    private(set) var waitingForClosingWindow: [WeakCEFTab] = []
    private var closingWindowWait = 0
    /// How long a tab waits for a closing window to end before it makes a window of its own anyway (Chromium
    /// closes a browser in tens of milliseconds; this bound only covers a close it never reports).
    var closingWindowWaitBound: Duration = .seconds(2)
    private let closingWindowDeadline = DemandTimer(owner: "CEFPaneHost.closingWindow")
    /// Tests run the bound's block when they choose; nil: `closingWindowDeadline`.
    var afterDelay: ((Duration, @escaping @MainActor @Sendable () -> Void) -> Void)?

    /// Runs a block at the end of this run-loop turn (`CEFLayerHosting.atEndOfTurn`); tests run it when they choose.
    var endOfTurn: CEFLayerHosting.Scheduler = { CEFLayerHosting.atEndOfTurn($0) }
    /// How a page that took its pane's next size ahead of a commit tells it laid out there (``CEFCommitLayoutWait``);
    /// tests pass their own.
    var commitLayoutWait = CEFCommitLayoutWait()
    /// Whether a host visibility pass is queued for this run-loop turn.
    private var hostVisibilityPending = false
    /// Tabs shown before their browser existed, created once the frame committed (`createAfterCommit`).
    private(set) var deferredCreations: [WeakCEFTab] = []

    /// The host view's visibility is derived: hidden unless the shown tab is
    /// not concealed. A conceal queues one pass for the end of this run-loop
    /// turn (before the frame commits), so a same-pane switch, which conceals
    /// the old tab and presents the new one in the same turn, never takes the
    /// page window off screen (cx-asb1: Chromium then saw a window hide/show
    /// instead of a tab switch, about 100 ms late under load).
    func setNeedsHostVisibility() {
        guard !hostVisibilityPending else { return }
        hostVisibilityPending = true
        let main = CFRunLoopGetMain()
        CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            // main-proof: a CFRunLoopGetMain() block runs on the main thread
            MainActor.assumeIsolated { self?.applyHostVisibility() }
        }
        CFRunLoopWakeUp(main)
    }

    private func applyHostVisibility() {
        hostVisibilityPending = false; sameTurnSwitch = nil
        let hidden = visibleTab.map(Self.hidesHost) ?? true
        if hostView.isHidden != hidden { hostView.isHidden = hidden }
    }

    /// Called when a tab's content view enters a window: show that tab.
    func present(_ tab: CEFTab, in container: NSView) {
        lifecycleTrace.record(tab.id, "host-present hidden=\(hostView.isHidden) created=\(tab.browserID != nil)")
        // The fork orders the page window of a hidden host, or of one in no window, out by the end of that turn.
        let windowOut = hostView.isHidden || hostView.window == nil || hostView.window !== container.window; sameTurnSwitch = (!windowOut && (hostVisibilityPending || (visibleTab != nil && visibleTab !== tab))) ? tab : nil
        hostView.inTree.willPresent(browser: tab.browserID) // Before the move: another tab's page never shows here.
        if hostView.superview !== container {
            // A direct addSubview moves the view without taking it out of the window: the page's child window is not
            // re-added (about 3 ms of window ordering on each tab switch).
            hostView.frame = container.bounds
            hostView.autoresizingMask = [] // The tab's content view lays it out (page frame beside a docked DevTools).
            container.addSubview(hostView, positioned: .below, relativeTo: nil)
        }
        // The content lifecycle decides visibility; entering a window does not override a hide it applied (a pane
        // parked off screen). Only then may the in-tree container show this tab's own page again.
        hostView.isHidden = Self.hidesHost(tab)
        visibleTab = tab
        hostView.inTree.didPresent(browser: tab.browserID)
        // A page given its address before any pane showed it loads from this frame; its browser comes after it.
        tab.startLoadAwaitingBrowser()
        shownWithWindowOut = windowOut ? tab : nil
        tab.applyHostBackdrop()
        // Tabs from windows cmux does not host go to a pane, never a panel.
        if !holdsOwnTab { runtime.lastShownHost = self }
        if hostsExtensionWindows { runtime.lastShownWebHost = self }
        if attachPopupWindowIfNeeded(tab) { return }
        // A tab shown before its browser exists (a new tab, a hibernated one waking) gets it once
        // this turn's frame is committed: building or joining a Chromium window holds the main
        // thread (`create_window`, `tab_add`), and the tab's toolbar and themed page area must be
        // on screen in the frame of the key that asked for it (PL-cef-tab: < 10 ms).
        if tab.browserID == nil, !tab.awaitsWindowMove { createAfterCommit(tab); runtime.spareWindow.loadAhead(for: tab, in: self); return } // its address loads from this turn, in the page it takes after the frame
        ensureCreated(tab)
        if tab.awaitsWindowMove {
            // Still in its opener's window: activating it there would show
            // it in the opener's pane. It moves into this host's window.
            ensureOwnWindow(for: tab)
        } else {
            holdFirstFrameIfAppeared(tab)
            showBrowser(of: tab)
            tab.grantPendingFocusIfShown()
        }
    }

    /// True when Chromium activating `tab` is a choice made inside Chromium
    /// (an extension switching the window's tab), not the echo of this
    /// host's own activation or tab creation: only then may the App select
    /// the tab. A window with one tab has nothing to switch.
    func isForeignActivation(of tab: CEFTab) -> Bool {
        guard tabs.count > 1, visibleTab !== tab, let browser = tab.browserID else { return false }
        return browser != lastActivated
    }

    /// Chromium's tab strip lost `browser` (closed, or moved to another window). A strip that loses its
    /// active tab activates a neighbour itself and reports it next, inside the same notification.
    func stripLost(_ browser: Int32) { if browser == lastActivated { closedActive = browser } }

    /// True when Chromium activating `browser` is its own pick of a successor for the active tab its strip
    /// just lost. That is no extension's choice and the App does not select it: which tab a pane shows
    /// after a close is the App's close rule alone (the pick put another web tab over the tab the rule
    /// chose). `browser` is Chromium's active tab from here on.
    func takesClosedActivesPlace(_ browser: Int32) -> Bool {
        guard closedActive != nil else { return false }
        closedActive = nil
        lastActivated = browser
        return true
    }

    /// The lost tab's browser closed: an activation Chromium reports after this is not that loss's.
    func stripLossEnded(_ browser: Int32) { if closedActive == browser { closedActive = nil } }

    /// Called when a tab's content view leaves its window.
    func conceal(_ tab: CEFTab) {
        lifecycleTrace.record(tab.id, "host-conceal wasShown=\(visibleTab === tab)")
        guard visibleTab === tab else { return }
        visibleTab = nil
        // The tab view can leave its window before the content lifecycle's visibility callback.
        // Queue the derived host pass here too so callback ordering cannot leave the Chromium child
        // window visible after the page is parked.
        setNeedsHostVisibility()
    }

    // MARK: Creation

    /// Creates `tab`'s browser after the current run-loop pass committed its frame: one main
    /// run loop observer after every other one of the pass (Core Animation's commit runs before
    /// it), once. The run loop is woken after, so what the creation changed commits in the next pass.
    func createAfterCommit(_ tab: CEFTab) {
        guard !deferredCreations.contains(where: { $0.tab === tab }) else { return }
        deferredCreations.append(WeakCEFTab(tab))
        guard deferredCreations.count == 1 else { return }
        AfterFrameCommit().run { [weak self] in self?.createDeferred() }
    }

    /// Makes the browsers of the tabs shown before theirs existed (the observer of `createAfterCommit`; tests call it).
    func createDeferred() {
        let waiting = deferredCreations.compactMap(\.tab)
        deferredCreations.removeAll()
        // A tab an agent's command made meanwhile (`CEFAgentRelay.createBrowser`) was shown by that creation.
        for tab in waiting where !tab.isClosed && tabs.contains(where: { $0 === tab }) { ensureCreated(tab) }; if !waiting.isEmpty { runtime.spareWindow.closeAheadLeft(by: self) } // a page that loads ahead for a tab that closed meanwhile
    }

    /// Starts `tab`'s browser: a new Chromium window, or a tab of this host's live or coming one.
    /// True when it joined the live window as Chromium's active tab (`tab_add` with activate). A shown tab that joins a
    /// live window gets present's page-shown and geometry steps here, whoever made it: the creation after the frame
    /// (`createDeferred`), or an agent's command in the turn the page showed (`CEFAgentRelay.createBrowser`, before that
    /// creation, which then finds the browser made). A window still being built shows its shown tab in `windowCreated`.
    @discardableResult
    func ensureCreated(_ tab: CEFTab) -> Bool { // perf-hot: 10ms new-tab (a new Chromium tab's browser)
        guard tab.browserID == nil, tab.isCreationPending == false, runtime.acceptsNewBrowsers, let shim = runtime.shim else { return false }
        switch window {
        case .none:
            let request = runtime.makeRequestToken()
            let size = Self.creationSize(for: hostView.bounds.size, targetSize: targetCreationSize)
            // A host no pane has laid out (a background tab an agent drives, a
            // pane under a page) takes the size its window starts at, so a
            // later layout pass does not shrink it back to nothing.
            if hostView.window == nil, hostView.bounds.size != size { hostView.setFrameSize(size) }
            let contextKey = runtime.contextKey(for: key)
            if key.offTheRecord {
                // An in-memory profile: no directory, released when the
                // incognito session ends.
                runtime.offTheRecordContexts[key.profile, default: []].insert(contextKey)
            } else {
                // CEF refuses a request context whose cache directory is missing.
                try? FileManager.default.createDirectory(at: URL(filePath: contextKey), withIntermediateDirectories: true)
            }
            // A remote-localhost store: its context must use the proxy before
            // its first request, or localhost would reach this Mac.
            if let store = tab.machineStore,
               shim.setContextProxy(contextKey, Int32(store.proxyPort)) != 1
                || shim.contextProxyState(contextKey) < 0 {
                tab.creationFailed()
                return false
            }
            // A browser profile's own proxy (#24432), also before the first
            // request: a page the shim cannot proxy never opens (fail closed).
            if tab.machineStore == nil, !key.offTheRecord, key.machineKey == nil, !runtime.applyProfileProxy(key.profile) {
                tab.creationFailed()
                return false
            }
            tab.isCreationPending = true
            windowTab = tab
            window = .creating(request: request)
            runtime.pendingWindows[request] = self
            // The first frame takes this pane's theme scope (room,
            // workspace), which may differ from the app theme.
            shim.setBackgroundColor(PageBackground.themeARGB(in: hostView))
            #if DEBUG || CMUX_BENCH_HOOKS
            ChatOpenTrace.shared.mark(.cefWindowCreate, chromiumPane: key.pane.rawValue)
            #endif
            let initialURL = adoptablePlaceholder && placeholder === tab ? "" : tab.takeInitialURLString()
            let create = {
                CEFStartSteps.shared.createWindow {
                    shim.createWindow(request, Unmanaged.passUnretained(self.hostView).toOpaque(),
                                      max(size.width, 1).clampedInt32, max(size.height, 1).clampedInt32, initialURL, contextKey)
                }
            }
            #if DEBUG || CMUX_BENCH_HOOKS
            let started = keepingKey { runtime.benchMarks.span("cef.create_window", create) }
            #else
            let started = keepingKey(create)
            #endif
            if started != 1 {
                runtime.pendingWindows[request] = nil
                window = .none
                tab.creationFailed()
            }
            return false
        case .creating:
            // Joins the window once it exists (windowCreated).
            tab.isCreationPending = true
            return false
        case .live:
            let joined = addToWindow(tab)
            if joined, visibleTab === tab, !tab.awaitsWindowMove { showBrowser(of: tab, activate: false) }
            return joined
        }
    }

    /// Adds `tab` to the live window; the shown tab becomes Chromium's active tab in the same call
    /// (the one activation of it). It takes the spare page made ahead when one is ready, with no
    /// `tab_add` (`CEFPaneHost+SparePage`), except inside OnAfterCreated (`windowCreated`), where moving
    /// a tab between tab strips would re-enter Chromium's tab insertion. True when it joined as the active tab.
    @discardableResult
    private func addToWindow(_ tab: CEFTab, takesSparePage: Bool = true) -> Bool {
        guard runtime.shim != nil else { return false }
        guard let anchor = liveAnchor else {
            // Every browser of the window is closing: Chromium ends the window with them, and refuses a tab next
            // to them. The tab waits for that close, then makes a new window (`removed`).
            if windowIsClosing { waitForClosingWindow(tab); return false }
            // No live browser remains in this host (e.g. its live tabs closed or moved out while an
            // uncreated tab stayed in `tabs`): reset to `.none` and create a fresh window instead of
            // dropping `tab`'s creation and leaving it stuck loading forever.
            window = .none
            return ensureCreated(tab)
        }
        tab.isCreationPending = true
        let activates = visibleTab === tab
        let spare = adoptPlaceholder(tab) ?? (takesSparePage ? joinSparePage(tab, anchor: anchor, activates: activates) : nil)
        let browser = spare ?? tabAdd(tab, anchor: anchor, activates: activates)
        if browser == 0 {
            tab.creationFailed()
        } else if tab.browserID == nil {
            runtime.register(tab, browser: browser)
        }
        // Chromium's echo of this activation is this host's own (`isForeignActivation`).
        if browser != 0, activates { lastActivated = browser }
        closeSparePlaceholder(joined: tab)
        return browser != 0 && activates
    }

    func windowCreated(browser: Int32, request: Int32) {
        CEFStartSteps.shared.firstWindowEnded()
        guard case .creating(let expected) = window, expected == request, let tab = windowTab else {
            return lateWindowCreated(browser: browser, request: request)
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        ChatOpenTrace.shared.mark(.cefWindowCreated, chromiumPane: key.pane.rawValue)
        runtime.benchMarks.point("cef.window_created")
        #endif
        let windowID = runtime.shim?.tabWindowID(browser) ?? 0
        window = .live(window: windowID)
        lastActivated = browser
        runtime.register(tab, browser: browser)
        hostView.pageWindowCreated(browser: browser, shim: runtime.shim, apiVersion: runtime.forkAPIVersion)
        // Tabs shown or created while the window was being built. The window's first tab is its
        // active one until a shown tab joins it as active (`tab_add` with activate).
        var active = tab
        for waiting in tabs where waiting !== tab && waiting.browserID == nil && waiting.isCreationPending {
            waiting.isCreationPending = false
            if addToWindow(waiting, takesSparePage: false) { active = waiting }
        }
        if let visible = visibleTab, !visible.awaitsWindowMove, visible !== active, let id = visible.browserID {
            lastActivated = id
            hostView.inTree.movingPage { _ = runtime.shim?.tabActivate(id) }
        }
        // The shown tab's page-shown and geometry steps, out of Chromium's creation stack (this
        // runs inside OnAfterCreated): a tab queued while the window was being built, or the
        // window's own tab whose pane moved since the window took its first frame (a pane
        // growing in on its split spring), would keep the place and clip the fork read then.
        endOfTurn { [weak self] in self?.showCreatedWindow() }
        refreshExtensionActions()
        runtime.extensionStores.store(for: key.profile).refresh()
        runtime.orphans.windowBecameLive(self)
        runtime.spareWindow.windowCameUp(self)
        runtime.pageSpareWindow?.windowCameUp(self)
        if tabs.contains(where: \.awaitsWindowMove) {
            // Never inside OnAfterCreated (Chromium's tab insertion): moving
            // a tab between tab strips there would re-enter it.
            Task { @MainActor [weak self] in self?.movePopupsIn() }
        }
    }

    /// Chromium made the browser of a window request whose tab closed while the window was built
    /// (or of a request this host no longer waits for): no tab shows it, so it closes, never to show
    /// or leak. Tabs queued for that window would wait for it forever, the pane blank: they ask for
    /// a window again, the shown one first, so it is the new window's own tab: at the end of the
    /// turn, never inside Chromium's creation stack (this runs inside OnAfterCreated).
    private func lateWindowCreated(browser: Int32, request: Int32) {
        runtime.shim?.close(browser)
        guard case .creating(let expected) = window, expected == request else { return }
        window = .none
        let waiting = tabs.filter { $0.browserID == nil && $0.isCreationPending }
        for tab in waiting { tab.isCreationPending = false }
        endOfTurn { [weak self] in self?.recreateWindow(for: waiting) }
    }

    /// `tab` asked for a browser while every browser of this window was closing (`windowIsClosing`): it waits,
    /// not failed, and asks again when the window ended (`removed`) or at `closingWindowWaitBound`.
    private func waitForClosingWindow(_ tab: CEFTab) {
        waitingForClosingWindow.removeAll { $0.tab == nil }
        guard !waitingForClosingWindow.contains(where: { $0.tab === tab }) else { return }
        lifecycleTrace.record(tab.id, "waits-for-closing-window")
        waitingForClosingWindow.append(WeakCEFTab(tab))
        guard waitingForClosingWindow.count == 1 else { return }
        closingWindowWait += 1
        let wait = closingWindowWait
        let atBound: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.closingWindowWait == wait else { return }
            self.endClosingWindowWait()
        }
        if let afterDelay {
            afterDelay(closingWindowWaitBound, atBound)
        } else {
            closingWindowDeadline.schedule(after: closingWindowWaitBound) { @MainActor in atBound() }
        }
    }

    /// The closing window ended, or its wait reached its bound: the waiting tabs ask for a browser again. A
    /// window still closing at the bound (Chromium never reported its close) is left to end on its own.
    private func endClosingWindowWait() {
        guard !waitingForClosingWindow.isEmpty else { return }
        let waiting = waitingForClosingWindow.compactMap(\.tab)
        waitingForClosingWindow.removeAll()
        closingWindowWait += 1
        closingWindowDeadline.cancel()
        if case .live = window, liveAnchor == nil { window = .none }
        recreateWindow(for: waiting)
    }

    private func recreateWindow(for waiting: [CEFTab]) {
        let open = waiting.filter { tab in !tab.isClosed && tabs.contains(where: { $0 === tab }) }
        // The first creates the window; the rest join it when it comes up (`windowCreated`). A
        // window that came up since (a tab shown meanwhile) takes them now, as `createDeferred` does.
        for tab in open.filter({ $0 === visibleTab }) + open.filter({ $0 !== visibleTab }) { ensureCreated(tab) }
        // A popup still in its opener's window waited for this window too (`ensureOwnWindow`).
        if case .none = window, let popup = tabs.first(where: \.awaitsWindowMove) { ensureOwnWindow(for: popup) }
    }

    /// A tab Chromium opened in this window (target=_blank, window.open,
    /// chrome.tabs.create, a window request the fork placed here). It is
    /// handed to the host app through the opener's delegate as `.adoptTab`,
    /// which keeps `window.opener`.
    /// A `.popup` becomes a floating panel page with its own window
    /// (`adoptPopup`); `bounds` are its window features. `url`: where the
    /// tab goes, when the shim matched its request (`CEFCreatedBy.url`).
    func adoptChromiumTab(browser: Int32, disposition: BrowserNewTabDisposition = .foregroundTab, bounds: CGRect? = nil,
                          url: String? = nil) {
        // The spare window has no pane to announce it to: the tab that takes it adopts it.
        if let spare = runtime.spareWindowHolding(self) { return spare.park(browser, disposition: disposition, bounds: bounds, url: url) }
        let opener = visibleTab ?? tabs.last
        if disposition == .popup { return adoptPopup(browser: browser, bounds: bounds, opener: opener) }
        let tab = CEFTab(id: .random(), profile: key.profile, host: self, runtime: runtime)
        // Same window, same store: a popup of a remote machine's localhost
        // page keeps its store and navigation guard.
        tab.machineStore = opener?.machineStore
        tab.navigationGuard = opener?.navigationGuard ?? .none
        // Opened in an agent's window: the opener's pane window is its home (`returnHome` when shown).
        tab.homeHost = opener?.homeHost
        tab.isCreationPending = true
        add(tab)
        runtime.register(tab, browser: browser)
        // Opened by a page: past a new tab's first paint (PageBackground), and
        // Chromium, not us, drives its document, so its page area is its own.
        tab.reachedFirstRealPage(settled: true)
        tab.replayEarlyEvents()
        // A background window.open's tab has no address yet (its opener's renderer starts the load later): it shows
        // where it goes, loading, from now, so its tab is never made as a blank page ("New Tab", Lawrence 2026-12-02).
        // A foreground tab is shown at once and takes Chromium's own address (and the same-pane reuse never closes a
        // window.open the page holds a handle to).
        if disposition == .backgroundTab, let url = url.flatMap(URL.init(string:)) { tab.startsAdoptedLoad(to: url) }
        tab.inheritDelegates(from: opener)
        // Chromium made a foreground tab this window's active tab, and a page window draws its active tab: the
        // opener's pane, its tab still selected, showed the new page (blank while it loads) until the new tab's own
        // tab came, and the opener was a hidden page meanwhile, so closing the new tab came back to a blank page area
        // (Lawrence, 2026-12-01, Gmail: "i think we unload websites way too fast"). As for a popup: the pane shows its
        // own tab again on the next turn (this may run inside Chromium's tab insertion, which forbids tab strip
        // changes), and the new tab takes the window when its tab shows (`present`).
        Task { @MainActor [weak self] in self?.reactivateVisibleTab() }
        opener?.emit(.adoptTab(tab, disposition))
    }

    func removed(_ tab: CEFTab) {
        tabs.removeAll { $0 === tab }
        if windowTab === tab { windowTab = nil }
        if visibleTab === tab { visibleTab = nil }; if sameTurnSwitch === tab { sameTurnSwitch = nil }
        if placeholder === tab { placeholder = nil }
        // The resize deadline addresses the page window through a live browser of it.
        hostView.layerHosting.windowBrowsersChanged(tabs.filter { !$0.awaitsWindowMove }.compactMap(\.browserID))
        hostView.inTree.windowBrowsersChanged(tabs.filter { !$0.awaitsWindowMove }.compactMap(\.browserID))
        // A taken spare whose tab closed before it joined: the spare again.
        if !holdsOwnTab, tabs.count == 1, placeholder != nil { runtime.spareWindowServing(key)?.giveBack(self, runtime: runtime) }
        if tabs.isEmpty {
            // A spare page no tab took never outlives its window's tabs (`CEFSpareWindow.page`).
            runtime.spareWindow.closePage(in: self)
            window = .none
            hostView.layerHosting.stop()
            hostView.inTree.stop()
            hostView.removeFromSuperview()
            if runtime.hosts[key] === self, holdsOwnTab || isOwnTabHost || isDroppable { runtime.hosts[key] = nil }
        } else if case .live = window, !tabs.contains(where: { $0.browserID != nil }) {
            // The last live browser left while uncreated tabs remain in `tabs`: the host no longer has a
            // live Chromium window, so the next tab to materialize creates a new window cleanly.
            runtime.spareWindow.closePage(in: self)
            window = .none
            hostView.layerHosting.stop()
        }
        // Tabs opened while the window closed: its last browser is gone, so they make a new one, at the end of
        // the turn (this runs inside Chromium's OnBeforeClose).
        if !waitingForClosingWindow.isEmpty, !windowIsClosing {
            endOfTurn { [weak self] in self?.endClosingWindowWait() }
        }
        // A lent tab closed while its window was still being made: the placeholder goes too.
        if isAgentHost { retireIfUnused() }
    }

    /// A pane host with no tabs left holds no window either (`removed`), so the runtime lets it go: a pane
    /// whose pages all hibernated keeps no `CEFHostView` (and its layers) per pane, and its next page makes a
    /// fresh host and window as this one would have. It stays while it is the spare, a placeholder's, an
    /// extension popup's, still creating a page or a window (`pendingWindows`), or home to a tab an agent drives
    /// (`hasLentTabs`).
    private var isDroppable: Bool {
        placeholder == nil && popupWindow == nil && deferredCreations.isEmpty && !isSpare && !hasLentTabs
            && !runtime.pendingWindows.values.contains { $0 === self }
    }

    func refreshExtensionActions() {
        for tab in tabs { runtime.extensionActionReads.refresh(tab) }
    }
}

/// A tab a host creates after the frame commits; weak, so a tab closed meanwhile goes.
struct WeakCEFTab {
    weak var tab: CEFTab?
    init(_ tab: CEFTab) { self.tab = tab }
}
