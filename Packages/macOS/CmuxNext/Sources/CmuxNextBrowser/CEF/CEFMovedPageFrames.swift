import AppKit
import CmuxNextRemoteLayer

/// The waits of the pages the app moved into one pane host's Chromium window, each for its first frame there.
///
/// A pane's web tabs share one Chromium window, so a tab another pane shows changes window (`CEFPaneHost.regroup`,
/// `cmux_tab_move_to_window`). Chromium ends the page's compositor at that move and makes it again in the window it
/// joins, and until that one's first frame the page's area is empty: a web tab dropped into a pane that showed a
/// terminal left that pane empty for some refreshes. Chromium shows a compositor's output through a remote layer
/// (`CALayerHost`) under the page's own view, and the layer carries the compositor's context id. So the page has
/// drawn in its new window at the first id there that it did not have before the move; the id it had can be listed
/// again first, or none.
///
/// The pane keeps what it showed until then (``BrowserMovedPageWaiting``, the pane's paint hold). Only the app's own
/// move starts a wait: a page that stays in its window keeps its compositor and its id, and nothing waits for it. A
/// page that is not in the cmux view tree has no such view to read, and no wait starts for it either.
///
/// One per host, with the host's other waits on a page's frames (``CEFCommitLayoutWait/movedPages``): a wait ticks
/// on that seam's display frames, so a test gives its own.
final class CEFMovedPageFrames {
    /// The display refreshes a wait reads at most. The pane's paint hold ends by itself after half a second, which is
    /// 30 refreshes of a display that draws 60 a second: a longer count could keep the old tab no longer, and a
    /// shorter one would show the empty page in the slow case the wait is for.
    static let refreshBound = 30

    /// One page's wait for its first frame in the window it joined.
    final class Wait {
        /// The display refreshes read for it.
        fileprivate(set) var refreshesRead = 0
        /// The page drew in the window it joined, or the wait ended without it.
        fileprivate(set) var isDone = false
        fileprivate weak var tab: CEFTab?
        fileprivate let before: Set<UInt32>
        fileprivate var stop: (@MainActor () -> Void)?
        private var waiting: [() -> Void] = []

        fileprivate init(_ tab: CEFTab, before: Set<UInt32>) {
            self.tab = tab
            self.before = before
        }

        /// Runs `body` once the wait is done; now when it is.
        func whenDrawn(_ body: @escaping () -> Void) {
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

    /// The remote-layer ids under a page's own view now; nil while it has no view in the tree. A test gives its own.
    var ids: (CEFTab) -> Set<UInt32>? = { CEFMovedPageFrames.remoteIDs(of: $0) }
    private var waits: [ObjectIdentifier: Wait] = [:]

    /// `tab`'s wait while its page has not drawn in this host's window; nil when nothing waits.
    func pending(for tab: CEFTab) -> Wait? { waits[ObjectIdentifier(tab)] }

    /// The wait of the page `tab` shows, in the host that has it now; nil when nothing waits or it is no Chromium page.
    static func pending(of tab: any BrowserTab) -> Wait? {
        (tab as? CEFTab).flatMap { $0.host.commitLayoutWait.movedPages.pending(for: $0) }
    }

    /// Runs `regroup`, the step of `tab`'s show in `pane` that may move its page into that pane's Chromium window,
    /// and starts the wait when it did: the tab has a browser and changed host (the move was made, or the page waits
    /// in the window it has for one being made). A tab that is in its pane's host already, as at every tab switch
    /// inside a pane, passes straight through.
    static func watch(_ tab: CEFTab, shownIn pane: BrowserPaneID, _ regroup: () -> Void) {
        guard tab.browserID != nil, tab.host.key.pane != pane else { return regroup() }
        let from = tab.host, before = from.commitLayoutWait.movedPages.ids(tab)
        regroup()
        if tab.host !== from, let before { tab.host.commitLayoutWait.movedPages.begin(tab, after: before) }
    }

    /// The app moved `tab`'s page into this host's window. `before`: the ids it had until then.
    private func begin(_ tab: CEFTab, after before: Set<UInt32>) {
        if let earlier = pending(for: tab) { end(earlier, stopping: true) }
        let wait = Wait(tab, before: before)
        waits[ObjectIdentifier(tab)] = wait
        wait.stop = tab.host.commitLayoutWait.frames(tab.container) { [weak self, wait] last in
            guard let self else {
                wait.finish()
                return false
            }
            return self.refresh(wait, last: last)
        }
    }

    /// One display refresh of `wait` (`last`: none comes any more). False ends its refreshes. A page that left this
    /// host (the fork could not move it in and it went back, or another pane took it) is not read: where it went
    /// back to, its frame is where it was.
    private func refresh(_ wait: Wait, last: Bool) -> Bool {
        guard !wait.isDone else { return false }
        if !last, let tab = wait.tab, tab.host.commitLayoutWait.movedPages === self {
            wait.refreshesRead += 1
            let drew = ids(tab).map { !$0.isSubset(of: wait.before) } ?? false
            if !drew, wait.refreshesRead < Self.refreshBound { return true }
        }
        end(wait, stopping: false)
        return false
    }

    private func end(_ wait: Wait, stopping: Bool) {
        if stopping { wait.stop?() }
        if let tab = wait.tab, waits[ObjectIdentifier(tab)] === wait { waits[ObjectIdentifier(tab)] = nil }
        waits = waits.filter { $0.value.tab != nil }
        wait.finish()
    }

    /// The context ids of the remote layers under `tab`'s own view, its main-frame view in the cmux view tree; nil
    /// while the page has no such view (not made yet, or not hosted in the tree). Chromium links the layers under
    /// that view's layer itself (its flipped layer, then the `CALayerHost`). 0 ids are left out.
    static func remoteIDs(of tab: CEFTab) -> Set<UInt32>? {
        guard let browser = tab.browserID, let view = tab.host.hostView.inTree.calls?.contentView(browser) else { return nil }
        var ids: Set<UInt32> = []
        func visit(_ layer: CALayer, depth: Int) {
            if let host = layer as? CALayerHost, host.contextId != 0 { ids.insert(host.contextId) }
            guard depth < 4 else { return }
            for sublayer in layer.sublayers ?? [] { visit(sublayer, depth: depth + 1) }
        }
        if let layer = view.layer { visit(layer, depth: 0) }
        return ids
    }
}
