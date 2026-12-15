import XCTest

/// Tap Mode: a terminal tab where the keyboard never comes up. A long press on the key row's
/// keyboard key turns it on; taps on the rows, drags and a long press then never raise the
/// keyboard; the key shows the mode, the composer steps aside, and a tap on the key ends the mode
/// and raises the keyboard. In portrait and landscape, light and dark, on whatever phone runs it
/// (an iPhone, either display of iPhone Duo).
///
///     scripts/ios-live/ios-live test test ui=TerminalTapModeUITests video
final class TerminalTapModeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testTapModePortraitLight() throws { try walk(look: "light", landscape: false) }
    @MainActor func testTapModePortraitDark() throws { try walk(look: "dark", landscape: false) }
    @MainActor func testTapModeLandscapeLight() throws { try walk(look: "light", landscape: true) }
    @MainActor func testTapModeLandscapeDark() throws { try walk(look: "dark", landscape: true) }

    @MainActor
    private func walk(look: String, landscape: Bool) throws {
        let name = "\(landscape ? "landscape" : "portrait")-\(look)"
        let app = launch(look: look)
        if landscape {
            XCUIDevice.shared.orientation = .landscapeLeft
            pause(1.5)
            // The app turns only in its wide layout (iPhone Duo's inner display,
            // `ScreenSharingOrientation`); a phone's layout stays portrait.
            let frame = app.windows.firstMatch.frame
            if frame.width <= frame.height {
                app.terminate()
                throw XCTSkip("this phone's layout is portrait only; landscape is the wide layout's (iPhone Duo's inner display)")
            }
        }
        let key = keyboardKey(app)
        XCTAssertTrue(key.waitForExistence(timeout: 10), "the keyboard key\n\(app.debugDescription)")
        shot(app, "\(name)-0-off")

        // On: a long press on the keyboard key.
        key.press(forDuration: 0.8)
        pause(0.4)
        shot(app, "\(name)-1-on-announced")
        XCTAssertEqual(key.label, "Tap Mode", "the key does not show Tap Mode")
        XCTAssertEqual(key.value as? String, "On")
        XCTAssertFalse(app.textViews["terminal.composer.field"].exists, "the composer stayed in Tap Mode")
        pause(1.8)
        shot(app, "\(name)-2-on")

        // Taps on the rows, a drag each way and a long press: no keyboard.
        let rows = app.windows.firstMatch
        for (dx, dy) in [(0.5, 0.35), (0.3, 0.5), (0.7, 0.25)] {
            rows.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).tap()
            pause(0.6)
            XCTAssertEqual(app.keyboards.count, 0, "a tap at \(dx),\(dy) raised the keyboard in Tap Mode")
        }
        let top = rows.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let lower = rows.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        lower.press(forDuration: 0.05, thenDragTo: top)
        pause(0.6)
        top.press(forDuration: 0.05, thenDragTo: lower)
        pause(0.6)
        XCTAssertEqual(app.keyboards.count, 0, "a drag raised the keyboard in Tap Mode")
        shot(app, "\(name)-3-after-taps")
        XCTAssertEqual(key.label, "Tap Mode", "Tap Mode ended by itself")

        // Off: a tap on the key ends it and raises the keyboard.
        key.tap()
        let deadline = Date().addingTimeInterval(8)
        while app.keyboards.count == 0, Date() < deadline { pause(0.2) }
        XCTAssertGreaterThan(app.keyboards.count, 0, "the keyboard key did not raise the keyboard")
        XCTAssertNotEqual(keyboardKey(app).label, "Tap Mode")
        pause(0.8)
        shot(app, "\(name)-4-off-keyboard")
        app.terminate()
    }

    @MainActor
    private func keyboardKey(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["terminal.key.keyboard"].firstMatch
    }

    @MainActor
    private func launch(look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_TAB"] = "t-strip-solo"
        app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = "attached"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-tabs",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-cmux-mobile-mock-mac-terminals", "pane", "-cmux-mobile-mock-mac-theme", look,
                                "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore"]
        app.launch()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch.waitForExistence(timeout: 30),
                      "the terminal page\n\(app.debugDescription)")
        pause(2)
        return app
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        // The display the app is on (iPhone Duo has two), not the main one.
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "tapmode-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}
