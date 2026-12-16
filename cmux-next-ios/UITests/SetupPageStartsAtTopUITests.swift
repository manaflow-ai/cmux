import XCTest

/// A setup page taller than the screen opens at its top. At accessibility text sizes the
/// Notifications page opened mid-content instead: its notification art and the top of its title
/// were cut off above, its last lines below, and a swipe down was needed to see what the page
/// was about. Swiping down on a page that opens at its top moves nothing.
final class SetupPageStartsAtTopUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testNotificationsPageOpensAtItsTopAtAccessibilitySizes() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                "-cmux-mobile-setup-step", "notifications",
                                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        defer { app.terminate() }
        let title = app.staticTexts["See what needs you, as it happens"]
        XCTAssertTrue(title.waitForExistence(timeout: 20), "notifications page\n\(app.debugDescription)")
        // The art and title rise in; let them settle before measuring.
        let settled = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        let opened = title.frame
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "setup-notifications-ax-opened"
        attachment.lifetime = .keepAlways
        add(attachment)

        app.scrollViews.firstMatch.swipeDown()
        let after = title.frame
        XCTAssertEqual(after.minY, opened.minY, accuracy: 1,
                       "the page opened scrolled into its content: a swipe down moved its title from \(opened.minY) to \(after.minY)\n\(app.debugDescription)")
    }
}
