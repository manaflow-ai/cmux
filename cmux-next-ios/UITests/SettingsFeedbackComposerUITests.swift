import XCTest

/// The inline Settings feedback composer across its empty, typing, multiline, sending, sent and
/// error states. The demo transport is DEBUG-only and never sends a real report.
final class SettingsFeedbackComposerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testDarkEmptyTypingAndMultiline() { walkTyping(appearance: "dark") }
    @MainActor func testLightEmptyTypingAndMultiline() { walkTyping(appearance: "light") }
    @MainActor func testLightSendingAndSent() { walkSend(appearance: "light", demo: "success") }
    @MainActor func testDarkSendingAndError() { walkSend(appearance: "dark", demo: "error") }

    @MainActor
    private func walkTyping(appearance: String) {
        let app = launch(appearance: appearance)
        let field = feedbackField(in: app)
        let send = app.buttons["settings.feedback.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        XCTAssertFalse(send.isEnabled, "empty feedback must not be sendable")
        shot(app, "feedback-\(appearance)-empty")

        field.tap()
        field.typeText("The first line")
        shot(app, "feedback-\(appearance)-typing")
        field.typeText("\nThe second line\nThe third line")
        shot(app, "feedback-\(appearance)-multiline")
        app.terminate()
    }

    @MainActor
    private func walkSend(appearance: String, demo: String) {
        let app = launch(appearance: appearance, demo: demo)
        let field = feedbackField(in: app)
        field.tap()
        field.typeText("A reproducible feedback report")
        let send = app.buttons["settings.feedback.send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10) && send.isEnabled)
        send.tap()
        pause(0.08)
        shot(app, "feedback-\(appearance)-sending")

        let status = app.descendants(matching: .any)["settings.feedback.status"].firstMatch
        let error = app.descendants(matching: .any)["settings.feedback.error"].firstMatch
        if demo == "success" {
            XCTAssertTrue(status.waitForExistence(timeout: 5))
            XCTAssertTrue(status.label.contains("Feedback sent"), app.debugDescription)
            shot(app, "feedback-\(appearance)-sent")
        } else {
            XCTAssertTrue(error.waitForExistence(timeout: 5))
            shot(app, "feedback-\(appearance)-error")
        }
        app.terminate()
    }

    @MainActor
    private func launch(appearance: String, demo: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let demo { app.launchEnvironment["CMUX_MOBILE_FEEDBACK_DEMO"] = demo }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func feedbackField(in app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["settings.feedback.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 30), "feedback field missing\n\(app.debugDescription)")
        let list = app.collectionViews.firstMatch
        for _ in 0..<8 where !field.isHittable { list.swipeUp(velocity: .slow); pause(0.2) }
        XCTAssertTrue(field.isHittable, "feedback field is not visible\n\(app.debugDescription)")
        return field
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
