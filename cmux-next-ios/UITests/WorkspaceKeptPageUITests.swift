import XCTest

/// The last workspaces' pages stay built between pushes (`KeptPages`): the row pushes the page it
/// was left with, still the system's push, so its bar morphs, its Back and back swipe are UIKit's.
///
/// 1. The system Back goes to the list, its bar and tab bar back, the page gone.
/// 2. The row pushes the same page again, where it was left (its composer's draft still in it),
///    with the system Back in its bar.
/// 3. A back swipe from the left edge let go early springs back: the page stays.
/// 4. A back swipe all the way goes to the list; the row pushes the page again.
///
///     scripts/ios-live/ios-live test test ui=WorkspaceKeptPageUITests
final class WorkspaceKeptPageUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testBackAndBackSwipeKeepThePage() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-agent-idle",
                                "-cmux-mobile-no-restore"]
        app.launch()
        let page = app.descendants(matching: .any)["workspace.ws-cmux"]
        XCTAssertTrue(page.waitForExistence(timeout: 40), "the workspace opened")
        let field = composerField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "its chat's composer is up\n\(app.debugDescription)")

        // A draft the kept page must still hold when it shows again.
        field.tap()
        app.typeText("kept")

        // 1. Back.
        let back = systemBack(app)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "the page's system Back")
        back.tap()
        let list = app.navigationBars["Workspaces"]
        XCTAssertTrue(list.waitForExistence(timeout: 5), "Back shows the list")
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 5), "and the tab bar")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the list")
        pause(0.8)
        XCTAssertFalse(page.exists, "the page is popped")

        // 2. The same page again, as it was left.
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 3), "the row shows the page again")
        XCTAssertTrue(gone(list), "over the list")
        let again = composerField(app)
        XCTAssertTrue(again.waitForExistence(timeout: 5), "the composer again")
        XCTAssertTrue(((again.value as? String) ?? "").contains("kept"), "its draft is still in its composer: \(String(describing: again.value))")
        XCTAssertTrue(systemBack(app).waitForExistence(timeout: 3), "pushed again: the system Back in its bar")

        // 3. A back swipe let go a quarter of the way: the page stays.
        let y = app.windows.firstMatch.frame.height * 0.45
        edgeSwipe(app, y: y, commit: false)
        pause(1.2)
        XCTAssertTrue(page.exists && gone(list), "a cancelled back swipe leaves the page up")

        // 4. All the way: the list; the row opens the page again.
        edgeSwipe(app, y: y, commit: true)
        XCTAssertTrue(list.waitForExistence(timeout: 5), "a back swipe all the way shows the list")
        pause(0.8)
        XCTAssertFalse(page.exists)
        row.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 3), "and the row the page again")
    }

    /// The chat's composer field, opened first when it shows collapsed.
    @MainActor
    private func composerField(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["chat.composer.field"]
        if field.waitForExistence(timeout: 3) { return field }
        let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"]
        if collapsed.waitForExistence(timeout: 30), collapsed.isHittable { collapsed.tap() }
        return field
    }

    /// The navigation bar's Back (the system's: the bar's first button on a pushed page).
    @MainActor
    private func systemBack(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons.element(boundBy: 0)
    }

    @MainActor
    private func edgeSwipe(_ app: XCUIApplication, y: CGFloat, commit: Bool) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let width = app.windows.firstMatch.frame.width
        let start = origin.withOffset(CGVector(dx: 1, dy: y))
        let end = origin.withOffset(CGVector(dx: width * (commit ? 0.9 : 0.25), dy: y))
        if commit {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        } else {
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        }
    }

    private func gone(_ element: XCUIElement) -> Bool {
        XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)],
                       timeout: 3) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
