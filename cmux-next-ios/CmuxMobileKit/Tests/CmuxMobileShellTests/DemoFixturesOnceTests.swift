#if DEBUG && os(iOS)
import CmuxMobileWorkspaces
import Testing
@testable import CmuxMobileShell

/// The app's scene builds its demo root again on every change its body read. The tab history gallery
/// (`-cmux-mobile-tab-history`, ToolbarPlacementUITests' dock tests) made its fixture in `init`, so each
/// build made one more browser tab: a web view and a WebContent process each, about 17 a second, until
/// the simulator's process bound shut the device down. Built again, the root keeps its one page.
@MainActor
@Suite struct DemoFixturesOnceTests {
    @Test func theTabHistoryGalleryBuiltAgainMakesNoNewWebView() {
        let before = BrowserTabModel.made
        for _ in 0..<5 {
            _ = TabHistoryDemoRoot(arguments: ["-cmux-mobile-tab-history", "dock", "-cmux-mobile-tab-history-steps", "2"])
        }
        #expect(BrowserTabModel.made - before == 1, "five builds of the root made \(BrowserTabModel.made - before) browser pages")
    }

    @Test func oneFixturePerTypeAndKey() {
        final class Fixture {}
        let first = DemoFixtures.once("a") { Fixture() }
        #expect(DemoFixtures.once("a") { Fixture() } === first)
        #expect(DemoFixtures.once("b") { Fixture() } !== first)
    }
}
#endif
