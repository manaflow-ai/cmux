import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups
import Foundation

/// A Chromium window made at an idle moment before a pane needs one, so a
/// pane's first Chromium tab joins a live window (`cmux_tab_add`) instead of
/// building one. Building a Chromium browser window holds the main thread
/// (about 0.8 s in a macOS 26 VM, mostly `-[NSWindow initWithContentRect:]`
/// waiting on the window server; os-smoke, 2026-10-18), which the tab then
/// showed as a stall: every pane's first Chromium tab, not only the process's
/// first (PL-cef-tab, 2026-10-23).
///
/// The spare is a host of the default profile's own store with an
/// about:blank placeholder, in no pane (its window starts at the hidden-tab
/// viewport). The first host the default profile's own store needs takes it
/// (`take`): it is re-keyed, the tab joins its window, and on the next
/// main-actor turn the placeholder closes (`CEFPaneHost.closeSparePlaceholder`).
/// When that tab closes before the window shows it, the host becomes the
/// spare again (`giveBack`). Another profile, a remote machine's store or an
/// incognito window gets a window of its own as before. At most one untaken
/// spare at a time, made only while no other Chromium window is being built;
/// each take, and any window that comes up while none is ready, reports
/// `onNeeded`, so the warmup makes the next spare at the next idle moment (`ChromiumWarmup`).
///
/// The spare is no window request's target (`CEFWindowRequests`): a page
/// or extension that asks for a tab with no window of its own still opens a
/// cmux tab. A tab Chromium puts into the spare's window anyway (an
/// extension's `chrome.tabs.create` targets its last window) waits there
/// (`park`) and is adopted by the first tab that takes the spare.
///
/// The spare window also holds one spare page (`page`): a Chromium browser made at the next idle
/// moment after the window is up, with an empty URL (no navigation, so no history entry), in the
/// background (Chromium counts it hidden), belonging to no tab. A new tab of the default profile's
/// own store takes it instead of `cmux_shim_tab_add` (`CEFPaneHost+SparePage`), which held the main
/// thread about 12 ms per new tab, as Chrome on Android's WarmupManager keeps a spare WebContents
/// outside the tab model. Each take reports `onNeeded`, so the next idle moment makes the next one.
///
/// The cmux pages' off-the-record store has a spare window of its own (`CEFRuntime.pageSpareWindow`,
/// no spare page): each cmux page (an agent chat, Settings, a Markdown viewer) after the first joins a
/// window made at an idle moment instead of building its own on the open's turn (`create_window` to
/// `first_window`, about 80-160 ms per page on a fast Mac). Chrome keeps one window for many pages
/// (tabs) and builds no window ahead; cmux differs because a Chromium window draws only its active
/// tab and cmux pages show at once, each in its own pane, so each page needs a window of its own;
/// the next one is made ahead, as Android's WarmupManager makes a spare WebContents. That window is
/// of the pages' store only: a page never takes a web tab's spare, nor a web tab the pages' one, so
/// cmux pages and outside web content never share a window or a store.
///
/// The web tabs' spare window and page are kept only while a web page is live or one is likely
/// soon (`webPagesChanged`, `webPageLikely`): once no web page has a live browser (every web tab
/// closed or hibernated) for `releaseAfter`, both close (`released`), so their two renderers exit.
/// With 500 hibernated web tabs they cost about 214 MB RSS / 53 MB footprint over an empty app
/// (fleet infinite-tabs bench). A tab that wakes meanwhile builds its own window, as a pane whose
/// window closed does; its page coming live, or a reach for a web tab, makes them again at the next
/// idle moment. The cmux pages' spare is never released.
final class CEFSpareWindow {
    static let panePrefix = "spare-"

    /// The store its window is of: the default profile's own (web tabs), or the cmux pages'
    /// off-the-record profile (`CEFRuntime.pageSpareWindow`).
    let profile: BrowserProfileID
    let offTheRecord: Bool

    init(profile: BrowserProfileID = .default, offTheRecord: Bool = false) {
        self.profile = profile
        self.offTheRecord = offTheRecord
    }

