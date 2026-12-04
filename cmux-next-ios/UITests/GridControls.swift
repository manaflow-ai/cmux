import XCTest

/// The tab grid's controls. In every `shell.toolbarPlacement` the grid keeps Safari's bottom bar,
/// (+), "N Tabs" and Done, with More (Close All Tabs) in its top row (GridBottomBarUITests). The
/// count is the bar's alone: the header's subtitle names only the Mac.
extension XCUIApplication {
    /// The grid's count of `n` tabs: the bottom bar's "N Tabs".
    @MainActor
    func gridTabCount(_ n: Int) -> XCUIElement {
        staticTexts.matching(NSPredicate(format: "label ==[c] %@", n == 1 ? "1 Tab" : "\(n) Tabs")).firstMatch
    }

    /// The control that opens Close All Tabs: More, in the grid's top row.
    @MainActor
    var gridCloseAllControl: XCUIElement { buttons["tabs.overview.more"] }

    /// Opens the menu that holds Close All Tabs: taps More.
    @MainActor
    func openGridCloseAllMenu() {
        let more = buttons["tabs.overview.more"]
        _ = more.waitForExistence(timeout: 5)
        more.tap()
    }
}
