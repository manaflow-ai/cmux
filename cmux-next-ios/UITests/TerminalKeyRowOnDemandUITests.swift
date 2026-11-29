import XCTest

/// Leo, 2026-11-23: "the buttons atop the composer in the terminal warrant a redesign. why are those things always showing? ... and the buttons are really small."
/// Leo, 2026-11-29, taking the on-demand row back: "the old version showed it when teh keyboard was down is why".
/// Leo, 2026-11-25, on the 44 pt keys that followed: "We can just bring it back to what the older size was" (28 pt).
final class TerminalKeyRowOnDemandUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The key is laid out open (its 28 pt slot) and inside the window.
    @MainActor
    static func onScreen(_ key: XCUIElement, in app: XCUIApplication) -> Bool {
        let frame = key.frame, window = app.windows.firstMatch.frame
        return frame.height >= 27.5 && frame.minY >= window.minY && frame.maxY <= window.maxY
    }

    @MainActor
    func testKeyRowShowsWithTheKeyboardUpOrDown() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The key row itself: with only the harness rows tucking while the composer is in use
        // (`ComposerTuck.chrome`), so the composer's tap raises the keyboard and the row.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmuxMobileComposerTuck", "chrome"]
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["terminal.composer.field"]
        let keyboard = app.keyboards.firstMatch
        let key = app.buttons["terminal.key.keyboard"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        attach("1-keyboard-down-keys-at-bottom")
        XCTAssertFalse(keyboard.exists)
        // Keyboard down: the key row is at the bottom (classic; Leo, 2026-11-29: "the old version
        // showed it when teh keyboard was down").
        XCTAssertTrue(key.waitForExistence(timeout: 5) && Self.onScreen(key, in: app), "the key row shows with the keyboard down (\(key.frame))")
        XCTAssertEqual(key.label, "Show Keyboard")

        field.tap()
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        // The row's slot opens with the keyboard (0.25 s): read the key once it has.
        let open = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in key.frame.height >= 28 }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [open], timeout: 3), .completed, "the key is \(key.frame)")
        attach("2-keyboard-up-keys-28pt")
        // Classic's size again: 28 pt tall, the keyboard key 40 pt wide; its hit area is its cap.
        XCTAssertEqual(key.frame.height, 28, accuracy: 0.5)
        XCTAssertEqual(key.frame.width, 40, accuracy: 0.5)
        XCTAssertEqual(key.label, "Hide Keyboard")
        // The row rides the keyboard, never floating up over terminal text (regression row 2 in
        // cmux-next-ios/FlowSuite/README.md, from cmux#53325): its bottom edge is at or above the keyboard's top.
        XCTAssertLessThanOrEqual(key.frame.maxY, keyboard.frame.minY + 0.5,
                                 "the key row (\(key.frame)) overlaps the keyboard (\(keyboard.frame))")
        // Classic's dock: the row sits on the composer (which grows with its draft), never floating
        // up over terminal text.
        XCTAssertLessThanOrEqual(key.frame.maxY, field.frame.minY, "the key row sits above the composer")
        XCTAssertGreaterThan(key.frame.maxY, field.frame.minY - 60,
                             "the key row (\(key.frame)) floats far above the composer (\(field.frame))")

        // Keyboard up, scroll the terminal up (a finger dragging down over the rows): the key row
        // stays (Leo, 2026-11-29: "when you scroll up it disappears").
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
        XCTAssertTrue(key.exists && Self.onScreen(key, in: app), "the key row stays when the terminal scrolls up (\(key.frame))")
        attach("2b-scrolled-up-keys-stay")

        // A finger's tap in the key's middle (not `tap()`, which first asks XCUITest's hit point).
        if keyboard.exists {
            key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "a tap on the keyboard key did not reach it")
        }
        XCTAssertTrue(key.waitForExistence(timeout: 5) && Self.onScreen(key, in: app), "the key row stays when the keyboard goes down (\(key.frame))")
        attach("3-keyboard-down-again")
    }

    @MainActor
    func testKeyBarGalleryCapture() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-recovery-gallery", "keybar", "-cmux-mobile-no-restore"]
        app.launch()
        defer { app.terminate() }

        for style in ["caps", "strip", "inset"] {
            let row = app.descendants(matching: .any)["keyBarGallery.style.\(style)"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), "missing \(style) gallery row")
        }
        attach("keybar-gallery")
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