    /// True when `key` is a pane of this spare's store (that profile's own, no remote machine's).
    func serves(_ key: CEFPaneKey) -> Bool {
        key.profile == profile && key.offTheRecord == offTheRecord && key.machineKey == nil
    }

    /// Only the default profile's spare window makes a spare page (a new web tab takes it).
    private var makesSparePages: Bool { !offTheRecord && Self.makesPages }

    enum State: String {
        case none, creating, live, taken, closed
    }

    private(set) var host: CEFPaneHost?
    /// Whether a spare was made in this process (`state` says `taken` after its take).
    private var made = false
    /// No spare is ready (a pane took it, or a tab's own window came up first): the next idle
    /// moment may make one (`ChromiumWarmup`).
    var onNeeded: (@MainActor () -> Void)?
    /// Tabs Chromium created in the spare's window before a tab took it.
    private var parked: [(browser: Int32, disposition: BrowserNewTabDisposition, bounds: CGRect?, url: String?)] = []
    /// The untaken spare page, the host whose window it is in (the spare's, or the pane's that took
    /// that window until its placeholder closes), how it is frozen, and whether it loaded anything (an
    /// extension navigated it, `unownedLoadEvent`), and the tab whose address it loads already (`loadAhead`). At most one.
    var page: (browser: Int32, host: CEFPaneHost, freeze: CEFPageFreeze, loaded: Bool, ahead: (tab: ObjectIdentifier, url: String, host: ObjectIdentifier)?)?
    /// Debug Settings > Browser Page Loading > "Make new Chromium tab pages ahead" (`BrowserPageTunables.all`).
    /// On by default (2026-11-05: a promising unlock is not kept opt-in); memory pressure holds it (`follow(_:)`).
    /// Off: no spare page is made, no tab takes one, and one left waiting closes at the next new tab (`takePage`).
    nonisolated static let pageSetting = Tunable<Bool>.toggle(
        "browserPage.sparePage", BrowserPageTunables.section, "Make new Chromium tab pages ahead",
        help: "One Chromium page is made ahead at an idle moment, frozen and hidden, and the next new tab you open takes it instead of waiting for Chromium to make its page. A new page is made at the next idle moment after each take. Off makes each tab's page when the tab opens.",
        default: true, code: "CEFSpareWindow.pageSetting")
    static var makesPages: Bool { pageSetting.value }
    /// The app's memory pressure events (`follow(_:)`; nil: none), whose level holds pages as Chrome's Memory Saver
    /// drops a spare renderer first. Each page this window would make asks them (`preparePage`).
    private var memoryPressure: MemoryPressureEvents?, pressureObservation: MainActorHandlerRegistration<MemoryPressureLevel>?
    /// Non-nil inside the `tab_add` that makes the spare page: the browsers Chromium created during the
    /// call (`CEFRuntime.browserCreated`). The page's is not a Chromium tab to adopt; any other one is,
    /// once the call returned and the page is known.
    private var createdDuringPage: [(browser: Int32, window: Int32, created: CEFCreatedBy)]?
    /// A spare page's `tab_add` longer than this stalled the main thread: the page saves a new tab about
    /// 12 ms (`cef.tab_add` p95 15 ms). One second leaves room for the first page of a cold start (Chromium's
    /// code and color tables not yet paged in) and is still far below the 2.6-7.1 s stalls it stops repeating.
    static let stallBudget: Duration = .seconds(1)
    /// How long no page is made ahead after one stalled (`restsUntil`).
    static let stallRest: Duration = .seconds(30 * 60)
    /// The clock the stall guard reads (tests move it).
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Set when a spare page's `tab_add` took longer than `stallBudget`: until then no page is made ahead,
    /// and each new tab makes its own with `tab_add` (as with the switch off). NIGHTLY eb6aad6, 2026-11-09
    /// 00:14-00:32Z: three spare pages in one process held the main thread 7.1 s, 3.3 s and 2.6 s, each at
    /// 1-4 % CPU, blocked on page-ins inside Chromium's new-browser setup (`chrome::AddTabAt` ...
    /// `ColorProviderManager::GetColorProviderFor`, partition_alloc). Work cmux chooses to do ahead must
    /// stop when the machine makes it slow, not repeat at every idle moment.
    private(set) var restsUntil: ContinuousClock.Instant?
    /// How long the web spare window and page stay once no web page is live (`webPagesChanged`).
    static let releaseQuiet: Duration = .seconds(60)
    /// `releaseQuiet`, per spare (tests shorten it).
    var releaseAfter = CEFSpareWindow.releaseQuiet
    /// The one-shot deadline of a pending release: it exists only while no web page is live and the
    /// spare window or page is held, and a web page coming live cancels it.
    private var releaseTimer: DemandTimer?
    /// The web spare window and page were closed because no web page was live (`webPagesChanged`):
    /// none is made (`prepare` refuses) until a web page is live again or one is likely (`webPageLikely`).
    private(set) var released = false
    /// A hibernation closed the spare while another web page remained live. The browser-close event for
    /// the hibernated page must not immediately rewarm it; a new web registration or an explicit likely
    /// signal clears this suppression.
    private var releasedForHibernation = false

