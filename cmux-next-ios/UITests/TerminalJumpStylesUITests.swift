import XCTest

/// The terminal's Jump to bottom styles (`devswitch.terminal.jump`): each one in every state, in
/// light and dark, with the screenshots (`jump-LOOK-STYLE-STATE`) as the review set. Every style but
/// the old row leaves the dock, and so the rows, exactly where they were; every style takes the
/// reader back to the newest rows.
final class TerminalJumpStylesUITests: XCTestCase {
    private static let states = ["bottom", "up", "new", "select", "keyboard", "hidden", "back"]

    override func setUp() { continueAfterFailure = false }

    @MainActor func testRowDark() throws { try tour("row", light: false) }
    @MainActor func testCornerDark() throws { try tour("corner", light: false) }
    @MainActor func testKeyDark() throws { try tour("key", light: false) }
    @MainActor func testTabDark() throws { try tour("tab", light: false) }
    @MainActor func testScrollerDark() throws { try tour("scroller", light: false) }
    @MainActor func testFlickDark() throws { try tour("flick", light: false) }
    @MainActor func testRowLight() throws { try tour("row", light: true) }
    @MainActor func testCornerLight() throws { try tour("corner", light: true) }
    @MainActor func testKeyLight() throws { try tour("key", light: true) }
    @MainActor func testTabLight() throws { try tour("tab", light: true) }
    @MainActor func testScrollerLight() throws { try tour("scroller", light: true) }
    @MainActor func testFlickLight() throws { try tour("flick", light: true) }

    /// A real tap on each drawn control returns to the newest rows and hides it.
    @MainActor
    func testATapReturnsToTheNewestRows() throws {
        for style in ["corner", "key", "tab", "scroller"] {
            let app = launch(style: style, states: "up", hold: 60, light: false)
            _ = try wait(app, for: "jump \(style) up dock=")
            let jump = app.buttons["terminal.jumpToBottom"]
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "\(style): shown while scrolled up")
            XCTAssertGreaterThanOrEqual(jump.frame.width, 32, "\(style): wide enough to touch")
            jump.tap()
            XCTAssertTrue(jump.waitForNonExistence(timeout: 5), "\(style): gone at the newest rows")
            app.terminate()
        }
    }

    /// The shipped look (no switch set) is the corner button. It answers a short scroll, well under
    /// the old row's 120 pt, sits at the trailing side above the keys, and leaves once back.
    @MainActor
    func testTheCornerAnswersAShortScroll() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The other tests' demo stores the style it shows; the empty value is no switch set.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-devswitch.terminal.jump", ""]
        app.launch()
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), "composer field")
        field.tap()
        field.typeText("cargo build")
        app.buttons["terminal.composer.send"].tap()
        let keyboardKey = app.descendants(matching: .any)["terminal.key.keyboard"]
        if app.keyboards.firstMatch.exists { keyboardKey.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "the keyboard went down")
        Thread.sleep(forTimeInterval: 8)  // the build log's last rows
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertFalse(jump.exists, "nothing at the newest rows")
        func drag(_ points: CGFloat) {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: points)),
                        withVelocity: XCUIGestureVelocity(150), thenHoldForDuration: 0.4)
        }
        drag(75)
        XCTAssertTrue(jump.waitForExistence(timeout: 2), "a short scroll shows it")
        XCTAssertLessThanOrEqual(jump.frame.width, 50, "the round button, not the wider tab")
        XCTAssertGreaterThan(jump.frame.midX, app.windows.firstMatch.frame.width * 0.8, "at the trailing side")
        XCTAssertLessThanOrEqual(jump.frame.maxY, keyboardKey.frame.minY, "above the keys")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "jump-corner-short-scroll"
        shot.lifetime = .keepAlways
        add(shot)
        drag(-140)
        XCTAssertTrue(jump.waitForNonExistence(timeout: 2), "gone back at the newest rows")
    }

    /// The flick style: a slow drag stays a scroll, a hard flick runs all the way.
    @MainActor
    func testAHardFlickRunsToTheBottom() throws {
        let app = launch(style: "flick", states: "up", hold: 60, light: false)
        _ = try wait(app, for: "jump flick up dock=")
        let mark = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(mark.waitForExistence(timeout: 5), "the line says the page is scrolled up")
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: XCUIGestureVelocity(150), thenHoldForDuration: 0.4)
        XCTAssertTrue(mark.exists, "a slow drag stays a scroll")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)),
                   withVelocity: XCUIGestureVelocity(6000), thenHoldForDuration: 0)
        XCTAssertTrue(mark.waitForNonExistence(timeout: 5), "a hard flick runs to the newest rows")
    }

    @MainActor
    private func tour(_ style: String, light: Bool) throws {
        let app = launch(style: style, states: Self.states.joined(separator: ","), hold: 3, light: light)
        let look = light ? "light" : "dark"
        var docks: [String: Int] = [:]
        for state in Self.states {
            let label = try wait(app, for: "jump \(style) \(state) dock=")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "jump-\(look)-\(style)-\(state)"
            shot.lifetime = .keepAlways
            add(shot)
            docks[state] = Self.value("dock", in: label)
            if state == "new" {
                XCTAssertGreaterThan(Self.value("rows", in: label) ?? 0, 0, "new rows below the reader are counted: \(label)")
            }
        }
        let rest = try XCTUnwrap(docks["bottom"]), up = try XCTUnwrap(docks["up"])
        if style == "row" {
            XCTAssertLessThan(up, rest - 20, "the old row takes its height from the page")
        } else {
            XCTAssertEqual(up, rest, "\(style) takes no height: the dock's top stays")
            XCTAssertEqual(docks["new"], rest, "\(style) takes no height with new output")
        }
        XCTAssertEqual(docks["back"], rest, "the dock is back where it was")
        app.terminate()
    }

    @MainActor
    private func launch(style: String, states: String, hold: Double, light: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoEmbedded",
                                "-CmuxMobileTerminalDemoNoIntro", "-CmuxMobileTerminalDemoPhases", "jump",
                                "-CmuxMobileTerminalDemoJumpStyles", style, "-CmuxMobileTerminalDemoJumpStates", states,
                                "-CmuxMobileTerminalDemoJumpHold", String(hold)]
        if light { app.launchArguments.append("-CmuxMobileTerminalDemoLight") }
        app.launch()
        return app
    }

    /// The step label once it starts with `prefix`.
    @MainActor
    private func wait(_ app: XCUIApplication, for prefix: String) throws -> String {
        let demo = app.staticTexts["debug.terminal-demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 30), "the terminal demo's step label")
        let found = expectation(for: NSPredicate(format: "label BEGINSWITH %@", prefix), evaluatedWith: demo)
        wait(for: [found], timeout: 40)
        return demo.label
    }

    private static func value(_ key: String, in label: String) -> Int? {
        label.split(separator: " ").first { $0.hasPrefix(key + "=") }
            .flatMap { Int($0.dropFirst(key.count + 1).filter(\.isNumber)) }
    }
}
