import XCTest

/// Chief's own panes and tabs on the Chief tab (`chief.panes`, verify/parity-mac/2026-12-14-chief-panes-and-tabs.md):
/// each prototype reaches one of Chief's tabs from the Chief tab and opens it full screen, with
/// the Mac's Home (chat dock left out) from `-cmux-mobile-demo chief-panes`.
final class ChiefPanesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// A: the bar button's sheet lists Chief's tabs pane by pane; a tab opens its page.
    @MainActor
    func testSheetOpensChiefTab() {
        let app = launch(style: "sheet", tabs: 6)
        let button = app.buttons["chief.panes"]
        XCTAssertTrue(button.waitForExistence(timeout: 30), "Chief's panes button\n\(app.debugDescription)")
        XCTAssertEqual(button.label, "Chief's tabs, 6 tabs")
        button.tap()
        let tab = app.buttons["chief.panes.tab.\(firstTab(app))"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "the sheet lists Chief's tabs\n\(app.debugDescription)")
        shot(app, "sheet-open")
        tab.tap()
        assertWorkspacePage(app, "A")
    }

    /// A with nothing open: the sheet says so.
    @MainActor
    func testSheetEmpty() {
        let app = launch(style: "sheet", tabs: 0)
        let button = app.buttons["chief.panes"]
        XCTAssertTrue(button.waitForExistence(timeout: 30))
        XCTAssertEqual(button.label, "Chief's tabs, 0 tabs")
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.panes.empty"].waitForExistence(timeout: 10), "No Tabs Yet")
        shot(app, "sheet-empty")
    }

    /// B on a phone: the bar button opens Chief's area in its tab grid.
    @MainActor
    func testDockOpensGridOnPhone() {
        let app = launch(style: "dock", tabs: 6)
        let button = app.buttons["chief.panes"]
        XCTAssertTrue(button.waitForExistence(timeout: 30))
        button.tap()
        assertWorkspacePage(app, "B")
    }

    /// C: the map draws each pane with its tabs; a tab opens its page.
    @MainActor
    func testMapOpensChiefTab() {
        let app = launch(style: "map", tabs: 12)
        let button = app.buttons["chief.panes"]
        XCTAssertTrue(button.waitForExistence(timeout: 30))
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.panes.map"].waitForExistence(timeout: 10), "the map\n\(app.debugDescription)")
        shot(app, "map-open")
        let tab = app.buttons["chief.panes.tab.\(firstTab(app))"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
        assertWorkspacePage(app, "C")
    }

    /// Off (today): no button.
    @MainActor
    func testOffShowsNothing() {
        let app = launch(style: "off", tabs: 6)
        XCTAssertTrue(app.buttons["chief.teams"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["chief.panes"].exists)
    }

    // MARK: Helpers

    @MainActor
    private func launch(style: String, tabs: Int) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_CHIEF_TABS"] = "\(tabs)"
        app.launchArguments += ["-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore",
                                "-cmuxMobile.chief.aiSharingConsent", "YES",
                                "-cmux-mobile-demo", "chief-panes", "-devswitch.chief.panes", style]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// The fixture's first tab: surface 200, the first one Chief opened.
    private func firstTab(_ app: XCUIApplication) -> String {
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'chief.panes.tab.'")).firstMatch
        _ = first.waitForExistence(timeout: 10)
        return first.identifier.replacingOccurrences(of: "chief.panes.tab.", with: "")
    }

    /// Chief's tab opened in the Workspaces tab's page: the Chief button is gone with the Chief root.
    @MainActor
    private func assertWorkspacePage(_ app: XCUIApplication, _ style: String) {
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: app.buttons["chief.panes"])
        waitForExpectations(timeout: 10)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        shot(app, "\(style)-page")
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "chief-panes-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
