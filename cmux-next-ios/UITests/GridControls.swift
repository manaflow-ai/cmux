import XCTest

/// The tab grid's controls wherever `shell.toolbarPlacement` puts them: `bottom`, the bottom bar's
/// (+), "N Tabs" and Done with More (Close All Tabs) in the top row; `top` (DEV builds' default), New
/// and Done in the top row, the count in the header's subtitle ("Mac · N tabs") and Close All Tabs
/// on Done's touch and hold.
extension XCUIApplication {
    /// The grid's count of `n` tabs: the bottom bar's "N Tabs" or the header's "… · N tabs".
    @MainActor
    func gridTabCount(_ n: Int) -> XCUIElement {
        let word = n == 1 ? "Tab" : "Tabs"
        return staticTexts.matching(NSPredicate(format: "label ==[c] %@ OR label ENDSWITH[c] %@",
                                                "\(n) \(word)", " · \(n) \(word)")).firstMatch
    }

    /// The control that opens Close All Tabs: More (bottom placement) or Done (top placement).
    @MainActor
    var gridCloseAllControl: XCUIElement {
        let more = buttons["tabs.overview.more"]
        return more.exists ? more : buttons["tabs.overview.done"]
    }

    /// Opens the menu that holds Close All Tabs: taps More, or touches and holds Done.
    @MainActor
    func openGridCloseAllMenu() {
        let more = buttons["tabs.overview.more"]
        if more.waitForExistence(timeout: 2) {
            more.tap()
        } else {
            buttons["tabs.overview.done"].press(forDuration: 1.0)
        }
    }
}
