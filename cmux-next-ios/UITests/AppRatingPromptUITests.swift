// test-category: guard why=verifies the inline App Store rating prompt renders cleanly in light/dark/AX5 and transitions cleanly on Rate, Not now, Already rated, and live completion
import XCTest

/// End-to-end UI verification for the inline App Store rating prompt (`AppRatingPromptCard`):
/// - Captures light and dark screenshots at both default Dynamic Type and AX5 (`UICTContentSizeCategoryAccessibilityXXXL`).
/// - Verifies tapping "Rate cmux" transitions smoothly into the "Thanks for rating cmux" confirmation.
/// - Verifies tapping "Not now" and "Already rated" dismiss the inline card cleanly without affecting the transcript.
/// - Runs `motion-rating-prompt` so a live streaming GUI response completes and reveals the inline card on video.
final class AppRatingPromptUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    private func launch(_ scenario: String, size: String = "default", look: String = "light") -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchArguments = [
            "-cmux-mobile-agent-chat-gallery", scenario,
            "-cmux-mobile-gallery-appearance", look,
            "-cmux-mobile-mock-review-prompt",
        ]
        if size == "ax5" {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        let ready = app.otherElements["chatGallery.ready.\(scenario)"]
        XCTAssertTrue(ready.waitForExistence(timeout: 20), "\(scenario) (\(size), \(look)) did not become ready")
        return app
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testInlineRatingCardVisualMatrixAndInteractions() {
        // 1. Capture Light & Dark at Default and AX5 text sizes, and verify tapping "Rate cmux".
        for size in ["default", "ax5"] {
            for look in ["light", "dark"] {
                let app = launch("rating-prompt", size: size, look: look)
                let card = app.otherElements["agentChat.ratingPrompt"]
                XCTAssertTrue(card.waitForExistence(timeout: 10), "Rating card missing in \(size)/\(look)")
                let rateButton = app.buttons["agentChat.ratingPrompt.rate"]
                let notNowButton = app.buttons["agentChat.ratingPrompt.notNow"]
                let alreadyRatedButton = app.buttons["agentChat.ratingPrompt.alreadyRated"]
                XCTAssertTrue(rateButton.exists, "Rate button missing in \(size)/\(look)")
                XCTAssertTrue(notNowButton.exists, "Not now button missing in \(size)/\(look)")
                XCTAssertTrue(alreadyRatedButton.exists, "Already rated button missing in \(size)/\(look)")

                shot(app, "rating__asking__\(size)__\(look)")

                if size == "default" {
                    rateButton.tap()
                    let thanked = app.staticTexts["agentChat.ratingPrompt.thanked"]
                    XCTAssertTrue(thanked.waitForExistence(timeout: 5), "Thanked state did not appear in \(look)")
                    shot(app, "rating__thanked__\(size)__\(look)")
                }
                app.terminate()
            }
        }

        // 2. Verify "Not now" dismisses cleanly.
        do {
            let app = launch("rating-prompt", size: "default", look: "dark")
            let card = app.otherElements["agentChat.ratingPrompt"]
            XCTAssertTrue(card.waitForExistence(timeout: 10))
            app.buttons["agentChat.ratingPrompt.notNow"].tap()
            XCTAssertTrue(card.waitForNonExistence(timeout: 5), "Card should dismiss on Not now")
            shot(app, "rating__dismissed_not_now__default__dark")
            app.terminate()
        }

        // 3. Verify "Already rated" dismisses cleanly.
        do {
            let app = launch("rating-prompt", size: "default", look: "light")
            let card = app.otherElements["agentChat.ratingPrompt"]
            XCTAssertTrue(card.waitForExistence(timeout: 10))
            app.buttons["agentChat.ratingPrompt.alreadyRated"].tap()
            XCTAssertTrue(card.waitForNonExistence(timeout: 5), "Card should dismiss on Already rated")
            shot(app, "rating__dismissed_already_rated__default__light")
            app.terminate()
        }
    }

    @MainActor
    func testLiveResponseCompletesAndRevealsRatingPrompt() {
        let app = launch("motion-rating-prompt", size: "default", look: "dark")
        shot(app, "rating__live_streaming__dark")

        let card = app.otherElements["agentChat.ratingPrompt"]
        XCTAssertTrue(card.waitForExistence(timeout: 20), "Inline rating prompt did not appear after live response finished")
        Thread.sleep(forTimeInterval: 0.6)
        shot(app, "rating__live_revealed__dark")

        // Tap "Rate cmux" live on video so the recording shows the smooth morph to thanked
        // and the automatic gentle collapse 2.4 s later.
        let rateButton = app.buttons["agentChat.ratingPrompt.rate"]
        XCTAssertTrue(rateButton.exists)
        rateButton.tap()
        let thanked = app.staticTexts["agentChat.ratingPrompt.thanked"]
        XCTAssertTrue(thanked.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.6)
        shot(app, "rating__live_thanked__dark")

        // Verify the confirmation smoothly collapses away on its own after the hold window.
        XCTAssertTrue(card.waitForNonExistence(timeout: 6), "Thanked card should gently auto-collapse after hold duration")
        Thread.sleep(forTimeInterval: 0.5)
        shot(app, "rating__live_collapsed__dark")
        app.terminate()
    }
}
