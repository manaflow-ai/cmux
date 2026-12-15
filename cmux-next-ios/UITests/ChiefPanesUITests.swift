import XCTest

/// The Chief tab's tabs button (verify/parity-mac/2026-12-14-chief-panes-and-tabs.md): like a
/// workspace's tab button it shows the tab grid, here Chief's own card first (it can't be closed)
/// and every tab Chief has open on the Mac (the Mac's Home less its chat dock,
/// `-cmux-mobile-demo chief-panes`). Chief's card goes back to Chief; a tab opens as in any
/// workspace, and Back, from the grid or from that tab, returns to the Chief screen.
final class ChiefPanesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The button is its own glass right of the "…" (tabs is the more used of the two).
    @MainActor
    func testTabsButtonIsRightOfMore() {
        let app = launch(tabs: 6)
        let tabs = app.buttons["chief.tabs"]
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 30), "the tabs button\n\(app.debugDescription)")
        XCTAssertTrue(more.waitForExistence(timeout: 10), "the … button\n\(app.debugDescription)")
        XCTAssertGreaterThan(tabs.frame.minX, more.frame.maxX, "tabs is right of the …")
        shot(app, "chief")
    }

    /// The grid: Chief's card first, with no close button, then Chief's six tabs; a tab opens its
    /// page, and that page's Back returns to the Chief screen.
    @MainActor
    func testGridShowsChiefAndTabsAndTabBackReturnsToChief() {
        let app = launch(tabs: 6)
        showTabs(app)
        XCTAssertTrue(app.buttons["Chief, tab"].waitForExistence(timeout: 10), "Chief's card\n\(app.debugDescription)")
        let tab = app.buttons["cargo test -p acpmux, tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "a tab Chief opened on the Mac\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["PR #8213 · Chief panes on iPhone, tab"].exists, "Chief's browser tab")
        // The header counts Chief's card as the grid's "7 Tabs" button does.
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label ENDSWITH '· 7 tabs'")).firstMatch.exists
                      || app.staticTexts.matching(NSPredicate(format: "label ENDSWITH '· 7 tabs'")).firstMatch.exists,
                      "the header counts 7 tabs\n\(app.debugDescription)")
        shot(app, "grid-6")
        tab.tap()
        // The terminal's page is up (its key row and composer), the same page a workspace opens.
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 15),
                      "the tab's terminal page\n\(app.debugDescription)")
        shot(app, "tab-open")
        back(app)
        assertOnChief(app)
        shot(app, "back-to-chief")
    }

    /// Chief's card goes back to the Chief screen.
    @MainActor
    func testChiefCardGoesBackToChief() {
        let app = launch(tabs: 6)
        showTabs(app)
        let chief = app.buttons["Chief, tab"]
        XCTAssertTrue(chief.waitForExistence(timeout: 10))
        chief.tap()
        assertOnChief(app)
    }

    /// Back from the grid returns to the Chief screen.
    @MainActor
    func testGridBackReturnsToChief() {
        let app = launch(tabs: 6)
        showTabs(app)
        back(app)
        assertOnChief(app)
    }

    /// Nothing open on the Mac: the grid holds Chief's card alone, which can't be closed.
    @MainActor
    func testEmptyGridHasChiefOnly() {
        let app = launch(tabs: 0)
        showTabs(app)
        XCTAssertTrue(app.buttons["Chief, tab"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["cargo test -p acpmux, tab"].exists)
        // Chief can't be closed: its card has no close button (the grid's only card).
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Close'")).count, 0, "Chief's card draws no close button")
        shot(app, "grid-0")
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

    @MainActor
    private func assertOnChief(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["chief.tabs"].waitForExistence(timeout: 10), "back on the Chief screen\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["chief.workspace"].exists, "Chief's tabs page is gone")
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
