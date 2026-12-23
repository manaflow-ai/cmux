#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// The zoom to the grid fades the cards' titles and close buttons in, frame by frame: the title
/// row and the button draw that (`CardChromeSource`). A card, with its content, is not run for it.
@MainActor @Suite struct GridCardFadeTests {
    /// Six tabs, counting how often each card is run.
    @Observable @MainActor final class CardSource: TabsDataSource {
        var tabs = (0 ..< 6).map { TabsKitTab(id: "t\($0)", kind: .web, title: "T\($0)", address: .title("T\($0)"), features: [.pageMenu]) }
        var activeTabID: TabsKitTab.ID? = "t0"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        @ObservationIgnored var cardRuns: [String: Int] = [:]
        /// The grid is at rest: open, still, and with no card left to build.
        @ObservationIgnored var gridRests = false

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func overviewIdleChanged(_ idle: Bool) { gridRests = idle }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View { Color.clear }
        func card(for tab: TabsKitTab) -> some View {
            cardRuns[tab.id, default: 0] += 1
            return Color.clear
        }
    }

    @Observable @MainActor final class Grid { var shows = false }

    /// The tabs screen with one theme, as an app sets it.
    struct Screen: View {
        let source: CardSource
        @Bindable var grid: Grid
        let theme: TabsKitTheme
        var body: some View { TabsView(source: source, isShowingOverview: $grid.shows).tabsKitTheme(theme) }
    }

    /// The same with the theme made again on each run of the screen above, as `WorkspaceScreen` makes it.
    struct RebuiltThemeScreen: View {
        let source: CardSource
        @Bindable var grid: Grid
        var body: some View {
            var theme = TabsKitTheme.mobile
            // Read here, so opening the grid runs this screen again.
            theme.metrics.hostBar = grid.shows && !grid.shows
            return TabsView(source: source, isShowingOverview: $grid.shows).tabsKitTheme(theme)
        }
    }

    /// Opens the grid on `screen` as soon as its cards are built and waits for its rest. Returns the
    /// most a card ran meanwhile (not t0, the page's own card, built as the page lands on it).
    private func mostRunsOpening(_ screen: some View, _ source: CardSource, _ grid: Grid) async -> Int {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func turn() async {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: lets the screen's frames run
        }
        // The hidden grid builds its cards ahead, one per frame.
        for _ in 0 ..< 3000 where source.cardRuns.count < source.tabs.count - 1 { await turn() }
        #expect(source.cardRuns.count >= source.tabs.count - 1, "the cards were not built ahead: \(source.cardRuns)")
        source.cardRuns = [:]
        grid.shows = true
        for _ in 0 ..< 3000 where !source.gridRests { await turn() }
        #expect(source.gridRests, "the grid never came to rest")
        return source.cardRuns.filter { $0.key != "t0" }.values.max() ?? 0
    }

    /// The first grid in the process, opened and left uncounted: for its first half second SwiftUI
    /// runs every card on each of the grid's frames, equal or not (none on any later opening,
    /// however soon after its screen appears).
    private func openTheFirstGrid() async {
        let source = CardSource(), grid = Grid()
        _ = await mostRunsOpening(Screen(source: source, grid: grid, theme: TabsKitTheme()), source, grid)
    }

    /// The fade is about 35 frames; a few runs are left for changes of a card's own.
    @Test func theCardsAreNotRunForEachFrameOfTheirFade() async {
        await openTheFirstGrid()
        let source = CardSource(), grid = Grid()
        let most = await mostRunsOpening(Screen(source: source, grid: grid, theme: TabsKitTheme()), source, grid)
        #expect(most <= 5, "a card ran \(most) times while the grid opened: \(source.cardRuns)")
    }

    /// Opening the grid runs the screen above, which makes its theme again. The theme's values are
    /// the same, so no card runs for it.
    @Test func aThemeMadeAgainRunsNoCard() async {
        await openTheFirstGrid()
        let source = CardSource(), grid = Grid()
        let most = await mostRunsOpening(RebuiltThemeScreen(source: source, grid: grid), source, grid)
        #expect(most == 0, "a card ran \(most) times while the grid opened: \(source.cardRuns)")
    }
}
#endif
