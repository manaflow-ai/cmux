public import AppKit

// The bookmark star (plans/cmux-next/bookmarks.md section 3): shown at the
// trailing end of the omnibar while the page can be bookmarked and the user
// is not typing in the field (it hides while you type, as in Chrome).
extension AddressBarView {
    /// Sets the star for the page on screen. The host recomputes it when the
    /// URL or the bookmarks change.
    public func setBookmarkStar(_ state: BookmarkStarState) {
        starButton.state = state
        updateStarVisibility()
    }

    public var bookmarkStarState: BookmarkStarState { starButton.state }

    /// The star was pressed; the argument is the anchor for the edit bubble.
    public var onBookmarkStar: ((NSView) -> Void)? {
        get { starButton.onPress }
        set { starButton.onPress = newValue }
    }

    /// The star view, to anchor the edit bubble from a keyboard or palette
    /// command (nil while hidden).
    public var bookmarkStarAnchor: NSView? { starButton.isHidden || badges.isHidden ? nil : starButton }

    /// The star hides while the user types, not on focus (Chromium
    /// `LocationBarView::IsEditingOrEmpty`): a focusing click keeps the
    /// field's width, so the press relays nothing and the caret lands where
    /// the pointer is.
    func updateStarVisibility() {
        let hidden = starButton.state == .hidden || state.phase == .editing
        // Annotate Page sits left of the star: on any web page, and hidden while you type, as the star.
        let annotateHidden = !annotatePageAvailable || state.phase == .editing
        // The egress switch sits left of Annotate Page: in a Cloud browser tab, hidden while you type.
        let egressHidden = egressButton.shown == nil || state.phase == .editing
        // The zoom pill sits left of Annotate Page / Star whenever the page zoom is not 100%, hidden while you type.
        let zoomHidden = !zoomButton.isZoomed || state.phase == .editing
        updateQuietIcons(fade: nil)
        guard starButton.isHidden != hidden || annotateButton.isHidden != annotateHidden
            || egressButton.isHidden != egressHidden || zoomButton.isHidden != zoomHidden else { return }
        starButton.isHidden = hidden
        annotateButton.isHidden = annotateHidden
        egressButton.isHidden = egressHidden
        zoomButton.isHidden = zoomHidden
        updateBadgeSpace()
    }

    /// Sets the Annotate Page button for the page on screen: shown on a page it can annotate, blue while on.
    public func setAnnotatePage(available: Bool, on: Bool) {
        annotateButton.isOn = on
        guard annotatePageAvailable != available else { return }
        annotatePageAvailable = available
        updateStarVisibility()
    }

    /// The Annotate Page button was pressed.
    public var onAnnotatePage: (() -> Void)? {
        get { annotateButton.onPress }
        set { annotateButton.onPress = newValue }
    }

    /// Updates the omnibar zoom pill (`140%`), shown whenever zoom is not 100% and hidden while typing.
    public func setZoom(_ zoom: Double) {
        let wasZoomed = zoomButton.isZoomed
        zoomButton.setZoom(zoom)
        if wasZoomed != zoomButton.isZoomed { updateStarVisibility() }
    }

    /// The zoom pill was pressed; the argument is the pill itself (anchor for the Zoom popover).
    public var onZoomPress: ((NSView) -> Void)? {
        get { zoomButton.onPress }
        set { zoomButton.onPress = newValue }
    }
}
