import XCTest

/// Leo, 2026-11-23 (paraphrased): why is there no landscape mode; scrolling
/// right on extra wide Ghostty output does nothing, an extra wide table just
/// doesn't work, and the phone needs a way to scroll sideways.
///
/// The read-back of that ask (ask-6045d9eaa3) on the shipped code: the phone
/// is turned to landscape and each step checks one thing, with a screenshot:
///   e. a wide Markdown table in an agent chat scrolls sideways under a left swipe (the chat,
///      pushed on Home, stays portrait).
/// Steps a-c (the terminal tab, its neighbours and the top bar kept landscape)
/// and d (Wide terminal output) went with the terminal's landscape and Wide.
/// "Landscape" is the app's own window: wider than tall. Every step is a
/// plain assertion.
/// Run it with `cmux-next-ios-sim.sh test ui=LandscapeUITests video`.
final class LandscapeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    // MARK: e: a wide Markdown table in an agent chat

    @MainActor
    func testE_WideMarkdownTableScrollsSideways() {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The keyboard closes on send, so nothing has to drag the transcript to put it away.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "disclosure-chat",
                                "-cmuxMobile.settings.dismissKeyboardAfterSend", "YES"]
        app.launch()
        defer { app.terminate() }

        let bar = app.descendants(matching: .any)["agentChat.composer.collapsed"]
        XCTAssertTrue(bar.waitForExistence(timeout: 30), "the agent chat's composer bar\n\(app.debugDescription)")
        bar.tap()
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer opens\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)],
                                 timeout: 2)
        }
        // The mock agent answers "wide table" with a twelve-column table (MockScript.wideTableAnswer).
        field.typeText("Show me a wide table of the dialer runs")
        app.buttons["Send"].firstMatch.tap()
        let first = app.staticTexts["mac-studio"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 30), "the table's cells arrive\n\(app.debugDescription)")
        _ = app.buttons["Stop"].firstMatch.waitForNonExistence(timeout: 20)
        // No swipeDown here: a drag down on the transcript scrolls it back to older messages
        // (step 224a96b3 landed on the subagent table), and the list drops the off-screen
        // table's cells from the tree, so its header was never found.
        settle(0.5)
        // An agent chat pushed on Home stays portrait (only terminal pages turn with the phone):
        // the table is read back sideways in portrait, where it is wider than the screen too.
        print("LANDSCAPE e size=\(size(app))")

        let header = app.staticTexts["Run"].firstMatch
        let end = app.staticTexts["END-COLUMN"].firstMatch
        // The turn may leave the list above its end: back to the newest message.
        let jump = app.buttons["Jump to bottom"].firstMatch
        if !header.waitForExistence(timeout: 3), jump.exists { jump.tap(); settle(1.0) }
        XCTAssertTrue(header.waitForExistence(timeout: 10), "the table's first header\n\(app.debugDescription)")
        if !header.isHittable, jump.exists { jump.tap(); settle(1.0) }
        let width = app.windows.firstMatch.frame.width
        let headerBefore = header.frame
        let endBefore = end.exists ? end.frame : .null
        attach(app, "e1-wide-table-before-swipe")
        print("LANDSCAPE e before header=\(headerBefore) end=\(endBefore) window=\(width)")
        XCTAssertGreaterThan(endBefore.maxX, width, "the table is wider than the screen: its last column ends at \(endBefore.maxX), the window is \(width) wide")

        // Swipe left along the table's header row.
        let rowY = headerBefore.midY
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<3 {
            origin.withOffset(CGVector(dx: width * 0.85, dy: rowY))
                .press(forDuration: 0.02, thenDragTo: origin.withOffset(CGVector(dx: width * 0.10, dy: rowY + 4)),
                       withVelocity: XCUIGestureVelocity(1200), thenHoldForDuration: 0.1)
            settle(0.6)
            if end.exists, end.frame.maxX <= width { break }
        }
        let headerAfter = header.frame
        let endAfter = end.exists ? end.frame : .null
        attach(app, "e2-wide-table-after-swipe")
        print("LANDSCAPE e after header=\(headerAfter) end=\(endAfter)")
        XCTAssertLessThan(headerAfter.minX, headerBefore.minX - 40,
                          "a left swipe scrolls the table sideways: its first header moved from \(headerBefore.minX) to \(headerAfter.minX)")
        XCTAssertLessThan(endAfter.minX, endBefore.minX - 40,
                          "the last column comes in from the right: from \(endBefore.minX) to \(endAfter.minX)")
    }

    // MARK: Driving

    @MainActor
    private func isLandscape(_ app: XCUIApplication) -> Bool {
        let frame = app.windows.firstMatch.frame
        return frame.width > frame.height
    }

    @MainActor
    private func size(_ app: XCUIApplication) -> String {
        let frame = app.windows.firstMatch.frame
        return "\(Int(frame.width))x\(Int(frame.height))"
    }

    @MainActor
    private func settle(_ seconds: Double) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "\(name)-\(size(app))"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
