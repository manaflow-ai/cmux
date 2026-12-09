import CmuxNextWakeups
import Foundation

/// Tabs Chromium creates itself (target=_blank, window.open,
/// chrome.tabs.create, an options page) and their way into a cmux pane.
/// Owns the browsers that wait for a pane (`ledger`) and the ones that wait
/// for the fork to insert them into a pane window (`unplaced`, fork API 8).
@MainActor
final class CEFOrphanTabs {
    unowned let runtime: CEFRuntime
    /// Browsers Chromium created while their pane's window was still being
    /// created, and browsers that closed before cmux registered them.
    var ledger = CEFAdoptionLedger()
    /// Tabs Chromium created in no window or in a window cmux does not host,
    /// waiting for the fork to insert them into a pane window (fork API 8).
    private(set) var unplaced: [Int32: CEFCreatedBy] = [:]
    /// Elapsed-time reader on `runtime.clock` per unplaced browser, so browsers the fork never inserts
    /// into a pane window are closed after ``unplacedTTL`` instead of leaking an orphan renderer forever.
    private var unplacedAt: [Int32: () -> Duration] = [:]
    private let unplacedReaper: DemandTimer
    /// Maximum time an unplaced Chromium browser may wait for fork insertion before reaping.
    static let unplacedTTL: Duration = .seconds(10)
    /// The display events (load, address, title, favicon, progress) of browsers Chromium created
    /// that no tab owns yet, in order. Chromium starts the new tab's load at once, while its
    /// adoption waits for the fork's insertion and a main-actor turn: dropped, the tab showed no
    /// address and no loading state until its first response (Chrome shows both from the first
    /// frame). The adopting tab replays them (``takeEarlyEvents(_:)``).
    private var earlyEvents: [Int32: [CEFShimEvent]] = [:]
    /// Per browser; past it the oldest go (a load's start, then a new load's, is what counts).
    static let maximumEarlyEvents = 64

    init(runtime: CEFRuntime) {
        self.runtime = runtime
        unplacedReaper = DemandTimer(owner: "CEFOrphanTabs.unplacedReaper", clock: runtime.clock)
    }

    /// A browser Chromium created itself in `window`. When that window is
    /// being created for a pane (extensions open welcome tabs as soon as the
    /// first window exists, before its OnAfterCreated), the tab waits for the
    /// pane. A tab in no window yet (a popup Chromium still places) or in a
    /// window cmux does not host waits for the fork to insert it into a pane
    /// window (fork API 8: `placeUnplaced`); older forks give it a Chromium
    /// window of its own, and the tab moves into the most recently shown
    /// pane (the window guard hides that window).
    func adopt(browser: Int32, window: Int32, created: CEFCreatedBy = .none) {
        // A popup window's tab may already belong to its popup host (fork API 11).
        guard !ledger.isClosed(browser), runtime.tabsByBrowser[browser] == nil else { return }
        guard let disposition = linkDisposition(browser: browser, created: created) else { return }
        earlyEvents[browser] = []
        if let host = runtime.hosts.values.first(where: { $0.owns(window: window) }) {
            let placement = runtime.takePlacement(window: window, fallback: disposition, created: created)
            host.adoptChromiumTab(browser: browser, disposition: placement.disposition, bounds: placement.bounds, url: created.url)
            return
        }
        if runtime.hosts.values.contains(where: \.isCreatingWindow) {
            ledger.enqueue(Orphan(browser: browser, window: window, url: created.url))
            return
        }
        if runtime.forkAPIVersion >= 8 {
            trackUnplaced(browser, created: created)
            return
        }
        // The opener's pane (a popup, a link); else the last shown pane.
        moveIntoShownPane(browser: browser, disposition: disposition, preferred: runtime.tabsByBrowser[created.opener]?.host, url: created.url)
    }

