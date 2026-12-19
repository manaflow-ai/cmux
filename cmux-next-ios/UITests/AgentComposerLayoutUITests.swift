import XCTest

/// The draft keeps the same line breaks while editing and after an interactive
/// dismissal. Test the shipping views with stable gallery content.
final class AgentComposerLayoutUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ scene: String, look: String, large: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-cmux-mobile-agent-chat-gallery", scene,
                               "-cmux-mobile-gallery-appearance", look]
        if large {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        let ready = app.descendants(matching: .any)["chatGallery.ready.\(scene)"]
        XCTAssertTrue(ready.waitForExistence(timeout: 30))
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "agent-composer-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func checkControls(_ app: XCUIApplication) {
        let actions = ["add", "model", "send"].map { app.buttons["agentChat.composer.\($0)"].firstMatch }
        var frames: [CGRect] = []
        for action in actions {
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertTrue(action.isHittable, action.identifier)
            let frame = action.frame
            XCTAssertGreaterThanOrEqual(frame.width, 43.5, action.identifier)
            XCTAssertGreaterThanOrEqual(frame.height, 43.5, action.identifier)
            XCTAssertTrue(app.frame.contains(frame), "\(action.identifier) \(frame) in \(app.frame)")
            for prior in frames {
                XCTAssertFalse(frame.insetBy(dx: 1, dy: 1).intersects(prior), "\(frame) overlaps \(prior)")
            }
            frames.append(frame)
        }
    }

    @MainActor
    func testTapAboveTextAndDismissKeyboardKeepsDraftWidth() {
        let app = launch("composer-draft", look: "light")
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        checkControls(app)
        let initial = field.frame
        let draft = field.value as? String
        XCTAssertFalse(draft?.isEmpty ?? true)
        capture(app, "light-draft")
        // The top inset also belongs to the editor.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        checkControls(app)
        XCTAssertEqual(field.frame.width, initial.width, accuracy: 1)
        XCTAssertEqual(field.frame.height, initial.height, accuracy: 1)
        XCTAssertEqual(field.value as? String, draft)
        capture(app, "light-editing")

        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.99))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 10))
        XCTAssertEqual(field.frame.width, initial.width, accuracy: 1)
        XCTAssertEqual(field.value as? String, draft)
        capture(app, "light-dismissed")
    }

    @MainActor
    func testLargeAttachmentActionsAreDistinctAndKeepText() throws {
        let app = launch("composer-attachments", look: "dark", large: true)
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let draft = field.value as? String
        checkControls(app)
        let remove = app.buttons.matching(NSPredicate(format: "label == %@", "Remove attachment"))
        XCTAssertEqual(remove.count, 2)
        let first = remove.element(boundBy: 0)
        let second = remove.element(boundBy: 1)
        let name = try XCTUnwrap(first.value as? String)
        XCTAssertFalse(name.isEmpty)
        XCTAssertNotEqual(name, second.value as? String)
        capture(app, "dark-ax5-files")
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        checkControls(app)
        XCTAssertTrue(first.isHittable)
        XCTAssertTrue(second.isHittable)
        XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY + 1)
        capture(app, "dark-ax5-files-editing")
        first.tap()
        let removed = remove.matching(NSPredicate(format: "value == %@", name)).firstMatch
        XCTAssertTrue(removed.waitForNonExistence(timeout: 5))
        XCTAssertEqual(remove.count, 1)
        XCTAssertNotEqual(remove.firstMatch.value as? String, name)
        XCTAssertTrue(keyboard.exists)
        XCTAssertEqual(field.value as? String, draft)
        capture(app, "dark-ax5-file")
    }

    @MainActor
    func testAddCommandKeepsTheDraftAndReturnsToTyping() throws {
        let app = launch("composer-draft", look: "dark")
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let draft = try XCTUnwrap(field.value as? String)
        app.buttons["agentChat.composer.add"].firstMatch.tap()
        let commands = app.buttons["Commands"].firstMatch
        XCTAssertTrue(commands.waitForExistence(timeout: 5))
        capture(app, "dark-add-menu")
        commands.tap()
        let review = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "/review")).firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        capture(app, "dark-commands")
        review.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, "/review " + draft)
        capture(app, "dark-command-draft")
        app.typeText(" More.")
        XCTAssertEqual(field.value as? String, "/review " + draft + " More.")
    }

    @MainActor
    func testContextDetailsAndFollowUpMenuLeaveTheDraftAlone() throws {
        let app = launch("queue-draft", look: "light")
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let draft = try XCTUnwrap(field.value as? String)
        let meter = app.buttons["Context used"].firstMatch
        XCTAssertTrue(meter.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(meter.frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(meter.frame.height, 43.5)
        meter.tap()
        let detail = app.staticTexts["Context window"].firstMatch
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        capture(app, "light-context-details")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        let send = app.buttons["agentChat.composer.send"].firstMatch
        send.press(forDuration: 0.8)
        for prefix in ["Queue", "Steer Now"] {
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), prefix)
        }
        capture(app, "light-follow-up-options")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
        XCTAssertEqual(field.value as? String, draft)
    }
}
