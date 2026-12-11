import XCTest

/// 2026-12-04: the first keyboard on a new fleet or ios-live simulator was covered by the system's slide-to-type
/// card ("Speed up your typing", Continue), which ate the keys and drags of keyboard suites (keyboard-P0 cell c1,
/// ChatBottomPin). The simulator steps mark it shown before any UI test (scripts/ci/lib/ios-sim-keyboard.sh).
/// This opens the keyboard once on that iPhone and checks the card is not over it, then types a key through it.
final class KeyboardIntroCardUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheFirstKeyboardHasNoSlideToTypeCard() throws {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launchArguments += ZeroArm.arguments
        app.launch()

        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "composer field\n\(app.debugDescription)")
        // The first keyboard comes from a tap on the terminal itself, as in keyboard-P0's cell c1, where the card
        // covered it (2026-12-04).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the keyboard opens")
        // Give the card the time it takes to slide in over the keys.
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: 2)

        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "first-keyboard"
        shot.lifetime = .keepAlways
        add(shot)

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for root in [app, springboard] {
            XCTAssertFalse(root.staticTexts["Speed up your typing"].exists, "the slide-to-type card covers the keyboard")
            XCTAssertFalse(root.buttons["Continue"].exists, "the slide-to-type card's Continue button is up")
        }

        // A key tap reaches the composer, not a card.
        field.tap()
        app.keyboards.firstMatch.keys["a"].tap()
        XCTAssertTrue((field.value as? String ?? "").contains("a"), "the key tap typed into the composer: \(field.value ?? "nil")")
    }
}