    var state: State {
        guard let host else { return made ? .taken : .none }
        guard host.placeholder != nil else { return .closed }
        return host.isLive ? .live : host.isCreatingWindow ? .creating : .closed
    }

    func isSpare(_ candidate: CEFPaneHost) -> Bool { host === candidate }

    /// `waiting` or `none`: the spare page made ahead (`debug.cef` `spare_page`).
    var pageState: String { page == nil ? "none" : "waiting" }
    /// Spare pages a new tab took in this runtime (`debug.cef` `spare_pages_taken`); a page the take refused
    /// (navigated or moved by an extension) is no take.
    private(set) var pagesTaken = 0
    /// cmux pages that took the placeholder as their own browser (`CEFPaneHost.adoptPlaceholder`, `debug.cef`).
    var placeholdersAdopted = 0

    /// Starts the spare window: true when it started. Chromium must run, no
    /// untaken spare may exist, and no other Chromium window may be on its
    /// way (a window built beside another one raced it, os-smoke 2026-10-18).
    /// With the spare window up, makes its spare page instead (`preparePage`).
    @discardableResult
    func prepare(runtime: CEFRuntime) -> Bool {
        guard !released, runtime.state == .ready, runtime.acceptsNewBrowsers,
              !runtime.hosts.values.contains(where: \.isCreatingWindow) else { return false }
        if let host { return preparePage(in: host, runtime: runtime) }
        made = true
        let key = spareKey()
        let spare = runtime.host(for: key)
        let blank = CEFTab(id: .random(), profile: profile, host: spare, runtime: runtime)
        spare.placeholder = blank
        spare.freezesPlaceholder = true
        // The cmux pages' window: the next page takes the placeholder's browser (`CEFPaneHost.adoptPlaceholder`).
        spare.adoptablePlaceholder = offTheRecord
        spare.add(blank)
        spare.ensureCreated(blank)
        guard spare.isLive || spare.isCreatingWindow else {
            runtime.hosts[key] = nil
            return false
        }
        host = spare
        return true
    }

    /// The spare, re-keyed to `key`, when `key` is a pane of this spare's
    /// store (`serves`); nil otherwise.
    func take(for key: CEFPaneKey, runtime: CEFRuntime) -> CEFPaneHost? {
        guard let spare = host, serves(key), serves(spare.key),
              !key.pane.rawValue.hasPrefix(Self.panePrefix), !key.pane.rawValue.hasPrefix(CEFPaneHost.popupPrefix),
              !key.pane.rawValue.hasPrefix(CEFPaneHost.agentPrefix),
              spare.placeholder != nil, spare.isLive || spare.isCreatingWindow else { return nil }
        host = nil
        #if DEBUG || CMUX_BENCH_HOOKS
        runtime.benchMarks.point("cef.spare_taken")
        #endif
        runtime.hosts[spare.key] = nil
        spare.rekey(key)
        runtime.hosts[key] = spare
        onNeeded?()
        return spare
    }

