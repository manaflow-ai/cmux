import XCTest

/// The Chief tab's zoom-out button (verify/parity-mac/2026-12-14-chief-panes-and-tabs.md): like a
/// workspace's tab button it zooms out into the tab grid, Chief's card first and every tab Chief has
/// open on the Mac beside it (the Mac's Home less its chat dock, `-cmux-mobile-demo chief-panes`).
/// A tab opens as in any workspace; Chief's card zooms back into the Chief screen.
final class ChiefPanesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The button zooms out to the grid: Chief's card and Chief's six tabs; a tab opens its page.
    @MainActor
    func testZoomOutShowsChiefTabsAndOpensOne() {
        let app = launch(tabs: 6)
        zoomOut(app)
        XCTAssertTrue(app.buttons["Chief, tab"].waitForExistence(timeout: 10), "Chief's card\n\(app.debugDescription)")
        let tab = app.buttons["cargo test -p acpmux, tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "a tab Chief opened on the Mac\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["PR #8213 · Chief panes on iPhone, tab"].exists, "Chief's browser tab")
        shot(app, "grid-6")
        tab.tap()
        // The terminal's page is up (its key row and composer), the same page a workspace opens.
        XCTAssertTrue(app.textViews["terminal.composer.field"].waitForExistence(timeout: 15),
                      "the tab's terminal page\n\(app.debugDescription)")
        shot(app, "tab-open")
    }

    /// Chief's card zooms back into the Chief screen.
    @MainActor
    func testChiefCardGoesBackToChief() {
        let app = launch(tabs: 6)
        zoomOut(app)
        let chief = app.buttons["Chief, tab"]
        XCTAssertTrue(chief.waitForExistence(timeout: 10))
        chief.tap()
        XCTAssertTrue(app.buttons["chief.tabs"].waitForExistence(timeout: 10), "back on the Chief screen\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["chief.workspace"].exists, "Chief's workspace is gone")
        shot(app, "back-to-chief")
    }

    /// Nothing open on the Mac: the grid holds Chief's card alone.
    @MainActor
    func testEmptyGridHasChiefOnly() {
        let app = launch(tabs: 0)
        zoomOut(app)
        XCTAssertTrue(app.buttons["Chief, tab"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["cargo test -p acpmux, tab"].exists)
        // Chief can't be closed from the grid: its card has no close button.
        XCTAssertFalse(app.buttons.matching(identifier: "xmark").firstMatch.exists, "Chief's card draws no close button")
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
    private func zoomOut(_ app: XCUIApplication) {
        let button = app.buttons["chief.tabs"]
        XCTAssertTrue(button.waitForExistence(timeout: 30), "the zoom-out button\n\(app.debugDescription)")
        shot(app, "chief")
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chief.workspace"].waitForExistence(timeout: 10), "Chief's workspace")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "chief-tabs-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
