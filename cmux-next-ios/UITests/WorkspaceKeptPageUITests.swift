import XCTest

/// A workspace page is kept built over the Workspaces list instead of pushed (`KeptPageControl`):
/// shown again it only slides in. What a push gave it must still work:
///
/// 0. The list under the page is out of reach, and the page's strip takes a tap.
/// 1. Back goes to the list, its bar and tab bar back, the page off screen and out of VoiceOver's
///    reach.
/// 2. The row opens the same page again, where it was left (its composer's draft still in it).
/// 3. A back swipe from the left edge let go early springs back: the page stays.
/// 4. A back swipe all the way goes to the list; the row opens the page again.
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
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "its chat's composer is up")
        // The list under the page is out of reach (VoiceOver, hit points), its UIKit views too: its bar,
        // under the page's strip, took the strip's chips' hit points (ChatOpenStillUITests).
        XCTAssertFalse(app.buttons["workspace.row.ws-cmux"].exists, "the list's rows under the page")
        let chip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 5) && chip.isHittable, "the strip's chip takes a tap\n\(app.debugDescription)")

        // A draft the kept page must still hold when it shows again.
        field.tap()
        app.typeText("kept")

        // 1. Back.
        let back = app.buttons["workspace.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), "the page's Back")
        back.tap()
        let list = app.navigationBars["Workspaces"]
        XCTAssertTrue(list.waitForExistence(timeout: 5), "Back shows the list")
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 5), "and the tab bar")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "no keyboard over the list")
        pause(0.8)
        XCTAssertFalse(page.exists, "the kept page is out of reach off screen")

        // 2. The same page again, as it was left.
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 3), "the row shows the page again")
        XCTAssertFalse(list.exists, "over the list")
        XCTAssertFalse(row.exists, "the list's rows are out of reach again")
        let again = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        XCTAssertTrue(again.waitForExistence(timeout: 3))
        XCTAssertTrue(((again.value as? String) ?? "").contains("kept"), "its draft is still in its composer: \(String(describing: again.value))")

        // 3. A back swipe let go a quarter of the way: the page stays.
        let y = app.windows.firstMatch.frame.height * 0.45
        edgeSwipe(app, y: y, commit: false)
        pause(1.2)
        XCTAssertTrue(page.exists && !list.exists, "a cancelled back swipe leaves the page up")

        // 4. All the way: the list; the row opens the page again.
        edgeSwipe(app, y: y, commit: true)
        XCTAssertTrue(list.waitForExistence(timeout: 5), "a back swipe all the way shows the list")
        pause(0.8)
        XCTAssertFalse(page.exists)
        row.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 3), "and the row the page again")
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

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