    /// Makes the spare page in the live spare window: in the background (the placeholder stays its
    /// active tab), with an empty URL. Needs `cmux_shim_tab_move_to_window` (fork API 3), which takes it
    /// into a pane's window. True when it was made.
    private func preparePage(in spare: CEFPaneHost, runtime: CEFRuntime) -> Bool {
        guard makesSparePages, page == nil, spare.isLive, runtime.forkAPIVersion >= 3, let anchor = spare.placeholder?.browserID,
              let shim = runtime.shim, memoryPressure?.allowsWarming() != false else { return false }
        if let restsUntil {
            guard now() >= restsUntil else { return false }
            self.restsUntil = nil
        }
        createdDuringPage = []
        let add = { shim.tabAdd(anchor, "", -1, 0) }
        let started = now()
        #if DEBUG || CMUX_BENCH_HOOKS
        let browser = runtime.benchMarks.span("cef.spare_page", add)
        #else
        let browser = add()
        #endif
        let ended = now()
        let took = started.duration(to: ended)
        if took > Self.stallBudget {
            restsUntil = ended.advanced(by: Self.stallRest)
            runtime.logger.notice("spare page stalled: tab_add took \(took, privacy: .public); no page made ahead for \(Self.stallRest, privacy: .public)")
        }
        let created = createdDuringPage ?? []
        createdDuringPage = nil
        // A tab Chromium made itself during the call (an extension's) goes the way of every such tab,
        // now that the call returned (out of Chromium's creation stack).
        for other in created where other.browser != browser {
            runtime.orphans.adopt(browser: other.browser, window: other.window, created: other.created)
        }
        guard browser != 0 else { return false }
        // The page can load ahead before a tab owns it. Seed the same pane-ground state
        // before freezing it so its first frame cannot expose Chromium's white default.
        spare.placeholder?.applyPageBackground(to: browser)
        // No one sees it: no frames, timers or tasks until a tab takes it.
        page = (browser, spare, CEFPageFreeze.freeze(browser, runtime: runtime), false, nil)
        return true
    }

    /// Chromium created `browser` inside the spare page's `tab_add`: true when it is held until the
    /// call returns (`preparePage`), false outside that call.
    func holdIfMakingPage(_ browser: Int32, window: Int32, created: CEFCreatedBy) -> Bool {
        guard createdDuringPage != nil else { return false }
        createdDuringPage?.append((browser, window, created))
        return true
    }

    /// The spare page for `tab`, which `host` is about to make a browser for in its live window,
    /// thawed, when one is ready and the tab may take it. Only a tab the person sees (`host` shows it)
    /// and no agent drives: a hidden or agent-driven background tab never uses up the page that makes
    /// the person's next new tab fast (the person's input goes before automation). Also the default
    /// profile's own store, no remote machine's store, not incognito; no history to restore (that needs
    /// a browser with no committed entries, `tab_add` with an empty URL); in a pane (not a popup host or
    /// the spare). The page is the tab's from now on. Every such tab asks for the next page, at the next
    /// idle moment, whether or not one was ready: a page an extension closed is made again only here.
    func takePage(for tab: CEFTab, in host: CEFPaneHost) -> (browser: Int32, host: CEFPaneHost, ahead: String?)? {
        // The switch off (Debug Settings `browserPage.sparePage`): no take, and a page left waiting when it was
        // turned off closes, since nothing will take it.
        guard Self.makesPages else {
            if let page { self.page = nil; host.runtime.shim?.close(page.browser) }
            return nil
        }
        // The tab the page loads ahead for takes it whatever the pane shows by now: its navigation is under way in it.
        guard gives(tab, in: host) || page?.ahead?.tab == ObjectIdentifier(tab) else { return nil }
        let runtime = host.runtime
        defer { if runtime.acceptsNewBrowsers { onNeeded?() } }
        guard let page, let shim = runtime.shim else { return nil }
        self.page = nil
        // An extension can navigate or move the waiting page (`chrome.tabs.update`, `move`): it is no
        // blank page in its own window any more, and closes. So does one that loads ahead for another tab.
        guard !page.loaded, page.ahead.map({ $0.tab == ObjectIdentifier(tab) }) ?? true, Self.isInItsWindow(page.browser, host: page.host, shim: shim) else {
            shim.close(page.browser)
            return nil
        }
        if page.ahead == nil { page.freeze.thaw(page.browser, runtime: runtime) } // `loadAhead` thawed it
        return (page.browser, page.host, page.ahead?.url)
    }