    /// The fork inserted `browser` into `window` (fork API 8): a tab that
    /// waited for a pane window is adopted there.
    func placeUnplaced(browser: Int32, window: Int32) {
        guard let created = unplaced[browser], runtime.tabsByBrowser[browser] == nil,
              let host = runtime.hosts.values.first(where: { $0.owns(window: window) }) else { return }
        dropUnplaced(browser, keepEarlyEvents: true)
        guard let disposition = linkDisposition(browser: browser, created: created) else { return }
        let placement = runtime.takePlacement(window: window, fallback: disposition, created: created)
        // The event arrives inside Chromium's tab strip notification, which
        // forbids tab strip changes (the host may select the new tab): adopt
        // on the next main-actor turn.
        Task { @MainActor [weak self, weak host] in
            guard let self, let host, self.runtime.tabsByBrowser[browser] == nil, !self.ledger.isClosed(browser) else { return }
            host.adoptChromiumTab(browser: browser, disposition: placement.disposition, bounds: placement.bounds, url: created.url)
        }
    }

    /// A tab waiting for the fork's insertion (`unplaced`) that took no popup at its creation (no URL yet: a
    /// Command-click's or middle click's tab, or a window.open it ran): the shim matched it by its URL as the fork
    /// inserts it. It opens as the click asked (`placeUnplaced`), not as an unknown tab, which opens selected.
    func linkOpened(browser: Int32, created: CEFCreatedBy) {
        guard let waiting = unplaced[browser], waiting.disposition == .unknown else { return }
        unplaced[browser] = created
    }

    /// How a tab Chromium created for a page opens (`CEFLinkClicks`); nil
    /// when a modified click was mapped to the current tab or a download:
    /// the new browser closes and its opener loads or downloads the link.
    private func linkDisposition(browser: Int32, created: CEFCreatedBy) -> BrowserNewTabDisposition? {
        // The shim matched the popup's target URL, disposition and gesture
        // as one record (OnBeforePopup), so a URL never pairs with another
        // popup's disposition.
        let url = created.url
        let links = runtime.windowRequests.linkClicks.context()
        switch links.placement(for: created.disposition, source: created.opener, userGesture: created.userGesture) {
        case .tab(let disposition):
            return disposition
        case .opener:
            guard let url, let link = URL(string: url), let opener = runtime.tabsByBrowser[created.opener] else { return .foregroundTab }
            // Never inside Chromium's tab insertion (OnAfterCreated, the tab
            // strip notification): close and load on the next turn.
            Task { @MainActor [weak runtime = self.runtime, weak opener] in
                runtime?.shim?.close(browser)
                opener?.load(link)
            }
            return nil
        case .download:
            guard let url, runtime.tabsByBrowser[created.opener] != nil else { return .foregroundTab }
            // As for `.opener`: never inside Chromium's tab insertion.
            Task { @MainActor [weak runtime = self.runtime] in
                runtime?.shim?.close(browser)
                _ = runtime?.downloads.download(url, browser: created.opener)
            }
            return nil
        case .chromium:
            return .foregroundTab
        }
    }

    /// A pane's window now exists: adopt the tabs that were created in it
    /// before its first browser reported.
    func windowBecameLive(_ host: CEFPaneHost) {
        let waiting = ledger.takeWaiting()
        for orphan in waiting {
            if host.owns(window: orphan.window) {
                let placement = runtime.takePlacement(window: orphan.window, fallback: .foregroundTab)
                host.adoptChromiumTab(browser: orphan.browser, disposition: placement.disposition, bounds: placement.bounds, url: orphan.url)
            } else if runtime.hosts.values.contains(where: \.isCreatingWindow) {
                ledger.enqueue(orphan)
            } else if runtime.forkAPIVersion >= 8 {
                var created = CEFCreatedBy.none
                created.url = orphan.url
                trackUnplaced(orphan.browser, created: created)
            } else {
                moveIntoShownPane(browser: orphan.browser, disposition: .foregroundTab, url: orphan.url)
            }
        }
    }

    /// `browser` closed before cmux registered a tab for it: it must never
    /// be adopted.
    func closedUnregistered(_ browser: Int32) {
        ledger.closedUnregistered(browser)
        dropUnplaced(browser)
    }

    /// Removes `browser` from `unplaced`, clears its reaper deadline (and `earlyEvents` unless the
    /// caller is about to hand them to an adopting tab), and reschedules `unplacedReaper`.
    func dropUnplaced(_ browser: Int32, keepEarlyEvents: Bool = false) {
        unplaced[browser] = nil
        unplacedAt[browser] = nil
        if !keepEarlyEvents { earlyEvents[browser] = nil }
        rescheduleUnplacedReaper()
    }

    /// Stops any pending orphan reaper deadline (called during CEF shutdown and test teardown).
    func cancelReaper() {
        unplacedReaper.cancel()
    }

