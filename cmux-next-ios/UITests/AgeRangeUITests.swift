import XCTest

/// The age range iOS shares (docs/AGE-RANGE.md), with the `age.signal` developer switch standing in for iOS: a range
/// under 18 closes the app and signs out; 18 or older, declined, unknown, an error and no law change nothing.
final class AgeRangeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    private func launch(_ signal: String, look: String = "light", extra: [String] = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-devswitch.age.signal", signal,
                                "-cmuxMobile.settings.appearance", look] + extra
        app.launch()
        return app
    }

    @MainActor
    private func assertClosed(_ signal: String, look: String) {
        let app = launch(signal, look: look)
        let again = app.buttons["age.check-again"]
        XCTAssertTrue(again.waitForExistence(timeout: 30), "\(signal) closes the app\n\(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["You need to be 18 to use cmux"].exists)
        XCTAssertTrue(app.links["Terms of Service"].firstMatch.exists)
        // Civil Code 1798.501(d)(1)(B): the app may not prompt the person to change their age information.
        let prompts = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Settings' OR label CONTAINS[c] 'Personal Information'"))
        XCTAssertEqual(prompts.count, 0, "nothing says where to change the range")
        XCTAssertFalse(app.shellMarker.exists, "nothing of the app is behind it")
        capture(app, "age-\(signal)-\(look)")
        again.tap()
        XCTAssertTrue(app.staticTexts["age.still"].waitForExistence(timeout: 5), "Check Again says nothing changed")
        XCTAssertTrue(again.isHittable)
        capture(app, "age-\(signal)-\(look)-checked-again")
        app.terminate()
    }

    @MainActor
    private func assertOpen(_ signal: String, look: String) {
        let app = launch(signal, look: look)
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 30), "\(signal) opens the app\n\(app.debugDescription)")
        // The gate answers right after launch: a late close would show here.
        XCTAssertFalse(app.buttons["age.check-again"].waitForExistence(timeout: 2), "\(signal) keeps the app open")
        capture(app, "age-\(signal)-\(look)")
        app.terminate()
    }

    @MainActor func testUnder18RangesCloseTheAppLight() { for s in ["under-13", "13-15", "16-17"] { assertClosed(s, look: "light") } }
    @MainActor func testUnder18RangesCloseTheAppDark() { for s in ["under-13", "13-15", "16-17"] { assertClosed(s, look: "dark") } }

    @MainActor func testEveryOtherAnswerOpensTheAppLight() {
        for s in ["not-eligible", "18-plus", "declined", "unknown", "error"] { assertOpen(s, look: "light") }
    }
    @MainActor func testEveryOtherAnswerOpensTheAppDark() {
        for s in ["not-eligible", "18-plus", "declined", "unknown", "error"] { assertOpen(s, look: "dark") }
    }

    /// Accessibility text and right to left, for the review's screenshots.
    @MainActor
    func testClosedAtLargeTextAndInArabic() {
        var app = launch("13-15", extra: ["-AppleLanguages", "(en)", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        XCTAssertTrue(app.buttons["age.check-again"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.buttons["age.check-again"].isHittable, "the button stays on screen at accessibility sizes")
        capture(app, "age-closed-ax-xl")
        app.terminate()
        app = launch("13-15", extra: ["-AppleLanguages", "(ar)", "-AppleLocale", "ar_SA"])
        XCTAssertTrue(app.buttons["age.check-again"].waitForExistence(timeout: 30))
        XCTAssertEqual(app.buttons["age.check-again"].label, "التحقق مجددًا")
        capture(app, "age-closed-arabic")
        app.terminate()
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
