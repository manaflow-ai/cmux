import XCTest

/// The user, 2026-11-10: reopening a Chief conversation, the earlier composer
/// text "takes a second to come back instead of instant", and the keyboard
/// "weirdly unfocuses at random times like when I return from background".
/// Opens the mock Chief (the Chief tab's root), types, goes to another tab and
/// back to Chief: the text is in the field the moment the field shows again. Then with the keyboard up, sends
/// the app to the background and brings it back: the field still has the
/// keyboard. Before, the text filled in after the push settled, and a
/// foreground return could leave the field without its keyboard.
final class ChiefComposerContinuityUITests: XCTestCase {
    private let draft = "Draft kept across visits"

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheDraftIsBackAtOnceOnReopen() throws {
        let app = launch()
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        field.tap()
        field.typeText(draft)
        attach(app, "1-typed")

        // The Chief tab's root has no Back: away to Workspaces, then back to Chief. The keyboard covers
        // the tab bar: it goes down first, as a person puts it away (a tap in the transcript's side
        // margin, clear of every bubble, else a drag down the transcript).
        let keyboard = app.keyboards.firstMatch
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.32)).tap()
        if !keyboard.waitForNonExistence(timeout: 3) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.3))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.015, dy: 0.9)))
        }
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "the keyboard went down\n\(app.debugDescription)")
        let workspaces = app.tabBars.buttons["Workspaces"]
        XCTAssertTrue(workspaces.waitForExistence(timeout: 10), "the tab bar at the Chief root\n\(app.debugDescription)")
        workspaces.tap()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: workspaces)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed, "on Workspaces\n\(app.debugDescription)")
        attach(app, "2-away")
        app.tabBars.buttons["Chief"].tap()

        // The first moment the field shows again, it already holds the text.
        let reopened = app.textViews["conversation.composer.text"]
        XCTAssertTrue(reopened.waitForExistence(timeout: 10), "reopened composer\n\(app.debugDescription)")
        attach(app, "3-reopen-immediate")
        XCTAssertEqual(reopened.value as? String, draft, "the draft is in the field as the screen opens")
    }

    @MainActor
    func testTheKeyboardStaysAfterTheBackground() throws {
        let app = launch()
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        field.tap()
        field.typeText("Hello")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "keyboard up")
        attach(app, "1-keyboard")

        for trip in 1...3 {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "in the background (trip \(trip))")
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in front (trip \(trip))")
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5),
                          "the keyboard is back after trip \(trip)\n\(app.debugDescription)")
            attach(app, "2-back-\(trip)")
            // Still typing into the same field: focus, not only a keyboard.
            app.keyboards.firstMatch.keys["a"].tap()
        }
        XCTAssertEqual(field.value as? String, "Helloaaa", "every return kept typing into the field")
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "chief-open"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
