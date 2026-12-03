import XCTest

/// Move to Cloud / Bring Back Local placements on a phone, drawn by the Chats list's own rows with
/// fixed chats (`-cmux-mobile-recovery-gallery chatmove`): the row states, then each variant's
/// menu open (A the row's long-press menu, B the chat's title menu, C the row's leading swipe).
final class AgentChatMoveCaptureUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-recovery-gallery", "chatmove", "-cmux-mobile-no-restore",
                                "-cmux-mobile-gallery-appearance", "dark"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["recoveryGallery.chatmove"].waitForExistence(timeout: 30), "gallery\n\(app.debugDescription)")
        return app
    }

    @MainActor
    func testChatMovePlacements() throws {
        var app = launch()
        XCTAssertTrue(app.staticTexts["Moving to Cloud…"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Bringing Back…"].exists)
        shot(app, "01-row-states")

        app.descendants(matching: .any)["chatMoveGallery.a.g-local"].press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Move to Cloud"].waitForExistence(timeout: 10), "A menu\n\(app.debugDescription)")
        shot(app, "02-A-row-menu-move")
        app.terminate()

        app = launch()
        app.descendants(matching: .any)["chatMoveGallery.a.g-cloud"].press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Bring Back Local"].waitForExistence(timeout: 10), "A menu cloud\n\(app.debugDescription)")
        shot(app, "03-A-row-menu-bring-back")
        app.terminate()

        app = launch()
        app.descendants(matching: .any)["chatMoveGallery.b.title"].tap()
        XCTAssertTrue(app.buttons["Move to Cloud"].waitForExistence(timeout: 10), "B menu\n\(app.debugDescription)")
        shot(app, "04-B-title-menu")
        app.terminate()

        app = launch()
        app.swipeUp()
        app.descendants(matching: .any)["chatMoveGallery.c.g-third"].swipeRight()
        XCTAssertTrue(app.buttons["Move to Cloud"].waitForExistence(timeout: 10), "C swipe\n\(app.debugDescription)")
        shot(app, "05-C-leading-swipe")
        app.terminate()
    }
}
