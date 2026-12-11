public import AppKit
public import CmuxNextDesign

/// A surface's own omnibar row (the Markdown tab's) in its pane's tab row (``OmnibarPlacement/compact``), at a browser
/// tab's places (``TabRowFieldPlaces``): Back, Forward and Reload start where the first tab did, then the field, and
/// the tabs start after it. The row kept its place under the tabs before, and the pane put its own field in the tab
/// row over it: two address fields on one tab (Lucas 2026-12-05: "in compact for the markdown editor there are 2
/// omnibars"). A row with no Back, Forward and Reload (a window's own location row) never takes a tab row.
extension OmnibarToolbarView: PaneTabRowFieldHosting {
    /// What the row keeps of its pane's tab row.
    struct TabRow {
        /// The field's places in the tab row; nil: the row is under the tabs.
        var places: TabRowFieldPlaces?
        /// The pane whose offer the row holds.
        weak var owner: AnyObject?
        /// The field's trailing edge at the row's end; active only out of the tab row.
        var atEnd: NSLayoutConstraint?
        /// The field's trailing edge in the tab row; active only there.
        var edge: NSLayoutConstraint?
        var onChange: (() -> Void)?
    }

    public var onTabRowFieldChange: (() -> Void)? {
        get { tabRow.onChange }
        set { tabRow.onChange = newValue }
    }

    public func takeTabRowField(_ offer: PaneTabRowFieldOffer?, from pane: AnyObject) -> PaneTabRowFieldTake? {
        // The row moved to another pane, which made its offer first: the pane it left has nothing to withdraw.
        if offer == nil, let owner = tabRow.owner, owner !== pane { return nil }
        tabRow.owner = offer == nil ? nil : pane
        var places = offer.map { TabRowFieldPlaces(offer: $0, scale: OmnibarStyle.scale(of: self)) }
        if let offered = places, !(hasButtons && sitsAtTop && offered.fits && OmnibarPlacement.current == .compact) { places = nil }
        let changed = places?.layoutKey != tabRow.places?.layoutKey
        tabRow.places = places
        if changed { applyTabRow() }
        return places?.take(trail: 0)
    }

    /// The field keeps the share of the selected tab's fill that the pane's tabs keep now, in the tab row and under it.
    public func tabsDim(_ dims: Bool) {
        addressBar.pill.tabFillShare = dims ? PaneTabRowFieldRow.backgroundWindowFillShare : 1
    }

    /// What the suggestion card is clipped to now: ``cardClip`` (the page under the row), or in the tab row the view
    /// that holds the page and the row, as a browser tab's card is clipped to its chrome. The card starts at the field,
    /// which the page does not reach there.
    var shownCardClip: NSView? {
        guard tabRow.places != nil, let clip = cardClip else { return cardClip }
        return sequence(first: clip, next: \.superview).first { isDescendant(of: $0) } ?? clip
    }

    /// Puts the field in the tab row or back at the row's end, as ``TabRow/places`` says now.
    private func applyTabRow() {
        let places = tabRow.places
        if places == nil { tabRow.edge?.isActive = false } else { tabRow.atEnd?.isActive = false }
        if let places { tabRow.edge?.constant = places.edge }
        (places == nil ? tabRow.atEnd : tabRow.edge)?.isActive = true
        density.reapply() // the bar's top, the buttons' start and the row's height read the places
        addressBar.pill.refresh(animated: false)
        invalidateIntrinsicContentSize()
        addressBar.needsLayout = true
        needsLayout = true
    }
}
