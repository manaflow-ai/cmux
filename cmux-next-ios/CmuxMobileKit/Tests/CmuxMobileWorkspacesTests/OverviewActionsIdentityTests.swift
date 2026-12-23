#if os(iOS)
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// The grid's action box keeps its identity across the tabs screen's runs: the grid behind its
/// dormant gate and its `==` does not run again to get this run's actions, so a new box each run
/// (the screen's weak hold letting it go) would leave the grid calling an old one, or make it run.
@MainActor @Suite(.serialized) struct OverviewActionsIdentityTests {
    @Observable @MainActor final class Shown { var grid = false }

    struct Screen: View {
        let source: ClosedPageFreedTests.PageSource
        @Bindable var shown: Shown
        var body: some View { TabsView(source: source, isShowingOverview: $shown.grid) }
    }

    private func turns(_ window: UIWindow, _ n: Int) async {
        for _ in 0 ..< n {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(10)) // test: lets SwiftUI's updates and the zoom run
        }
    }

    @Test func oneBoxAcrossRunsWithTheGridHiddenAndShown() async throws {
        let source = ClosedPageFreedTests.PageSource(), shown = Shown()
        let key = ObjectIdentifier(source)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: Screen(source: source, shown: shown))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0 ..< 300 where source.contentCalls == 0 { await turns(window, 1) }
        #expect(source.contentCalls > 0, "the tab view never rendered its page")
        #expect(OverviewActions.made[key] == 1, "the first run made \(OverviewActions.made[key] ?? 0) boxes")
        func addTab(_ i: Int) {
            source.tabs.append(TabsKitTab(id: "t\(i)", kind: .web, title: "T\(i)", address: .title("T\(i)"), features: [.pageMenu]))
        }
        // Runs with the grid hidden (dormant).
        for i in 0 ..< 4 { addTab(i); await turns(window, 10) }
        #expect(OverviewActions.made[key] == 1, "a run with the grid hidden made a new box")
        // Shown, runs while it shows, hidden again.
        shown.grid = true
        await turns(window, 80)
        for i in 4 ..< 7 { addTab(i); await turns(window, 10) }
        shown.grid = false
        await turns(window, 80)
        addTab(7)
        await turns(window, 10)
        #expect(OverviewActions.made[key] == 1, "the screen made \(OverviewActions.made[key] ?? 0) boxes across its runs")
    }
}
#endif
