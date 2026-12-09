public import AppKit

/// The tab row a pane offers the view it shows, for the view's address field (``PaneTabRowFieldHosting``).
public nonisolated struct PaneTabRowFieldOffer: Equatable, Sendable {
    /// The row's height: the pane's tab strip.
    public var height: CGFloat
    /// The tabs' top in the row, and their height.
    public var tabTop: CGFloat
    public var tabHeight: CGFloat
    /// The field's leading edge in the pane: where the first tab starts with no field in the row (after the window's
    /// traffic lights, when the row lies under them).
    public var leading: CGFloat
    /// The strip's own gap before its first tab.
    public var tabInset: CGFloat
    /// The row's width for the field, the tabs and the view's own buttons: the pane less its own buttons at the end.
    public var width: CGFloat
    /// The pane's own buttons at the row's trailing end.
    public var trailingInset: CGFloat
    /// From the field to the first tab: what shows before a field at the row's start, so the field rests as far from
    /// the first tab as from the pane's edge (Lucas 2026-12-05: "ensure that the spacing is consistent here"). That is
    /// the strip's gap before its first tab (``tabInset``), less what a line covers of the pane's leading edge.
    public var gap: CGFloat
    /// The window is not main: the tabs dim their selection fill, and the field's fill with them.
    public var dims: Bool

    public init(height: CGFloat, tabTop: CGFloat, tabHeight: CGFloat, leading: CGFloat, tabInset: CGFloat, width: CGFloat,
                trailingInset: CGFloat, gap: CGFloat, dims: Bool) {
        (self.height, self.tabTop, self.tabHeight, self.leading, self.tabInset) = (height, tabTop, tabHeight, leading, tabInset)
        (self.width, self.trailingInset, self.gap, self.dims) = (width, trailingInset, gap, dims)
    }
}

/// What a view takes of the tab row it lies under: the tab strip starts `lead` points in and ends `trail` points
/// before the pane's own buttons.
public nonisolated struct PaneTabRowFieldTake: Equatable, Sendable {
    public var lead: CGFloat
    public var trail: CGFloat
    public init(lead: CGFloat, trail: CGFloat) { (self.lead, self.trail) = (lead, trail) }
}

/// Draws the address field in a pane's tab row (``OmnibarPlacement``): the pane lays the field's view under the row
/// too, and the tabs start after the field.
@MainActor
public protocol PaneTabRowFieldHosting: AnyObject {
    /// The offer of `pane` (its ``PaneTabRowFieldRow``) at each layout; nil: the pane has no row for the field. The
    /// answer is what the field takes; nil: the field does not sit in the row (the placement, a row too narrow for the
    /// field and two whole tabs), and the pane lays its view out below the row. A view that moved to another pane
    /// keeps that pane's offer: the pane it left withdraws only its own.
    func takeTabRowField(_ offer: PaneTabRowFieldOffer?, from pane: AnyObject) -> PaneTabRowFieldTake?
    /// Called when the answer of ``takeTabRowField(_:from:)`` changes without a new offer (the field opens or closes).
    var onTabRowFieldChange: (() -> Void)? { get set }
    /// At each layout of the pane: whether its tabs dim their selection (a window that is not main). A field under the
    /// tab row dims its fill with them, so the field and the selected tab keep one colour. A field in the row reads
    /// the same from its offer.
    func tabsDim(_ dims: Bool)
}

public extension PaneTabRowFieldHosting {
    func tabsDim(_ dims: Bool) {}
}
