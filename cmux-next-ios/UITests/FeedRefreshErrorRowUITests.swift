import XCTest

/// The Feed's refresh error row ("Not connected to your Mac." · Retry · ×): Dismiss is a 44 pt target
/// (it was 28 pt), Retry and Dismiss are separate elements, and Dismiss takes the row away.
final class FeedRefreshErrorRowUITests: XCTestCase {
    @MainActor
    func testDismissIsAFullSizeTargetOfItsOwn() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", "retry-feed"]
        app.launch()
        defer { app.terminate() }

        let retry = app.buttons.matching(identifier: "feed.retry").firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 30), "The Feed shows its refresh error row.\n\(app.debugDescription)")
        // Combined, the row was one button labelled with its message and Retry, and Dismiss had no element.
        XCTAssertEqual(retry.label, "Retry", "Retry is its own element, not the whole row: \(retry.label)")
        let dismiss = app.buttons["Dismiss"].firstMatch
        XCTAssertTrue(dismiss.exists, "Dismiss is its own element.")
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 44, "Dismiss's width: \(dismiss.frame)")
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 44, "Dismiss's height: \(dismiss.frame)")
        dismiss.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 5), "Dismiss takes the error row away.")
    }
}
