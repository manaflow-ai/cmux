import AppKit

// Chrome's zoom bubble under the omnibox (ZoomBubbleView), in place of cmux's 1 s zoom toast in a browser pane.
extension BrowserChromeView {
    /// The zoom bubble while it shows.
    var shownZoomBubble: ZoomBubbleView? { pageBars.zoomBubbleIfMade.flatMap { $0.isHidden ? nil : $0 } }

    /// Shows the zoom bubble after a zoom key or menu item: it closes 1.5 s later (Chrome's
    /// `kBubbleCloseDelayDefault`). False when the omnibox is not on screen (a hidden toolbar) or the page is too
    /// narrow for the bubble: the caller then shows the level another way.
    @discardableResult
    public func showZoomBubble() -> Bool {
        showZoomBubble(reason: .automatic)
    }

    @discardableResult
    func showZoomBubble(reason: ZoomBubbleView.Reason) -> Bool {
        let omnibox = addressBar.pill
        guard omnibox.window != nil, !omnibox.isHiddenOrHasHiddenAncestor, omnibox.bounds.width > 0, zoomBubbleFits else { return false }
        let bubble = pageBars.zoomBubble
        bubble.onZoom = { [weak self] command in self?.perform(command) }
        bubble.onClose = { [weak self] in self?.hideZoomBubble() }
        bubble.show(following: tab, reason: reason)
        if bubble.isHidden {
            bubble.alphaValue = 1
            bubble.isHidden = false
            needsLayout = true
        }
        return true
    }

    /// Whether the room the bubble gets (from the page's leading inset to the omnibox's end, `BrowserPageBars`) holds its
    /// level, - and +.
    var zoomBubbleFits: Bool {
        let omniboxEnd = addressBar.pill.convert(addressBar.pill.bounds, to: contentContainer).maxX + FindBarView.Chrome.trailingOutset
        return min(omniboxEnd, contentContainer.bounds.width) - FindBarView.Chrome.fieldLeading >= ZoomBubbleView.Chrome.minimumWidth
    }

    /// Hides the zoom bubble (its timer, a click elsewhere, another tab).
    public func hideZoomBubble() {
        guard let bubble = pageBars.zoomBubbleIfMade, !bubble.isHidden else { return }
        bubble.stop()
        bubble.isHidden = true
        needsLayout = true
    }
}
