import AppKit
import CmuxNextDesign

/// Where an address field sits in the tab row a pane offers (``OmnibarPlacement/compact``), by the pane's numbers
/// alone: one rule for a browser tab's chrome (``BrowserTabRowField``) and a surface's own omnibar row
/// (``OmnibarToolbarView``, the Markdown tab's), so the field ends at one place on every kind of tab and a tab switch
/// moves no tab.
struct TabRowFieldPlaces: Equatable {
    var offer: PaneTabRowFieldOffer
    /// The display's scale: the places are on its pixels.
    var scale: CGFloat

    /// What a row's layout reads of the offer: a change lays the row out again. The row's width and its tabs' dimming
    /// change at each step of a resize or a window switch, and move nothing in the row.
    var layoutKey: [CGFloat] { [offer.height, offer.tabTop, offer.tabHeight, offer.leading, scale] }

    /// The room of Back, Forward and Reload before the field, with the gap after them. Every tab's row keeps it: a
    /// row without the buttons (a New Tab page's, a terminal's) starts its field there.
    @MainActor var groupShare: CGFloat {
        let spacing = OmnibarStyle.buttonSpacing(scale: scale)
        return 3 * (OmnibarStyle.buttonSize(scale: scale) + spacing) - spacing + OmnibarStyle.barMargin(scale: scale)
    }
    /// The row has room for the buttons, the field and two whole tabs: every tab of a pane answers the same, whatever
    /// toolbar buttons its row shows.
    @MainActor var fits: Bool { offer.width - offer.leading - groupShare - BrowserTabRowField.width >= 2 * Metrics.tabMaxWidth }
    /// Where the field ends, from the row's leading edge.
    @MainActor var edge: CGFloat { offer.leading + groupShare + BrowserTabRowField.width }
    /// The field's top in the row: centered on the tabs.
    @MainActor var barTop: CGFloat {
        OmnibarStyle.onPixels(offer.tabTop + (offer.tabHeight - OmnibarStyle.barHeight(scale: scale)) / 2, scale: scale)
    }
    /// What the field takes of the row: the tabs start ``PaneTabRowFieldOffer/gap`` after it and end `trail` before
    /// the pane's own buttons.
    @MainActor func take(trail: CGFloat) -> PaneTabRowFieldTake { PaneTabRowFieldTake(lead: edge + offer.gap - offer.tabInset, trail: trail) }
}
