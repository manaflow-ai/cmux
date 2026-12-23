#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// A grid card's actions run on the grid's values as of its last run (`GridCardLive`,
/// `GridCardContext`): a card that was not run again after the grid changed still taps, selects,
/// drags and closes as the grid is now.
@MainActor @Suite(.serialized) struct GridCardContextTests {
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

    /// Six tabs, counting how often a card is run.
    @Observable @MainActor final class CardSource: TabsDataSource {
        var tabs = (0 ..< 6).map { TabsKitTab(id: "t\($0)", kind: .web, title: "T\($0)", address: .title("T\($0)"), features: [.pageMenu]) }
        var activeTabID: TabsKitTab.ID? = "t0"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        @ObservationIgnored var cardRuns: [String: Int] = [:]
        /// The grid is at rest (`overviewIdleChanged`).
        @ObservationIgnored var gridRests = false
        func overviewIdleChanged(_ idle: Bool) { gridRests = idle; CardDiag.lines.append("idle=\(idle)") }

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View { Color.clear }
        func card(for tab: TabsKitTab) -> some View {
            cardRuns[tab.id, default: 0] += 1
            return Color.clear
        }
    }

    @Observable @MainActor final class Grid { var shows = false }

    struct Screen: View {
        let source: CardSource
        @Bindable var grid: Grid
        var body: some View { TabsView(source: source, isShowingOverview: $grid.shows) }
    }

    struct ThemedScreen: View {
        let source: CardSource
        @Bindable var grid: Grid
        let theme: TabsKitTheme
        var body: some View { TabsView(source: source, isShowingOverview: $grid.shows).tabsKitTheme(theme) }
    }

    /// The theme made again on each run of the screen above, as `WorkspaceScreen.tabs` makes it.
    struct RebuiltScreen: View {
        let source: CardSource
        @Bindable var grid: Grid
        var body: some View {
            var theme = TabsKitTheme.mobile
            theme.metrics.pageSwipeEdge = grid.shows ? 20 : 20
            return TabsView(source: source, isShowingOverview: $grid.shows).tabsKitTheme(theme)
        }
    }

    /// DIAGNOSTIC: every run of a card while the grid opens, and why.
    @Test(arguments: ["default", "set", "rebuilt", "default2", "set2", "rebuilt2"]) func diagCardRuns(_ kind: String) async {
        let source = CardSource(), grid = Grid()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = kind.hasPrefix("rebuilt") ? UIHostingController(rootView: RebuiltScreen(source: source, grid: grid))
            : kind.hasPrefix("set")
            ? UIHostingController(rootView: ThemedScreen(source: source, grid: grid, theme: TabsKitTheme()))
            : UIHostingController(rootView: Screen(source: source, grid: grid))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        for _ in 0 ..< 90 {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: lets the page's first frames run
        }
        CardDiag.reset()
        source.cardRuns = [:]
        grid.shows = true
        let end = ContinuousClock.now + .seconds(20)
        while !source.gridRests, ContinuousClock.now < end {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: lets the zoom's frames run
        }
        Issue.record("DIAG \(kind): rests \(source.gridRests) runs \(source.cardRuns.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) | \(CardDiag.lines.joined(separator: " "))")
    }

    /// The zoom to the grid fades the cards' titles and close buttons in, frame by frame: the
    /// title row and the button draw that. A card, with its content, is not run for a frame of it.
    @Test func theCardsAreNotRunForEachFrameOfTheirFade() async {
        let source = CardSource(), grid = Grid()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: Screen(source: source, grid: grid))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // Runs until no card has run for 40 turns.
        func rest() async {
            var quiet = 0, last = -1
            for _ in 0 ..< 1500 where quiet < 40 {
                window.rootViewController?.view.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16)) // test: lets the zoom's frames run
                let now = source.cardRuns.values.reduce(0, +)
                quiet = now == last ? quiet + 1 : 0
                last = now
            }
        }
        await rest()
        source.cardRuns = [:]
        grid.shows = true
        await rest()
        // t0 is the page's own card. The others: built, and run again when the grid's own state
        // changes for them (at most a few times), not for the fade's frames (about 25 of them).
        let most = source.cardRuns.filter { $0.key != "t0" }.values.max() ?? 0
        #expect(most <= 5, "a card ran \(most) times while the grid opened: \(source.cardRuns)")
    }
}
#endif
