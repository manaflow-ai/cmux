import XCTest

/// The Chief tab's tabs button (verify/parity-mac/2026-12-14-chief-panes-and-tabs.md): like a
/// workspace's tab button it shows the tab grid, here only the tabs Chief has open on the Mac (the
/// Mac's Home less its chat dock, `-cmux-mobile-demo chief-panes`), never Chief itself. A tab opens as
/// in any workspace, and Back, from the grid or from that tab, returns to the Chief screen.
final class ChiefPanesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The grid holds Chief's six tabs and no Chief card; a tab opens its page, and its Back returns
    /// to the Chief screen.
    @MainActor
    func testGridShowsChiefTabsAndTabBackReturnsToChief() {
        let app = launch(tabs: 6)
        showTabs(app)
        let tab = app.buttons["cargo test -p acpmux, tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "a tab Chief opened on the Mac\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["PR #8213 · Chief panes on iPhone, tab"].exists, "Chief's browser tab")
        XCTAssertFalse(app.buttons["Chief, tab"].exists, "Chief is not one of the tabs in the grid")
        shot(app, "grid-6")
        tab.tap()
        // The terminal's page is up (its key row and composer), the same page a workspace opens.
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 15),
                      "the tab's terminal page\n\(app.debugDescription)")
        shot(app, "tab-open")
        back(app)
        XCTAssertTrue(app.buttons["chief.tabs"].waitForExistence(timeout: 10), "back on the Chief screen\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["chief.workspace"].exists, "Chief's tabs page is gone")
        shot(app, "back-to-chief")
    }

    /// Back from the grid returns to the Chief screen.
    @MainActor
    func testGridBackReturnsToChief() {
        let app = launch(tabs: 6)
        showTabs(app)
        back(app)
        XCTAssertTrue(app.buttons["chief.tabs"].waitForExistence(timeout: 10), "back on the Chief screen\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["chief.workspace"].exists)
    }

    /// Nothing open on the Mac: no button (an empty grid would be a blank card; Chief is never one).
    @MainActor
    func testNoTabsNoButton() {
        let app = launch(tabs: 0)
        XCTAssertTrue(app.buttons["chief.teams"].waitForExistence(timeout: 30))
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertFalse(app.buttons["chief.tabs"].exists, "no tabs button with no tabs open")
        shot(app, "no-tabs")
    }

    /// No Mac Home listed: no button.
    @MainActor
    func testNoAreaNoButton() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore", "-cmuxMobile.chief.aiSharingConsent", "YES"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["chief.teams"].waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["chief.tabs"].exists)
    }

    // MARK: Helpers

    @MainActor
    private func launch(tabs: Int) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_CHIEF_TABS"] = "\(tabs)"
        app.launchArguments += ["-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore",
                                "-cmuxMobile.chief.aiSharingConsent", "YES", "-cmux-mobile-demo", "chief-panes"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func showTabs(_ app: XCUIApplication) {
        let button = app.buttons["chief.tabs"]
        XCTAssertTrue(button.waitForExistence(timeout: 30), "the tabs button\n\(app.debugDescription)")
        shot(app, "chief")
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.workspace"].waitForExistence(timeout: 10), "Chief's tabs")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
    }

    /// The navigation bar's Back (it pops the Chief stack).
    @MainActor
    private func back(_ app: XCUIApplication) {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 10), "a Back button\n\(app.debugDescription)")
        back.tap()
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "chief-tabs-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
