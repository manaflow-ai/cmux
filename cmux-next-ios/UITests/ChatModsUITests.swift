import XCTest

/// Session Info on the shipping chat screen, with a gallery session in place of a live harness.
final class ChatModsUITests: XCTestCase {
    @MainActor
    func testChatPluginsExpandAndCollapse() {
        continueAfterFailure = false
        for look in ["light", "dark"] {
            let app = openInfo("answer-short", look: look)
            let disclosure = app.descendants(matching: .any)["chat.info.plugins"].firstMatch
            XCTAssertTrue(disclosure.waitForExistence(timeout: 10))
            let first = app.staticTexts["token-weather"].firstMatch
            XCTAssertFalse(first.exists)
            capture(app, "mods-closed-\(look)")
            disclosure.tap()
            XCTAssertTrue(first.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts["review-notes"].firstMatch.exists)
            XCTAssertTrue(app.staticTexts["color-preview"].firstMatch.exists)
            capture(app, "mods-open-\(look)")
            disclosure.tap()
            XCTAssertTrue(first.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    @MainActor
    func testChatWithoutPluginsOmitsTheDisclosure() {
        continueAfterFailure = false
        let app = openInfo("answer-codex", look: "light")
        XCTAssertTrue(app.descendants(matching: .any)["chat.info.name"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["chat.info.plugins"].exists)
        capture(app, "mods-empty")
        app.terminate()
    }

    @MainActor
    private func openInfo(_ scenario: String, look: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", scenario, "-cmux-mobile-gallery-appearance", look]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.\(scenario)"].waitForExistence(timeout: 30))
        let title = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Transport switch")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        let info = app.buttons["Session Info"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5))
        info.tap()
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
