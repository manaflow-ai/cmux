import XCTest

/// The app's main paths, on sample data (`-cmux-fixture`): what the three tabs are, what a tap
/// opens, and when the tab bar shows. These hold the shell's rules in place while screens change.
@MainActor
final class AppFlowTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String, _ more: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-fixture", scenario] + more
        app.launch()
        return app
    }

    private func rows(_ app: XCUIApplication, _ prefix: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
    }

    func testTabsAreChiefsWorkspacesSettings() {
        let app = launch("populated")
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.buttons["Chiefs"].waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["Workspaces"].exists)
        XCTAssertTrue(bar.buttons["Settings"].exists)
        XCTAssertEqual(bar.buttons.count, 3)
        XCTAssertFalse(bar.buttons["Feed"].exists)
        XCTAssertFalse(bar.buttons["Home"].exists)
    }

    func testSignedOutShowsWelcomeAndNoTabs() {
        let app = launch("signedOut")
        XCTAssertTrue(app.buttons["Continue with email"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
    }

    func testChiefOpensItsConversationOverTheTabBar() {
        let app = launch("populated")
        let row = rows(app, "home.row.").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.buttons["Chiefs"].waitForNonExistence(timeout: 5), "a conversation takes the whole screen")
        // Swipe back from the left edge: the system's gesture, and the tab bar returns.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
        XCTAssertTrue(bar.buttons["Chiefs"].waitForExistence(timeout: 5))
    }

    func testWorkspaceOpensItsTabsOverTheTabBar() {
        let app = launch("populated", "-cmux-tab", "workspaces")
        let row = rows(app, "workspace.row.").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(rows(app, "workspace.ws-").firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.firstMatch.buttons["Workspaces"].waitForNonExistence(timeout: 5))
    }

    func testAPageOpenedAtLaunchHidesTheTabBar() {
        // The case SwiftUI alone gets wrong: a tab selected and pushed on in one update.
        let app = launch("populated", "-cmux-open", "workspace")
        XCTAssertTrue(rows(app, "workspace.ws-").firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.firstMatch.buttons["Workspaces"].exists)
    }

    func testEmptyAccountSaysSoOnBothLists() {
        let app = launch("empty")
        XCTAssertTrue(app.staticTexts["No Conversations"].waitForExistence(timeout: 10))
        app.tabBars.firstMatch.buttons["Workspaces"].tap()
        XCTAssertTrue(app.staticTexts["Connect your Mac"].waitForExistence(timeout: 10))
    }

    func testSettingsOpensTheDesignSystemAndKeepsTheTabBar() {
        let app = launch("populated", "-cmux-tab", "settings")
        let link = rows(app, "settings.developer.designSystem").firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.navigationBars["Design System"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.firstMatch.buttons["Settings"].exists)
    }

    func testSampleDataIsLabelled() {
        let app = launch("populated")
        XCTAssertTrue(rows(app, "shell.sampleData").firstMatch.waitForExistence(timeout: 10))
    }
}
