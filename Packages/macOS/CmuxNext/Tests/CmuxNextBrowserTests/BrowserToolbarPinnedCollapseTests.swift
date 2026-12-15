import AppKit
@testable import CmuxNextBrowser
import Testing

/// The chrome's width fitting takes the first collapse level that leaves the omnibar its minimum
/// (`BrowserChromeView.widthLeftByToolbarButtons`), so level 3, which folds pinned buttons into More,
/// is picked only when the pinned set does not fit at level 2.
@MainActor @Suite struct BrowserToolbarPinnedCollapseTests {
    @Test func levelTwoKeepsEveryPinAndOnlyLevelThreeFoldsThem() {
        let buttons = BrowserToolbarButtonsView()
        buttons.pins = { ["favorites", "profile", "devTools"] }
        buttons.refresh()
        let widths = (0...BrowserToolbarButton.maxCollapseLevel).map { buttons.width(collapse: $0, button: 28, spacing: 4) }
        // An idle page: the three pins and More through level 2, More alone at level 3.
        #expect(widths == [124, 124, 124, 28])
        buttons.setCollapse(2)
        #expect(!buttons.menuButtons.contains(.devTools) && !buttons.menuButtons.contains(.favorites))
        buttons.setCollapse(3)
        #expect(buttons.menuButtons.contains(.devTools) && buttons.menuButtons.contains(.profile))
    }
}
