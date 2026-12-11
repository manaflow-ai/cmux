import XCTest

/// "@" in the agent chat composer is plain text. The composer used to open a list of the session's
/// files over the card on "@" and rewrite the word into a path on a pick; that picker is gone. This
/// drives the DEBUG agent chat gallery's `composer-at-text` state (the shipping composer, a mock
/// agent whose session read three files, so the old list had rows to show), types "@" and a word as
/// a person would, checks no file list appears and the field keeps what was typed, then sends it and
/// checks the message goes as typed. In light and in dark.
final class AgentChatAtSignPlainTextUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAtSignStaysPlainTextLight() {
        typeAtSignAndSend(appearance: "light")
    }

    @MainActor
    func testAtSignStaysPlainTextDark() {
        typeAtSignAndSend(appearance: "dark")
    }

    @MainActor
    private func typeAtSignAndSend(appearance: String) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-cmux-mobile-agent-chat-gallery", "composer-at-text",
            "-cmux-mobile-gallery-appearance", appearance,
        ]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.composer-at-text"].waitForExistence(timeout: 30),
                      "the gallery's composer-at-text state never became ready")
        let field = app.textViews["chat.composer.field"].firstMatch
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            if field.exists {
                field.tap()
            } else {
                let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
                XCTAssertTrue(capsule.waitForExistence(timeout: 10), "no composer capsule or field to tap")
                capsule.tap()
            }
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the composer never took the keyboard")
        dismissKeyboardIntro(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "no composer field")

        // The old picker's rows were buttons labelled "Mention <path>".
        let fileRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Mention ")).firstMatch

        app.typeText("check @")
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "check @"), object: field)], timeout: 15)
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "at-plain-\(appearance)__1-at")
        XCTAssertFalse(fileRow.exists, "\"@\" opened a file list over the composer")

        app.typeText("Link")
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "check @Link"), object: field)], timeout: 15)
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "at-plain-\(appearance)__2-typed")
        XCTAssertFalse(fileRow.exists, "\"@Link\" opened a file list over the composer")
        XCTAssertEqual(field.value as? String, "check @Link", "the field changed what was typed")

        // Sent as typed: the message shows "check @Link", not a rewritten path.
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 5) && send.isHittable, "no Send button")
        send.tap()
        let sent = app.staticTexts.matching(NSPredicate(format: "label == %@", "check @Link")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15), "the message did not go as typed")
        Thread.sleep(forTimeInterval: 1)
        shot(app, "at-plain-\(appearance)__3-sent")
    }

    /// A new simulator's first keyboard shows the system's slide-to-type introduction over the
    /// app; it is not the app's, so it is dismissed first.
    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                Thread.sleep(forTimeInterval: 0.8)
                return
            }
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
