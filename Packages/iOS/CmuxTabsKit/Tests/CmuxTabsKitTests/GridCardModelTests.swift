@testable import CmuxTabsKit
import CoreGraphics
import Testing

/// A grid card runs again only when its own state changed (`GridCardModel`, `GridCardView`). The
/// grid's body runs at a zoom's start (the grid wakes, its card for the page is hidden), at its
/// arrival (the cards take taps) and at Done; every card's view used to differ from the one before
/// (new closures), so all of them ran again: 150 in a 150-tab workspace, on the tap's own turn.
struct GridCardModelTests {
    private let layout = OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 150)
    private let tabs = (0..<150).map { TabsKitTab(id: "t\($0)", kind: .web, title: "Tab \($0)", address: .placeholder("Tab")) }

    private func models(hidden: String? = nil, dragging: String? = nil, selecting: Bool = false,
                        selection: TabSelection = TabSelection()) -> [GridCardModel] {
        tabs.enumerated().map { i, tab in
            GridCardModel.make(tab: tab, index: i, departedRect: nil, layout: layout, hiddenTabId: hidden,
                               chrome: CardChrome(), dragging: dragging, held: tab.id == hidden,
                               selecting: selecting, selection: selection, canReorder: true)
        }
    }

    private func changed(_ a: [GridCardModel], _ b: [GridCardModel]) -> [String] {
        zip(a, b).filter { $0 != $1 }.map(\.0.tab.id)
    }

    /// The zoom to the grid starts from t3's page: only t3's card changes (its content is the
    /// zoom's). The grid's own flags are not in any card's model.
    @Test func theZoomsStartChangesOnlyThePagesCard() {
        #expect(changed(models(), models(hidden: "t3")) == ["t3"])
    }

    /// Arrival and Done change only the grid's flags: no card changes.
    @Test func theGridsFlagsChangeNoCard() {
        #expect(changed(models(hidden: "t3"), models(hidden: "t3")).isEmpty)
    }

    /// A drag from a lifted preview hides that card alone.
    @Test func aDragChangesOnlyTheDraggedCard() {
        #expect(changed(models(), models(dragging: "t7")) == ["t7"])
    }

    /// Select Tabs changes every card (each shows its mark); a selection then changes only the
    /// card toggled.
    @Test func selectTabsChangesEveryCardThenOnlyTheToggledOne() {
        #expect(changed(models(), models(selecting: true)).count == 150)
        var picked = TabSelection()
        picked.toggle("t9")
        #expect(changed(models(selecting: true), models(selecting: true, selection: picked)) == ["t9"])
        // Outside the mode a selection left over draws nothing.
        #expect(changed(models(), models(selection: picked)).isEmpty)
    }
}
