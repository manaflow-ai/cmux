import XCTest

/// The tab overview shows every tab, end to end with real taps. Mock workspace `ws-cmux`: an agent,
/// a terminal, a browser. #56982 hid browsers behind a pane filter (a funnel beside More, later rows
/// in More) and moved the header's title; Aziz, the iOS owner, asked for it to be taken back
/// (FlowSuite regression 19). Each check here failed on a build with that filter.
final class TabOverviewEveryTabUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheOverviewShowsEveryTabWithNoFilter() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // A choice the old filter saved (Agents only) hides nothing now.
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux.mobile.overview.paneFilter", "agents"]
        app.launch()

        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 10) { app.buttons["Manaflow"].tap() }
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()

        let tabsButton = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs' OR label BEGINSWITH[c] 'Show All Tabs' OR label BEGINSWITH[c] 'Tab overview'")).firstMatch
        XCTAssertTrue(tabsButton.waitForExistence(timeout: 15), "tabs button\n\(app.debugDescription)")
        tabsButton.tap()

        let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 15), "grid cards\n\(app.debugDescription)")
        expectCards(cards, 3, "every tab: agent, terminal, browser")
        XCTAssertFalse(app.buttons["workspace.grid.paneFilter"].exists, "no filter control\n\(app.debugDescription)")
        // The header's title is centred over the grid, and its count is the whole list ("3 tabs", never "2 of 3").
        let title = app.staticTexts["workspace.grid.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "workspace title\n\(app.debugDescription)")
        XCTAssertEqual(title.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2,
                       "title midpoint \(title.frame) vs screen \(app.windows.firstMatch.frame)")
        let count = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH '3 tabs' AND NOT label CONTAINS ' of '")).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 5), "tab count\n\(app.debugDescription)")
        attach(app, "1-every-tab")

        // More holds Close All Tabs and no filter rows.
        let more = app.buttons["tabs.overview.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5), "More\n\(app.debugDescription)")
        more.tap()
        XCTAssertTrue(app.buttons["Close All Tabs"].firstMatch.waitForExistence(timeout: 5), "Close All Tabs\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Show Browsers"].exists, "no Show Browsers in More\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["Agents and Terminals"].exists, "no filter scope in More\n\(app.debugDescription)")
        attach(app, "2-more-menu")
    }

    @MainActor
    private func expectCards(_ cards: XCUIElementQuery, _ count: Int, _ what: String) {
        let shown = NSPredicate { _, _ in cards.allElementsBoundByIndex.filter { $0.frame.height > 50 }.count == count }
        wait(for: [expectation(for: shown, evaluatedWith: nil)], timeout: 10)
        print("CMUX_MOBILE_UI_CARDS \(what): \(cards.allElementsBoundByIndex.map(\.label))")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