    /// The taken page joined its tab's window and is the tab's browser (`CEFPaneHost.joinSparePage`): one take.
    func pageJoined(runtime: CEFRuntime) {
        pagesTaken += 1
        #if DEBUG || CMUX_BENCH_HOOKS
        runtime.benchMarks.point("cef.spare_page_taken")
        #endif
    }

    /// The waiting page is in the window it was made in: its host's (another tab of that window names it).
    static func isInItsWindow(_ browser: Int32, host: CEFPaneHost, shim: CEFShimLibrary) -> Bool {
        guard let anchor = host.anchorBrowser, anchor != browser else { return false }
        let window = shim.tabWindowID(browser)
        return window != 0 && window == shim.tabWindowID(anchor)
    }

    /// A load event of a browser no tab owns (`CEFRuntime.handle`): when it is the waiting page's, the
    /// page was navigated (it was made with no URL, so it loads nothing of its own).
    func unownedLoadEvent(_ event: CEFShimEvent) {
        guard let browser = event.browserID, page?.browser == browser else { return }
        if case .loadingState = event { return }
        page?.loaded = true
    }

    /// The untaken spare page in `host`'s window closes: that window was taken and its placeholder
    /// closes (`closeSparePlaceholder`), or it has no tab left. A pane window never keeps a page no tab
    /// of it shows (an extension would see it, and Chromium might activate it).
    func closePage(in host: CEFPaneHost) {
        guard let page, page.host === host else { return }
        self.page = nil
        host.runtime.shim?.close(page.browser)
        askForPage(runtime: host.runtime)
    }

    /// Chromium closed `browser` before a tab took it: an extension removed it, or quit closed it. A
    /// close cmux did not start asks for no new page (an extension that closes every blank tab would
    /// make one each idle moment, without end): the next take asks (`takePage`).
    func browserClosed(_ browser: Int32) {
        guard page?.browser == browser else { return }
        page = nil
    }

    /// The spare window waits with no page: the next idle moment makes one. Never while quit stops
    /// Chromium, which closes every browser: that would arm the warmup's idle wait in a quitting app.
    private func askForPage(runtime: CEFRuntime) {
        guard host != nil, runtime.acceptsNewBrowsers else { return }
        onNeeded?()
    }

    /// The tab that took `taken` closed before it joined the window, and only
    /// the placeholder is left: `taken` is the spare again.
    func giveBack(_ taken: CEFPaneHost, runtime: CEFRuntime) {
        guard taken.placeholder != nil, taken.tabs.count == 1 else { return }
        guard host == nil else {
            // Another spare was made since the take: this window has no use left. Closed in a later
            // run-loop callout, never inside the removal that called here.
            MainRunLoopBlock.perform { [weak taken] in
                guard let taken, let blank = taken.placeholder, taken.tabs.count == 1 else { return }
                taken.placeholder = nil
                taken.removed(blank)
                blank.close()
                runtime.hosts[taken.key] = nil
            }
            return
        }
        runtime.hosts[taken.key] = nil
        taken.rekey(spareKey())
        runtime.hosts[taken.key] = taken
        host = taken
        // The pane that showed it is gone: tabs Chromium places must not follow it here.
        if runtime.lastShownHost === taken { runtime.lastShownHost = nil }
        if runtime.lastShownWebHost === taken { runtime.lastShownWebHost = nil }
    }

    /// Follows the app's memory pressure events (`ChromiumWarmup`): a warning or critical level closes the waiting page,
    /// and back at normal the spare window asks for its page again at the next idle moment (`onNeeded`). No page is made
    /// while the events do not allow warming (``MemoryPressureEvents/allowsWarming()`` reads the level again then).
    func follow(_ events: MemoryPressureEvents) {
        memoryPressure = events
        pressureObservation = events.observe { [weak self] level in
            guard let self else { return }
            if level != .normal, let page { self.page = nil; page.host.runtime.shim?.close(page.browser) } else if level == .normal, host != nil, makesSparePages { onNeeded?() }
        }
    }