    private func trackUnplaced(_ browser: Int32, created: CEFCreatedBy) {
        unplaced[browser] = created
        unplacedAt[browser] = clockMark()
        rescheduleUnplacedReaper()
    }

    private func clockMark() -> () -> Duration {
        func capture<C: Clock>(_ clock: C) -> () -> Duration where C.Duration == Duration {
            let start = clock.now
            return { start.duration(to: clock.now) }
        }
        return capture(runtime.clock)
    }

    private func rescheduleUnplacedReaper() {
        guard runtime.acceptsNewBrowsers, !unplacedAt.isEmpty else {
            unplacedReaper.cancel()
            return
        }
        let maxElapsed = unplacedAt.values.map { $0() }.max() ?? .zero
        let wait = maxElapsed < Self.unplacedTTL ? Self.unplacedTTL - maxElapsed : .zero
        unplacedReaper.schedule(after: wait) { @MainActor [weak self] in self?.reapExpiredUnplaced() }
    }

    func reapExpiredUnplaced() {
        guard runtime.acceptsNewBrowsers else {
            unplacedReaper.cancel()
            return
        }
        var expired: [Int32] = []
        for (browser, elapsed) in unplacedAt where elapsed() >= Self.unplacedTTL {
            expired.append(browser)
        }
        for browser in expired {
            unplaced[browser] = nil
            unplacedAt[browser] = nil
            earlyEvents[browser] = nil
            if runtime.tabsByBrowser[browser] == nil, !ledger.isClosed(browser) {
                runtime.logger.notice("reaping unplaced orphan CEF browser \(browser, privacy: .public) after \(Self.unplacedTTL, privacy: .public)")
                runtime.shim?.close(browser)
            }
        }
        rescheduleUnplacedReaper()
    }

    /// Keeps `event` of `browser` for its tab when that browser waits for adoption; false
    /// for any other browser (the spare page, a browser no one will adopt).
    func keepEarly(_ event: CEFShimEvent, browser: Int32) -> Bool {
        guard event.isDisplayEvent, var events = earlyEvents[browser] else { return false }
        if events.count == Self.maximumEarlyEvents { events.removeFirst() }
        events.append(event)
        earlyEvents[browser] = events
        return true
    }

    /// The spare page `browser` loads a tab's address before that tab takes it (`CEFSpareWindow.loadAhead`): its
    /// display events are kept for the tab from now on, as an adopted tab's are.
    func keepEarlyEvents(of browser: Int32) { earlyEvents[browser] = [] }

    /// The events `browser` had before its tab took it, in order; it keeps none after.
    func takeEarlyEvents(_ browser: Int32) -> [CEFShimEvent] {
        earlyEvents.removeValue(forKey: browser) ?? []
    }

    /// Runs on the next main-actor turn: this is reached from
    /// OnAfterCreated, inside Chromium's tab insertion, where moving the tab
    /// to another tab strip would re-enter it.
    private func moveIntoShownPane(browser: Int32, disposition: BrowserNewTabDisposition, preferred: CEFPaneHost? = nil, url: String? = nil) {
        Task { @MainActor [weak self, weak preferred] in
            self?.moveIntoShownPaneNow(browser: browser, disposition: disposition, preferred: preferred, url: url)
        }
    }

    private func moveIntoShownPaneNow(browser: Int32, disposition: BrowserNewTabDisposition, preferred: CEFPaneHost?, url: String?) {
        // Chromium may have closed it meanwhile (a tab an extension opened
        // and removed at once): adopting it would leave a ghost tab.
        guard runtime.tabsByBrowser[browser] == nil, !ledger.isClosed(browser) else { return }
        let hosts = runtime.hosts
        guard let shim = runtime.shim, runtime.forkAPIVersion >= 3,
              let host = preferred.flatMap({ $0.isLive ? $0 : nil }) ?? runtime.lastShownHost ?? hosts.values.first(where: { $0.isLive }),
              let anchor = host.anchorBrowser,
              shim.tabMoveToWindow(browser, anchor, -1) == 1 else {
            runtime.logger.error("CEF browser \(browser) in a window cmux does not host; closing it")
            runtime.shim?.close(browser)
            return
        }
        host.adoptChromiumTab(browser: browser, disposition: disposition, url: url)
    }
}
