#if os(iOS)
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// A grid card's actions run on the grid's values as of its last run (`GridCardLive`,
/// `GridCardContext`): a card that was not run again after the grid changed still taps, selects,
/// drags and closes as the grid is now.
@MainActor @Suite struct GridCardContextTests {
    final class Calls {
        var selected: [String] = []
        var queued: [String] = []
        var closed: [String] = []
        var selection = TabSelection()
        var dragging: String?
        var selecting = false
    }

    private func context(_ source: ClosedPageFreedTests.PageSource, _ calls: Calls, selecting: Bool,
                         interactive: Bool, swipes: CardSwipeState) -> GridCardContext<ClosedPageFreedTests.PageSource> {
        GridCardContext(
            source: source, swipes: swipes, chrome: TabZoomDriver(),
            layout: OverviewLayout(size: CGSize(width: 402, height: 874), safeTop: 62, safeBottom: 34, count: 1),
            theme: TabsKitTheme(), selecting: selecting, gridInteractive: interactive, swipeInteractive: true,
            hiddenTabId: nil,
            selection: Binding(get: { calls.selection }, set: { calls.selection = $0 }),
            dragging: Binding(get: { calls.dragging }, set: { calls.dragging = $0 }),
            selectingMode: Binding(get: { calls.selecting }, set: { calls.selecting = $0 }),
            onSelect: { calls.selected.append($0) },
            onClose: { calls.closed.append($0); return true },
            onQueueSelect: { calls.queued.append($0) })
    }

    /// The grid arrives (taps were queued, now they open), then Select Tabs turns on: the same
    /// box answers each tap as the grid is at that moment.
    @Test func aTapActsOnTheGridAsItIsNow() {
        let source = ClosedPageFreedTests.PageSource(), calls = Calls(), swipes = CardSwipeState()
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        live.context = context(source, calls, selecting: false, interactive: false, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.queued == ["t"] && calls.selected.isEmpty)
        live.context = context(source, calls, selecting: false, interactive: true, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.selected == ["t"])
        live.context = context(source, calls, selecting: true, interactive: true, swipes: swipes)
        live.context?.cardTapped("t")
        #expect(calls.selection.contains("t") && calls.selected == ["t"])
    }

    /// A drag, the menu's Select Tabs and Close Tab write to the grid's state and the screen.
    @Test func dragSelectAndCloseReachTheGrid() async {
        let source = ClosedPageFreedTests.PageSource(), calls = Calls(), swipes = CardSwipeState()
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        live.context = context(source, calls, selecting: false, interactive: true, swipes: swipes)
        live.context?.setDragging("t")
        #expect(calls.dragging == "t")
        live.context?.setDragging(nil)
        #expect(calls.dragging == nil)
        live.context?.beginSelecting("t")
        #expect(calls.selecting && calls.selection.contains("t"))
        let closed = await live.context?.closeTapped("t")
        #expect(closed == true && calls.closed == ["t"])
        // Select Tabs on: the card's menu is empty.
        live.context = context(source, calls, selecting: true, interactive: true, swipes: swipes)
        #expect(live.context?.cardMenu(source.tabs[0]).isEmpty == true)
    }

    /// The box holds no copy of the grid: what it keeps goes with the context it is handed.
    @Test func theBoxKeepsOnlyItsContext() {
        let live = GridCardLive<ClosedPageFreedTests.PageSource>()
        weak var weakSource: ClosedPageFreedTests.PageSource?
        do {
            let source = ClosedPageFreedTests.PageSource()
            weakSource = source
            live.context = context(source, Calls(), selecting: false, interactive: true, swipes: CardSwipeState())
        }
        #expect(weakSource != nil)
        live.context = nil
        #expect(weakSource == nil)
    }
}
#endif
