import AppKit

/// The in-tree container hides while it holds a page that is not the presented tab's (``CEFInTreePageView/cover(_:)``).
///
/// A pane presents its tab (``CEFPaneHost/present(_:in:)``) before Chromium shows that tab's page in the container: a
/// new tab's browser is made after the frame of the key that asked for it (`createAfterCommit`), and an existing tab's
/// page comes in at its activation, after its host view moved into the tab's content view. Until then the container held
/// the page shown before, another tab's, and the reveal of the presented tab (`CEFTab.setContentVisible` shows the host
/// view) or the host view's move into a shown content view made that page visible under the presented tab's toolbar
/// until Chromium's activation took it out, 5 ms in the median: Chromium saw a background tab hidden, visible, hidden
/// (its `visibilitychange` events fired, its timers and video were unthrottled; cmux.60 in tree, 258 of 258 tab hides).
extension CEFInTreeHosting {
    /// The pane is about to present the tab of `browser` (nil: a tab with no page yet), before its host view moves: a
    /// page in the container known not to be that tab's is covered, so it never shows there.
    func willPresent(browser shown: Int32?) {
        if let other = pageNotOwned(by: shown) { container?.cover(other) }
    }

    /// The pane presented the tab of `browser` and its host view took its place and its hidden state (a tab presented
    /// while its content is hidden keeps its page hidden): a container that holds that tab's page, or a page not known
    /// to be another tab's, shows again.
    func didPresent(browser shown: Int32?) {
        if pageNotOwned(by: shown) == nil { container?.cover(nil) }
    }

    /// The page in the container when it is known not to be the page of `shown`: any page for a tab with no browser, or
    /// the page of the browser last shown here when that is another browser and `shown`'s page view is not in the
    /// container. Nil while not in tree, and when the owner is not known: a cover never hides a page that may be the
    /// presented tab's own (a blank pane is worse than the flap).
    private func pageNotOwned(by shown: Int32?) -> NSView? {
        guard isInTree, let container, let calls else { return nil }
        guard let shown else { return container.subviews.first }
        guard let last = browser, last != shown, calls.contentView(shown)?.isDescendant(of: container) != true,
              let held = calls.contentView(last) else { return nil }
        return container.subviews.first { held.isDescendant(of: $0) }
    }
}
