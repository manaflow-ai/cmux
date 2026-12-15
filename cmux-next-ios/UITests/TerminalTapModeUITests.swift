import XCTest

/// Tap Mode: a terminal tab where the keyboard never comes up. The `testTapMode…` walks use the
/// long press on the key row's keyboard key (Tap Mode Entry `longPress`) to turn it on; taps on the rows, drags and a long press then never raise the
/// keyboard; the key shows the mode, the composer steps aside, and a tap on the key ends the mode
/// and raises the keyboard. In portrait and landscape, light and dark, on whatever phone runs it
/// (an iPhone, either display of iPhone Duo).
///
/// The `testEntry…` walks try the other ways in: the hand key, a two-finger tap, hiding the keyboard.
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

    // The ways in (developer switch `terminal.tapModeEntry`), each walked on to off.
    @MainActor func testEntryHandKey() throws { try walkEntry("handKey") }
    @MainActor func testEntryTwoFingers() throws { try walkEntry("twoFingers") }
    @MainActor func testEntryHideKey() throws { try walkEntry("hideKey") }

    /// One way in: on, taps and a drag with no keyboard, off. Screenshots at each step.
    @MainActor
    private func walkEntry(_ entry: String) throws {
        let app = launch(look: "dark", entry: entry)
        let key = keyboardKey(app)
        XCTAssertTrue(key.waitForExistence(timeout: 10), "the keyboard key\n\(app.debugDescription)")
        let hand = app.descendants(matching: .any)["terminal.key.tapMode"].firstMatch
        XCTAssertEqual(hand.exists, entry == "handKey", "the hand key shows only in its own variant")
        shot(app, "entry-\(entry)-0-off")
        let rows = app.windows.firstMatch
        // A two-finger tap goes to the rows as an element (the window has no point XCUITest can compute).
        let tui = app.descendants(matching: .any)["terminal.tuiRows"].firstMatch
        let surface = tui.exists && tui.isHittable ? tui : app.descendants(matching: .any)["terminal.rows"].firstMatch
        switch entry {
        case "handKey":
            hand.tap()
        case "twoFingers":
            surface.twoFingerTap()
        default: // hideKey: the keyboard comes up from a tap on the rows, then its key hides it.
            rows.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4)).tap()
            waitForKeyboard(app, up: true)
            shot(app, "entry-\(entry)-0b-keyboard")
            key.tap()
        }
        pause(0.5)
        shot(app, "entry-\(entry)-1-on-announced")
        waitForKeyboard(app, up: false)
        let marker = entry == "handKey" ? hand : key
        XCTAssertEqual(marker.label, "Tap Mode")
        XCTAssertEqual(marker.value as? String, "On", "\(entry) did not turn Tap Mode on")
        pause(1.8)
        for (dx, dy) in [(0.5, 0.35), (0.3, 0.5)] {
            rows.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: dy)).tap()
            pause(0.6)
            XCTAssertEqual(app.keyboards.count, 0, "a tap raised the keyboard in Tap Mode (\(entry))")
        }
        shot(app, "entry-\(entry)-2-after-taps")
        // Off the variant's own way (hideKey's: the keyboard key, which raises the keyboard).
        switch entry {
        case "handKey":
            hand.tap()
            pause(0.6)
            XCTAssertEqual(hand.value as? String, "Off")
            XCTAssertEqual(app.keyboards.count, 0, "turning Tap Mode off with the hand key raised the keyboard")
        case "twoFingers":
            surface.twoFingerTap()
            pause(0.6)
            XCTAssertNotEqual(key.label, "Tap Mode")
        default:
            key.tap()
            waitForKeyboard(app, up: true)
        }
        shot(app, "entry-\(entry)-3-off")
        app.terminate()
    }

    @MainActor
    private func waitForKeyboard(_ app: XCUIApplication, up: Bool) {
        let deadline = Date().addingTimeInterval(8)
        while (app.keyboards.count > 0) != up, Date() < deadline { pause(0.2) }
        XCTAssertEqual(app.keyboards.count > 0, up, up ? "no keyboard came up" : "the keyboard stayed up")
    }

    @MainActor
    private func walk(look: String, landscape: Bool) throws {
        let name = "\(landscape ? "landscape" : "portrait")-\(look)"
        let app = launch(look: look, entry: "longPress")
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
    private func launch(look: String, entry: String) -> XCUIApplication {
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
                                "-cmux-mobile-term-no-intro", "-cmux-mobile-no-restore",
                                "-devswitch.terminal.tapModeEntry", entry]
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
