#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import Foundation

/// A browser page mounted beside the active one (the tab strip's live neighbours) waits for
/// its web view. Making a `WKWebView` (its process pool and data store the first time, then
/// the page's load and policy calls) ran on the main thread inside the first frame of every
/// workspace open whose active tab sat next to a browser tab: 60 to 130 ms of a 0.8 s open
/// in the 2026-12-04 hang tour (a fleet host, 500-agent flood). Its card stands in (the page as
/// last seen, `isContentReady`) until the web view comes: once the screen has been still for
/// `neighbourWebViewDelay`, at once when a touch or swipe heads to the tab (`warmAhead`), or
/// when it becomes the active tab (its page makes it, as before).
///
/// Only this iPhone's own pages wait (`localBrowser`); a page streamed from the Mac has no
/// web view, and a page shown on the iPhone (`NativeBrowserTabs`) keeps its model's own life.
extension WorkspaceTabsSource {
    /// How long a mounted neighbour waits before it builds its web view: past the open's
    /// zoom (0.35 s) and its first settle, so the build lands on an idle main thread.
    static let neighbourWebViewDelay: Duration = .milliseconds(1200)
    /// The least time between two neighbours' web views, so two browser tabs beside the
    /// active one never build in the same frame.
    static let neighbourWebViewSpacing: Duration = .milliseconds(250)

    /// Whether `tab`'s page waits for its web view: a browser tab other than the active one
    /// whose page would be this iPhone's own and has no web view yet.
    func defersWebView(_ tab: WorkspaceTab) -> Bool {
        // Tracked: a neighbour's warm-up redraws its page and the card over it.
        _ = neighbourWebViewsBuilt
        guard tab.kind == .browser, tab.id != activeTabID, existingBrowser(tab.id) == nil else { return false }
        if tab.isProvisional { return true }
        let macID = store.workspace(id: workspaceID)?.macID
        if native.isNative(tab: tab.id, macID: macID) { return false }
        return streamedBrowser(tab) == nil
    }

    /// The tab's page when the Mac streams it, for chrome that only reads it (the bottom row's
    /// Keyboard toggle); nil for this iPhone's own page, and it never builds one. Each live page
    /// beside the active one has its own bottom row (TabsKit's `livePageTabs`), so a row that asked
    /// `browser(_:)` made its neighbour's web view in the open's first frame after all.
    func streamedPage(_ tab: WorkspaceTab) -> StreamedBrowserModel? {
        guard tab.kind == .browser, !tab.isProvisional, nativeBrowser(tab) == nil else { return nil }
        return streamedBrowser(tab)
    }

    /// A waiting neighbour's page appeared: its web view comes once the screen has been still.
    func buildNeighbourWebViewWhenIdle(_ id: String) async {
        try? await Task.sleep(for: Self.neighbourWebViewDelay)
        while !Task.isCancelled, let last = lastNeighbourWebView, ContinuousClock.now - last < Self.neighbourWebViewSpacing {
            try? await Task.sleep(for: Self.neighbourWebViewSpacing - (ContinuousClock.now - last))
        }
        guard !Task.isCancelled else { return }
        buildNeighbourWebView(id)
    }

    /// Builds a waiting neighbour's web view now (a touch or swipe heads to it, or the screen
    /// went still). Not from a view's body: it changes what the page and its card show.
    func buildNeighbourWebView(_ id: String) {
        guard let tab = workspaceTab(id), defersWebView(tab) else { return }
        _ = localBrowser(tab)
        lastNeighbourWebView = .now
        neighbourWebViewsBuilt += 1
    }
}
#endif
