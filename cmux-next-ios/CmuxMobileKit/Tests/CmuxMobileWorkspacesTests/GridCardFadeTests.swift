#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// The zoom to the grid fades the cards' titles and close buttons in, frame by frame: the title
/// row and the button draw that (`CardChromeSource`). A card, with its content, is not run for it.
@MainActor @Suite(.serialized) struct GridCardFadeTests {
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

    /// DIAGNOSTIC: the grid opened as soon as its cards are built, after 90 more turns, and early again in the same process.
    @Test(arguments: ["1 early", "2 late", "3 early", "4 early", "5 late"]) func diagWhen(_ kind: String) async {
        let source = CardSource(), grid = Grid()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let born = CACurrentMediaTime()
        window.rootViewController = UIHostingController(rootView: Screen(source: source, grid: grid, theme: TabsKitTheme()))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        func turn() async {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: lets the screen's frames run
        }
        for _ in 0 ..< 3000 where source.cardRuns.count < source.tabs.count - 1 { await turn() }
        if kind.hasSuffix("late") { for _ in 0 ..< 90 { await turn() } }
        let age = Int((CACurrentMediaTime() - born) * 1000), process = Int(ProcessInfo.processInfo.systemUptime * 1000) % 10_000_000
        source.cardRuns = [:]
        CardDiag.reset()
        grid.shows = true
        for _ in 0 ..< 3000 where !source.gridRests { await turn() }
        let t1 = CardDiag.lines.filter { $0.hasPrefix("t1") }
        Issue.record("DIAG \(kind): opened \(age) ms after the screen, uptime \(process), rests \(source.gridRests), t1 ran \(t1.count), all \(source.cardRuns.values.sorted()) grid ran \(CardDiag.lines.filter { $0.hasPrefix("grid") }.count) | \(CardDiag.lines.joined(separator: " "))")
    }
}
#endif
