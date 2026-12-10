import AppKit

/// The waits of one pane host's web tabs for their document to own its page area, each counted in display refreshes.
///
/// A web tab made for an address has no page until a pane shows it: Chromium makes its browser after that frame
/// (`CEFPaneHost.createAfterCommit`), the address loads, and until the committed document painted content the tab's
/// page area is see-through over its pane's ground (`CEFTab+LoadingBackground`). A pane that showed something else,
/// a New Tab page whose Return made the tab, showed its bare ground for that long. The pane keeps what it showed
/// instead (``BrowserMovedPageWaiting``, the pane's paint hold): it asks before the tab's view goes in
/// (``isAwaited(for:)``), and the hold then waits here (``whenOwned(_:_:)``).
///
/// A document owns its page area once it painted content, or its load ended, and its own background was read
/// (`CEFTab.documentDidSettle`): from then on the area shows the page's base and its frames, never the pane's
/// ground. That moment is ahead of the page's pixels: Chromium is given the base in the turn the document settles,
/// its compositor still draws and presents the frame, and the window server shows it after that. So a wait ends at
/// the last of ``ownedRefreshes`` refreshes in a row that read the document as the owner. It also ends when no
/// document is coming any more (the load failed or stopped, the tab closed or went to a blank address), and at
/// ``refreshBound``.
///
/// Only a pane asks: ``isAwaited(for:)`` is false for a tab its host shows, which is every web tab in a workspace on
/// screen, so a workspace's first frame never waits for a page's load.
///
/// One per host, beside the host's other waits on a page's frames (``CEFCommitLayoutWait/pageAreas``): a wait ticks
/// on that seam's display frames, so a test gives its own.
final class CEFPageAreaFrames {
    /// The display refreshes a wait reads at most: the pane's paint hold ends by itself after as many
    /// (``CEFMovedPageFrames/refreshBound``).
    static let refreshBound = CEFMovedPageFrames.refreshBound
    /// How many refreshes in a row read the document as the owner of its page area before a wait ends: the first
    /// reads it ahead of the page's pixels, which take some refreshes more to reach the glass.
    static let ownedRefreshes = 4

    /// One tab's wait for its document to own its page area.
    final class Wait {
        /// The display refreshes read for it.
        fileprivate(set) var refreshesRead = 0
        /// The document owns its page area, or the wait ended without it.
        fileprivate(set) var isDone = false
        fileprivate var owned = 0
        fileprivate weak var tab: CEFTab?
        fileprivate var stop: (@MainActor () -> Void)?
        private var waiting: [() -> Void] = []

        fileprivate init(_ tab: CEFTab) { self.tab = tab }

        fileprivate func whenDone(_ body: @escaping () -> Void) {
            guard !isDone else { return body() }
            waiting.append(body)
        }

        fileprivate func finish() {
            stop = nil
            guard !isDone else { return }
            isDone = true
            let bodies = waiting
            waiting = []
            for body in bodies { body() }
        }
    }

    private var waits: [ObjectIdentifier: Wait] = [:]

    /// `tab`'s wait while one runs in this host; nil when nothing waits.
    func pending(for tab: CEFTab) -> Wait? { waits[ObjectIdentifier(tab)] }

    /// Whether `tab`'s committed document owns the tab's page area (`CEFTab.documentDidSettle`).
    static func owns(_ tab: CEFTab) -> Bool { tab.pastFirstRealPage && tab.documentSettled }

    /// Whether a document is on its way to `tab`'s page area and does not own it yet: the tab has a web address and
    /// no failed load, and it loads, or has no browser yet (a pane's show makes it), or reads the background of a
    /// document whose load ended.
    static func comes(_ tab: CEFTab) -> Bool {
        guard !tab.isClosed, !owns(tab), tab.state.loadError == nil, PageBackground.isRealPage(tab.state.url) else { return false }
        return tab.state.isLoading || tab.browserID == nil || tab.pageBackdropReading == tab.pageBackdropDocument
    }

    /// Whether a pane that shows `tab` now would show a page area with nothing of the page's in it: no pane shows
    /// the tab (its host's visible tab is another, or none) and its document is on its way (``comes(_:)``). False
    /// for a page that is no Chromium page.
    static func isAwaited(for tab: any BrowserTab) -> Bool {
        guard let tab = tab as? CEFTab, tab.host.visibleTab !== tab else { return false }
        return comes(tab)
    }

    /// Runs `body` once `tab`'s document owns its page area or its wait ended; now when no document is on its way,
    /// or the page is no Chromium page.
    static func whenOwned(_ tab: any BrowserTab, _ body: @escaping () -> Void) {
        guard let tab = tab as? CEFTab, comes(tab) else { return body() }
        tab.host.commitLayoutWait.pageAreas.running(for: tab).whenDone(body)
    }

    /// `tab`'s wait in this host: the one that runs, or a new one on the host's display frames.
    private func running(for tab: CEFTab) -> Wait {
        if let wait = pending(for: tab) { return wait }
        let wait = Wait(tab)
        waits[ObjectIdentifier(tab)] = wait
        wait.stop = tab.host.commitLayoutWait.frames(tab.container) { [weak self, wait] last in
            guard let self else {
                wait.finish()
                return false
            }
            return self.refresh(wait, last: last)
        }
        return wait
    }

    /// One display refresh of `wait` (`last`: none comes any more). False ends its refreshes. A tab that left this
    /// host (another pane took it) is not read: its page shows where it went.
    private func refresh(_ wait: Wait, last: Bool) -> Bool {
        guard !wait.isDone else { return false }
        if !last, let tab = wait.tab, tab.host.commitLayoutWait.pageAreas === self {
            wait.refreshesRead += 1
            wait.owned = Self.owns(tab) ? wait.owned + 1 : 0
            let goesOn = wait.owned > 0 ? wait.owned < Self.ownedRefreshes : Self.comes(tab)
            if goesOn, wait.refreshesRead < Self.refreshBound { return true }
        }
        if let tab = wait.tab, waits[ObjectIdentifier(tab)] === wait { waits[ObjectIdentifier(tab)] = nil }
        waits = waits.filter { $0.value.tab != nil }
        wait.finish()
        return false
    }
}
