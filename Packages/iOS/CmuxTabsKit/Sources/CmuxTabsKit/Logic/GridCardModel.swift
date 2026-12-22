import CoreGraphics

/// What a grid card draws besides what it observes itself (its slot, the swipes, the zoom, the
/// source's card) and its environment (`GridCardView`).
struct GridCardModel: Equatable, Sendable {
    var tab: TabsKitTab
    var index: Int
    /// Its place in the grid's content (a card flying off after a swipe: where it was).
    var rect: CGRect
    var pinned: Bool
    /// Flying off after a swipe, its tab already gone from the list.
    var departing: Bool
    /// Kept built outside the keep band: a gesture or the zoom owns it.
    var held: Bool
    /// Select Tabs is on, and whether this card is selected.
    var selecting: Bool
    var selected: Bool
    /// The zoom draws this card's content.
    var contentHidden: Bool
    /// The close button's and title row's fade (`CardChrome`): they move only while a zoom runs,
    /// and are equal from one run of the grid to the next at rest.
    var closeOpacity: Double
    var titleOpacity: Double
    var titleOffset: Double
    /// Dragged from its lifted preview to another slot.
    var dragged: Bool
    var canReorder: Bool
    var layout: OverviewLayout
}

extension GridCardModel {
    /// One card's model from the grid's state. Only this card's part of it goes in: the grid's
    /// flags (interactive, swipes allowed, shown, settled) do not, and the hidden card, the
    /// dragged one and the selection change only the cards they name.
    static func make(tab: TabsKitTab, index: Int, departedRect: CGRect?, layout: OverviewLayout,
                     hiddenTabId: String?, chrome: CardChrome, dragging: String?, held: Bool,
                     selecting: Bool, selection: TabSelection, canReorder: Bool) -> GridCardModel {
        let id = tab.id
        return GridCardModel(
            tab: tab, index: index,
            rect: departedRect ?? layout.card(index),
            pinned: departedRect == nil && index < layout.pinned,
            departing: departedRect != nil,
            held: departedRect != nil || held,
            selecting: selecting, selected: selecting && selection.contains(id),
            contentHidden: id == hiddenTabId,
            closeOpacity: chrome.closeOpacity, titleOpacity: chrome.titleOpacity, titleOffset: chrome.titleOffset,
            dragged: dragging == id,
            canReorder: canReorder,
            layout: layout)
    }
}
