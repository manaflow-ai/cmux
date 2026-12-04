import XCTest

/// I61, Aziz's iPhone 16 Plus in dark mode on a browser tab's 127.0.0.1 page, keyboard down: the
/// back/forward capsule sat on the left end of the bottom address bar, covering "127.0.0.1" so only
/// ".1" showed, the forward chevron faint through the glass. With the horizontal tabs the address
/// sat at the bottom (its own full-width field) and TabsKit's Thumb Dock drew ‹ › on the same bottom
/// edge, one over the other. The bottom row (`BrowserBottomRow`) now lays out ‹ ›, the address and
/// Keyboard itself, and the kit draws no dock for it.
///
/// The pages are the placement demo's (`-cmux-mobile-browser-placement`), through the real rule and
/// the production tabs screen with the workspace's theme: `loopback` is http://127.0.0.1:8791/,
/// streamed from the Mac (its row has Keyboard too, the narrowest address); `html` is a report
/// shown in this iPhone's WebKit, with a field that raises the keyboard. Each runs with the toolbar
/// at the top (DEV builds) and the bottom thumb row (Release), keyboard down and up.
final class BrowserRowNoOverlapUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testNothingOverlapsLight() throws {
        try nothingOverlaps(.light)
    }

    @MainActor
    func testNothingOverlapsDark() throws {
        try nothingOverlaps(.dark)
    }

    @MainActor
    private func nothingOverlaps(_ appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        let mode = appearance == .dark ? "dark" : "light"
        for placement in ["top", "bottom"] {
            // The I61 page: 127.0.0.1, streamed from the Mac.
            var app = launch(kind: "loopback", choice: "automatic", placement: placement)
            checkRow(app, keyboardToggle: true, label: "127.0.0.1", "\(mode)-\(placement)-loopback")
            attach("\(mode)-\(placement)-loopback-1-keyboard-down")
            // Its keyboard: the row steps aside for the key bar (no ‹ › left over the keys).
            app.buttons["browser.keyboard"].tap()
            XCTAssertTrue(app.buttons["browser.key.done"].waitForExistence(timeout: 10), "Hide Keyboard\n\(app.debugDescription)")
            dismissKeyboardTip(app)
            pause(1.2)
            attach("\(mode)-\(placement)-loopback-2-keyboard-up")
            let back = app.buttons["Page Back"]
            XCTAssertFalse(back.exists && back.isHittable, "\(mode) \(placement): ‹ › stayed over the key bar")
            app.buttons["browser.key.done"].tap()
            pause(1.2)
            checkRow(app, keyboardToggle: true, label: "127.0.0.1", "\(mode)-\(placement)-loopback-after")
            attach("\(mode)-\(placement)-loopback-3-keyboard-down-again")
            app.terminate()

            // A page in this iPhone's WebKit: its own field raises the keyboard, and the row rides it.
            app = launch(kind: "html", choice: "phone", placement: placement)
            checkRow(app, keyboardToggle: false, label: nil, "\(mode)-\(placement)-phone")
            attach("\(mode)-\(placement)-phone-1-keyboard-down")
            let field = app.webViews.descendants(matching: .any).matching(identifier: "Filter results").firstMatch
            let anyField = field.exists ? field : app.webViews.searchFields.firstMatch
            XCTAssertTrue(anyField.waitForExistence(timeout: 10), "the page's field\n\(app.debugDescription)")
            anyField.tap()
            dismissKeyboardTip(app)
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "\(mode) \(placement): no keyboard")
            pause(1.2)
            attach("\(mode)-\(placement)-phone-2-keyboard-up")
            let row = checkRow(app, keyboardToggle: false, label: nil, "\(mode)-\(placement)-phone-up")
            XCTAssertLessThanOrEqual(row.maxY, keyboard.frame.minY + 0.5, "\(mode) \(placement): the row is under the keyboard")
            app.terminate()
        }
    }

    // MARK: Checks

    /// ‹ ›, the address and (for a streamed page) Keyboard: each on screen, none over another, one
    /// ‹ › in all (the kit's dock had drawn a second over the address), the host label clear of ‹ ›.
    /// Returns the row's frame.
    @MainActor
    @discardableResult
    private func checkRow(_ app: XCUIApplication, keyboardToggle: Bool, label: String?, _ name: String) -> CGRect {
        let back = app.buttons["Page Back"]
        let address = app.descendants(matching: .any)["browser.bottomSearch"]
        XCTAssertTrue(back.waitForExistence(timeout: 20), "\(name): no ‹ ›\n\(app.debugDescription)")
        XCTAssertTrue(address.waitForExistence(timeout: 10), "\(name): no bottom address\n\(app.debugDescription)")
        pause(0.4)
        let width = app.frame.width
        let history = back.frame.union(app.buttons["Page Forward"].frame)
        let field = address.frame
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Page Back'")).count, 1, "\(name): a second ‹ › is on screen")
        XCTAssertTrue(history.intersection(field).isNull, "\(name): ‹ › \(history) overlaps the address \(field)")
        XCTAssertGreaterThanOrEqual(field.minX - history.maxX, 7.5, "\(name): no gap between ‹ › and the address")
        XCTAssertEqual(history.midY, field.midY, accuracy: 0.5, "\(name): ‹ › and the address are not on one line")
        for frame in [history, field] {
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(name): \(frame) runs off the leading edge")
            XCTAssertLessThanOrEqual(frame.maxX, width, "\(name): \(frame) runs off the trailing edge")
        }
        var row = history.union(field)
        let toggle = app.buttons["browser.keyboard"]
        if keyboardToggle {
            XCTAssertTrue(toggle.exists, "\(name): no Keyboard button")
            XCTAssertTrue(toggle.frame.intersection(field).isNull, "\(name): Keyboard \(toggle.frame) overlaps the address \(field)")
            XCTAssertLessThanOrEqual(toggle.frame.maxX, width, "\(name): Keyboard runs off the trailing edge")
            row = row.union(toggle.frame)
        } else {
            XCTAssertFalse(toggle.exists, "\(name): a WebKit page has no Keyboard button")
        }
        let text = app.descendants(matching: .any)["browser.addressLabel"]
        if text.exists {
            XCTAssertGreaterThanOrEqual(text.frame.minX, history.maxX, "\(name): ‹ › cover the address's label")
            XCTAssertLessThanOrEqual(text.frame.maxX, field.maxX + 0.5, "\(name): the label runs out of the address")
        }
        if let label {
            XCTAssertTrue(text.label.contains(label), "\(name): the address reads \(text.label), not \(label)")
        }
        return row
    }

    // MARK: Helpers

    @MainActor
    private func launch(kind: String, choice: String, placement: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-placement", kind, "-cmuxMobile.settings.browserOpenDefault", choice,
                                "-cmuxMobile.settings.horizontalTabs", "YES", "-devswitch.shell.toolbarPlacement", placement]
        app.launch()
        return app
    }

    /// A fresh simulator covers its first letter keyboard with the system's one-time
    /// slide-to-type tip: dismissed so the key bar and the keyboard show.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.5), button.isHittable {
                button.tap()
                pause(0.8)
                return
            }
        }
    }

    /// UI-test pacing between captures (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
