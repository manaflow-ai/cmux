import XCTest

/// A stopped turn folds under "Stopped after …", not "You stopped after …": the phone's turn result
/// does not say who stopped it, and acpmux or a capacity wait ends turns too (Leo: "this wasn't an
/// i stopped case though"). The screenshot it attaches is the PR's visual diff of that line.
final class AgentStoppedTurnUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testStoppedTurnSaysStoppedAfter() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The mock turn stays open, with no output, until it is stopped.
        app.launchEnvironment["CMUX_MOBILE_LIST_HOLD_TURN"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "disclosure-chat"]
        app.launch()
        defer { app.terminate() }

        let bar = app.buttons["agentChat.composer.collapsed"]
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the composer bar is shown\n\(app.debugDescription)")
        bar.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer opens\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        field.typeText("Summarize the transport layer")
        app.buttons["Send"].firstMatch.tap()

        let stop = app.buttons["Stop"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 15), "the running turn offers Stop\n\(app.debugDescription)")
        sleep(2)
        attach(app, "0-running")
        stop.tap()

        let stopped = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Stopped after")).firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 15), "the stopped turn folds under Stopped after\n\(app.debugDescription)")
        let mine = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "You stopped")).firstMatch
        XCTAssertFalse(mine.exists, "the line does not say the person stopped it")
        // The keyboard down, so the line is in view.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
        sleep(1)
        attach(app, "1-stopped-after")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