    /// `debug.cef` `spare_release`: `released` (closed while no web page is live), `pending` (no web page
    /// is live, the quiet period runs) or `held`.
    var releaseState: String { released ? "released" : releaseTimer != nil ? "pending" : "held" }

    /// A web page's browser came or went (`CEFRuntime.register`, `browserClosed`), or the spare window
    /// came up. A live web page cancels a pending release and, after one, asks for the spare again
    /// (`onNeeded`: the next idle moment makes it). With none live while the spare window or page is
    /// held, one deadline (`releaseAfter`) closes both. The cmux pages' spare hears nothing of this.
    func webPagesChanged(runtime: CEFRuntime) {
        guard !offTheRecord else { return }
        if runtime.hasLiveWebPage {
            releaseTimer?.cancel()
            releaseTimer = nil
            guard released, !releasedForHibernation else { return }
            released = false
            if runtime.acceptsNewBrowsers { onNeeded?() }
            return
        }
        guard releaseTimer == nil, !released, host != nil || page != nil, runtime.acceptsNewBrowsers else { return }
        let timer = DemandTimer(owner: "CEFSpareWindow.release", clock: runtime.clock)
        releaseTimer = timer
        timer.schedule(after: releaseAfter) { @MainActor [weak self, weak runtime, weak timer] in
            guard let self, let runtime, let timer, releaseTimer === timer else { return }
            releaseTimer = nil
            release(runtime: runtime)
        }
    }

    /// A CEF web page was hibernated. Its browser is already being closed, so release the untaken spare
    /// window and page now instead of retaining two renderer processes while another web page remains live.
    /// A later CEF registration or an explicit likely signal is allowed to rewarm the spare.
    func webPageHibernated(runtime: CEFRuntime) {
        guard !offTheRecord, runtime.acceptsNewBrowsers, host != nil || page != nil else { return }
        releaseTimer?.cancel()
        releaseTimer = nil
        releasedForHibernation = true
        released = true
        drop(runtime: runtime)
        runtime.logger.notice("web spare window and page released after CEF page hibernation")
    }

    /// The quiet period ended with no web page live: the spare window's placeholder and the spare page
    /// close, and none is made until a web page is live or likely. A spare window still being built
    /// waits: its coming up (`windowCameUp`) starts the quiet period again.
    private func release(runtime: CEFRuntime) {
        guard !runtime.hasLiveWebPage, runtime.acceptsNewBrowsers, host?.isCreatingWindow != true else { return }
        releasedForHibernation = false
        drop(runtime: runtime)
        released = true
        runtime.logger.notice("web spare window and page released: no web page live for \(self.releaseAfter, privacy: .public)")
    }

    /// A web tab is likely soon (the warmup's signal: the "+" engine menu, the palette, the default engine
    /// switched to Chromium): a released spare is asked for again (`onNeeded`). A spare made for it and not
    /// used closes after the next quiet period.
    func webPageLikely(runtime: CEFRuntime) {
        guard released else { return }
        releasedForHibernation = false
        released = false
        if runtime.acceptsNewBrowsers { onNeeded?() }
    }

    /// A new CEF web page registered. This is the real rewarm edge after a hibernation release;
    /// browser-close notifications for the hibernated page use `webPagesChanged` and stay suppressed.
    func webPageRegistered(runtime: CEFRuntime) {
        releasedForHibernation = false
        webPagesChanged(runtime: runtime)
    }

    /// Closes the untaken spare: its placeholder goes, and the window with it.
    func drop(runtime: CEFRuntime) {
        // Nothing is left to release.
        releaseTimer?.cancel()
        releaseTimer = nil
        // Its page too, and no next one is asked for.
        if let page {
            self.page = nil
            page.host.runtime.shim?.close(page.browser)
        }
        guard let spare = host, let blank = spare.placeholder else { return }
        host = nil
        spare.placeholder = nil
        spare.removed(blank)
        blank.close()
        runtime.hosts[spare.key] = nil
    }

