import XCTest

/// A controlled transport exercises the UI without sending a report to support.
final class SettingsFeedbackComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testLightDraftAndSending() { walk(appearance: "light", outcome: "sending") }
    @MainActor func testDarkDraftAndSending() { walk(appearance: "dark", outcome: "sending") }
    @MainActor func testLightSent() { walk(appearance: "light", outcome: "success") }
    @MainActor func testDarkSent() { walk(appearance: "dark", outcome: "success") }
    @MainActor func testLightError() { walk(appearance: "light", outcome: "error") }
    @MainActor func testDarkError() { walk(appearance: "dark", outcome: "error") }

    @MainActor
    private func walk(appearance: String, outcome: String) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FEEDBACK_DEMO"] = outcome
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup(appearTimeout: 1)
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30))
        let field = app.textViews["settings.feedback.field"].firstMatch
        let send = app.buttons["settings.feedback.send"].firstMatch
        let status = app.staticTexts["settings.feedback.status"].firstMatch
        // A List may not create its lower rows until the first scroll.
        for _ in 0..<5 {
            if field.exists && field.isHittable && status.exists && status.isHittable { break }
            app.swipeUp(velocity: 950)
        }
        XCTAssertTrue(field.isHittable && send.isHittable, app.debugDescription)
        XCTAssertFalse(send.isEnabled)
        if outcome == "sending" { shot(app, "feedback-\(appearance)-empty") }
        // Cover both the text itself and the padding above the first line.
        let keyboard = app.keyboards.firstMatch
        if outcome == "sending" {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
                .withOffset(CGVector(dx: 0, dy: -4)).tap()
        } else {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
        let first = "I use cmux on my commute."
        field.typeText(first)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        if outcome == "sending" {
            shot(app, "feedback-\(appearance)-typing")
            let height = field.frame.height
            field.typeText("\nCould I pin a workspace?\nThat would save a few taps.")
            XCTAssertGreaterThan(field.frame.height, height)
            shot(app, "feedback-\(appearance)-multiline")
        }
        XCTAssertTrue(send.isHittable, "The keyboard must leave the arrow in reach.")
        XCTAssertLessThanOrEqual(send.frame.maxY, keyboard.frame.minY)
        send.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        switch outcome {
        case "success":
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Feedback sent. Thanks for helping improve cmux.", timeout: 10))
            XCTAssertFalse(send.isEnabled)
            XCTAssertFalse((field.value as? String ?? "").contains(first))
            shot(app, "feedback-\(appearance)-sent")
        case "error":
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Couldn’t send feedback. Check your connection and try again.", timeout: 10))
            XCTAssertEqual(field.value as? String, first)
            XCTAssertTrue(send.isEnabled)
            shot(app, "feedback-\(appearance)-error")
        default:
            XCTAssertTrue(status.wait(for: \.label, toEqual: "Sending…", timeout: 10))
            XCTAssertFalse(send.isEnabled)
            shot(app, "feedback-\(appearance)-sending")
        }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
