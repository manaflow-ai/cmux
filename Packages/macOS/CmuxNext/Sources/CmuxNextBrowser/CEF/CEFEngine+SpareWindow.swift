public import CmuxNextCompat
import Foundation

/// The spare Chromium window and the page made ahead in it (`CEFSpareWindow`), for the warmup that
/// makes them at idle moments (`ChromiumWarmup`) and for `debug.cef`.
extension CEFEngine {
    /// Builds the spare Chromium window once Chromium runs and no Chromium window is being built, so a
    /// pane's first tab skips building one; with it up, makes the spare page in it instead (Debug Settings
    /// `browserPage.sparePage`, off by default), so a new tab skips `tab_add`. Call at an idle moment:
    /// either holds the main thread. True when it started.
    @discardableResult
    public func prepareSpareWindow() -> Bool {
        adoptStores()
        return CEFRuntime.shared.spareWindow.prepare(runtime: .shared)
    }

    /// The one off-the-record profile every cmux page shares (the App's page host): a page keeps nothing
    /// on disk, and no profile of the person's touches it. It is created when the first cmux page asks,
    /// or by launch warmup when Chromium is the default engine. From then on its store keeps a spare
    /// Chromium window of its own (`CEFSpareWindow`), so each page joins a window made at an idle moment
    /// (`preparePageSpareWindow`) instead of building one.
    public func cmuxPageProfile() -> BrowserProfileID {
        let runtime = CEFRuntime.shared
        if let pages = runtime.pageSpareWindow { return pages.profile }
        let profile = stores.offTheRecord.begin()
        runtime.usePageSpareWindow(profile: profile)
        return profile
    }

    /// True when the cmux pages' store has no spare window and one may be made now (Chromium runs).
    public var wantsPageSpareWindow: Bool {
        let runtime = CEFRuntime.shared
        guard let pages = runtime.pageSpareWindow else { return false }
        return pages.host == nil && runtime.state == .ready && runtime.acceptsNewBrowsers
    }

    /// Builds the cmux pages' spare window (`wantsPageSpareWindow`), unless another Chromium window is
    /// being built. The first call also creates the pages' off-the-record profile, so launch warmup can
    /// prepare the first page before a restored chat asks for it. Call at an idle moment: it holds the
    /// main thread. True when it started.
    @discardableResult
    public func preparePageSpareWindow() -> Bool {
        adoptStores()
        let runtime = CEFRuntime.shared
        guard runtime.state == .ready, runtime.acceptsNewBrowsers else { return false }
        if runtime.pageSpareWindow == nil { _ = cmuxPageProfile() }
        return runtime.pageSpareWindow?.prepare(runtime: runtime) ?? false
    }

    /// Closes the untaken spare Chromium window and its waiting page, if up (`debug.cef drop_spare`: what
    /// the spare costs). The next take-free idle moment does not make another; a warm start or a take does.
    public func dropSpareWindow() {
        CEFRuntime.shared.spareWindow.drop(runtime: .shared)
    }

    /// Releases the web spare window and page when a CEF tab is hibernated, even if another web page remains live.
    /// A later CEF page registration or `webPageLikely()` signal rewarms it when useful.
    public func releaseSpareForHibernation() {
        CEFRuntime.shared.spareWindow.webPageHibernated(runtime: .shared)
    }

    /// Runs when no spare Chromium window or page is ready (a pane or a new tab took it, or a tab's own
    /// window came up first), so the caller can make one at an idle moment (`prepareSpareWindow`). Nil: none.
    public var onSpareWindowNeeded: (@MainActor () -> Void)? {
        get { CEFRuntime.shared.spareWindow.onNeeded }
        set { CEFRuntime.shared.spareWindow.onNeeded = newValue }
    }

    /// A page the person waits for is still on its way to its first document (`CEFArrivingPages`): the next spare
    /// window or page waits, so neither lands in that page's load.
    public var pagesArriving: Bool { !CEFRuntime.shared.arriving.isEmpty }

    /// Runs when the last page the person waited for arrived, closed or ran out of time (`pagesArriving` false).
    public var onPagesArrived: (@MainActor () -> Void)? {
        get { CEFRuntime.shared.arriving.onSettled }
        set { CEFRuntime.shared.arriving.onSettled = newValue }
    }

    /// Memory pressure from `events` holds the spare page (`CEFSpareWindow.follow`: closed, and none made until normal).
    public func followMemoryPressure(_ events: MemoryPressureEvents) {
        CEFRuntime.shared.spareWindow.follow(events)
    }

    /// A web tab is likely soon (`ChromiumWarmup.webTabLikely`): a web spare window and page released while no
    /// web page was live (`CEFSpareWindow.webPagesChanged`) are asked for again at the next idle moment.
    public func webPageLikely() {
        CEFRuntime.shared.spareWindow.webPageLikely(runtime: .shared)
    }

    /// `none`, `creating`, `live`, `taken` or `closed` (`debug.cef`).
    public var spareWindowState: String { CEFRuntime.shared.spareWindow.state.rawValue }

    /// `waiting` or `none`: the spare page made ahead (`debug.cef` `spare_page`, `debug.hibernation` `cef_spare_page`).
    public var sparePageState: String { CEFRuntime.shared.spareWindow.pageState }

    /// The spare windows' `debug.cef` fields, as Foundation values:
    /// - `spare_window`: the web spare window's state (``spareWindowState``);
    /// - `spare_page`: ``sparePageState``; `spare_pages_taken`: spare pages a new tab
    ///   took in this process;
    /// - `spare_release`: `held`, `pending` (no web page is live; the quiet period runs) or `released` (the web spare
    ///   window and page closed while no web page is live);
    /// - `page_spare_window`: the cmux pages' spare window, `none` before the first cmux page; and
    ///   `page_placeholders_adopted`: cmux pages that took its placeholder browser (`CEFPaneHost.adoptPlaceholder`);
    /// - `thaw_visibility` `{reads, views}`: DevTools thaws whose page read its visibility again, and the page views
    ///   that read it (`CEFRuntime.thawDevToolsFreeze`).
    public var spareFields: [String: Any] {
        let runtime = CEFRuntime.shared
        let spare = runtime.spareWindow, reads = runtime.thawVisibilityReads
        return ["spare_window": spare.state.rawValue, "spare_page": sparePageState, "spare_pages_taken": spare.pagesTaken,
                "spare_release": spare.releaseState, "page_spare_window": runtime.pageSpareWindow?.state.rawValue ?? "none",
                "page_placeholders_adopted": runtime.pageSpareWindow?.placeholdersAdopted ?? 0,
                "thaw_visibility": ["reads": reads.reads, "views": reads.views]]
    }
}