    /// A Chromium window came up (`CEFPaneHost.windowCreated`): with no spare ready, ask for one,
    /// so a Chromium a tab started, not the warm start, gets a spare too. The spare window itself
    /// coming up asks for its spare page. The cmux pages' spare hears only of its own store's
    /// windows, and its own window coming up asks again too: it took an idle moment that may have
    /// been the other spare's (`ChromiumWarmup` makes one window per idle moment).
    func windowCameUp(_ live: CEFPaneHost) {
        guard !live.holdsOwnTab else { return }
        guard !offTheRecord else {
            if serves(live.key), host == nil || live === host { onNeeded?() }
            return
        }
        // The spare window came up with no web page live (a launch whose web tabs all sleep, or a reach
        // for a web tab that made none): the quiet period starts.
        if live === host { webPagesChanged(runtime: live.runtime) }
        // Released, a window that comes up asks for no spare: only a live web page or a reach for one does.
        if host == nil || (live === host && page == nil && makesSparePages), !released { onNeeded?() }
    }

    /// Chromium put `browser` into the spare's window before a tab took it.
    func park(_ browser: Int32, disposition: BrowserNewTabDisposition, bounds: CGRect?, url: String? = nil) {
        parked.append((browser, disposition, bounds, url))
    }

    /// The parked tabs, for the host that took the spare.
    func takeParked() -> [(browser: Int32, disposition: BrowserNewTabDisposition, bounds: CGRect?, url: String?)] {
        defer { parked.removeAll() }
        return parked
    }

    private func spareKey() -> CEFPaneKey {
        CEFPaneKey(pane: BrowserPaneID(rawValue: Self.panePrefix + BrowserTabID.random().rawValue), profile: profile,
                   offTheRecord: offTheRecord)
    }
}

extension CEFRuntime {
    func isLiveWebPage(_ tab: CEFTab) -> Bool { !tab.isClosed && tab.host.placeholder !== tab && pageSpareWindow?.serves(tab.host.key) != true }
    var hasLiveWebPage: Bool { liveWebPageBrowsers.contains { tabsByBrowser[$0].map(isLiveWebPage) == true } }
}

extension CEFPaneHost {
    /// True while this host is an untaken spare window (the web tabs' or the cmux pages').
    var isSpare: Bool { runtime.spareWindowHolding(self) != nil }

    /// A spare window's host becomes another host key. The caller keeps the
    /// store (`take` and `giveBack` change only the pane): a key of another
    /// profile, machine store or incognito context is refused.
    func rekey(_ key: CEFPaneKey) {
        guard key.profile == self.key.profile, key.machineKey == self.key.machineKey, key.offTheRecord == self.key.offTheRecord else { return }
        self.key = key
    }

    /// `tab` joined this window: a spare window's about:blank placeholder
    /// closes on the next main-actor turn (never inside Chromium's tab
    /// insertion or OnAfterCreated), and the tabs Chromium parked there are
    /// adopted with `tab` as their opener. A popup host closes its own
    /// placeholder in `movePopupsIn`.
    func closeSparePlaceholder(joined tab: CEFTab) {
        guard !holdsOwnTab, !isSpare, placeholder != nil, placeholder !== tab, tab.browserID != nil else { return }
        Task { @MainActor [weak self, weak tab] in
            guard let self, let tab, let blank = self.placeholder, self.tabs.contains(where: { $0 === tab }) else { return }
            // A spare page no tab took goes first: never the active tab, so Chromium's activation stays.
            self.runtime.spareWindow.closePage(in: self)
            self.placeholder = nil
            // The joined tab is what this host shows: Chromium's activation
            // after the close is this host's own, never a foreign one.
            if let browser = tab.browserID { self.lastActivated = browser }
            self.removed(blank)
            blank.close()
            self.adoptParkedTabs()
        }
    }

    /// Tabs Chromium put into the spare's window before it was taken (`CEFSpareWindow.park`) join this pane.
    func adoptParkedTabs() {
        for parked in runtime.spareWindowServing(key)?.takeParked() ?? []
        where runtime.tabsByBrowser[parked.browser] == nil && !runtime.orphans.ledger.isClosed(parked.browser) {
            adoptChromiumTab(browser: parked.browser, disposition: parked.disposition, bounds: parked.bounds, url: parked.url)
        }
    }
}
