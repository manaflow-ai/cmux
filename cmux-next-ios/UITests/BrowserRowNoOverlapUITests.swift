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
    /// Every state is captured and checked even after a failure: the run is the before and after.
    override func setUp() {
        continueAfterFailure = true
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

    /// The largest accessibility text size: the row's glyphs and host are the toolbar's fixed sizes
    /// (as Safari's bar), so nothing grows into its neighbour.
    @MainActor
    func testNothingOverlapsLargestText() throws {
        try nothingOverlaps(.dark, placements: ["bottom"], textSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    @MainActor
    private func nothingOverlaps(_ appearance: XCUIDevice.Appearance, placements: [String] = ["top", "bottom"],
                                 textSize: String? = nil) throws {
        XCUIDevice.shared.appearance = appearance
        self.textSize = textSize
        let mode = (appearance == .dark ? "dark" : "light") + (textSize == nil ? "" : "-largest-text")
        for placement in placements {
            let name = "\(mode)-\(placement)"
            // The I61 page: 127.0.0.1, streamed from the Mac (its row has Keyboard too).
            var app = launch(kind: "loopback", choice: "automatic", placement: placement)
            waitForRow(app)
            attach("\(name)-loopback-1-keyboard-down")
            checkRow(app, keyboardToggle: true, label: "127.0.0.1", "\(name) loopback")
            // Its keyboard: the row steps aside for the key bar, nothing of it left over the keys.
            app.buttons["browser.keyboard"].firstMatch.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(name): no keyboard")
            dismissKeyboardTip(app)
            pause(1.2)
            attach("\(name)-loopback-2-keyboard-up")
            let done = app.buttons["browser.key.done"]
            XCTAssertTrue(done.exists, "\(name): no Hide Keyboard\n\(app.debugDescription)")
            let back = app.buttons["Page Back"]
            XCTAssertFalse(back.exists && back.isHittable, "\(name): ‹ › stayed over the key bar")
            if done.exists {
                done.tap()
                pause(1.4)
                attach("\(name)-loopback-3-keyboard-down-again")
                checkRow(app, keyboardToggle: true, label: "127.0.0.1", "\(name) loopback, keyboard gone")
            }
            app.terminate()

            // A page in this iPhone's WebKit (Aziz's 127.0.0.1 tab was one): its own field raises the
            // keyboard, and the row rides it.
            app = launch(kind: "html", choice: "phone", placement: placement)
            waitForRow(app)
            // Loaded: the row's trailing control is Reload again, not Stop.
            let loaded = app.buttons.matching(NSPredicate(format: "identifier == 'browser.reload' AND label == 'Reload'")).firstMatch
            XCTAssertTrue(loaded.waitForExistence(timeout: 15), "\(name): the page never finished loading")
            pause(0.8)
            attach("\(name)-phone-1-keyboard-down")
            checkRow(app, keyboardToggle: false, label: nil, "\(name) phone")
            let field = app.webViews.descendants(matching: .any)
                .matching(NSPredicate(format: "label == 'Filter results' OR placeholderValue == 'Filter results'")).firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10), "\(name): the page's field\n\(app.debugDescription)")
            field.tap()
            dismissKeyboardTip(app)
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "\(name): no keyboard")
            pause(1.2)
            attach("\(name)-phone-2-keyboard-up")
            let row = checkRow(app, keyboardToggle: false, label: nil, "\(name) phone, keyboard up")
            if keyboard.exists {
                XCTAssertLessThanOrEqual(row.maxY, keyboard.frame.minY + 0.5, "\(name): the row is under the keyboard")
            }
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
        let back = app.buttons["Page Back"].firstMatch
        let address = app.descendants(matching: .any)["browser.bottomSearch"].firstMatch
        guard back.waitForExistence(timeout: 10), address.waitForExistence(timeout: 10) else {
            XCTFail("\(name): no ‹ › or no bottom address\n\(app.debugDescription)")
            return .zero
        }
        let width = app.frame.width
        let history = back.frame.union(app.buttons["Page Forward"].firstMatch.frame)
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
        let toggle = app.buttons["browser.keyboard"].firstMatch
        if keyboardToggle {
            XCTAssertTrue(toggle.exists, "\(name): no Keyboard button")
            XCTAssertTrue(toggle.frame.intersection(field).isNull, "\(name): Keyboard \(toggle.frame) overlaps the address \(field)")
            XCTAssertLessThanOrEqual(toggle.frame.maxX, width, "\(name): Keyboard runs off the trailing edge")
            row = row.union(toggle.frame)
        } else {
            XCTAssertFalse(toggle.exists, "\(name): a WebKit page has no Keyboard button")
        }
        let text = app.descendants(matching: .any)["browser.addressLabel"].firstMatch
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
    private func waitForRow(_ app: XCUIApplication) {
        XCTAssertTrue(app.descendants(matching: .any)["browser.bottomSearch"].waitForExistence(timeout: 20),
                      "no bottom address\n\(app.debugDescription)")
        pause(0.8)
    }

    /// The text size the next launch takes (`UIPreferredContentSizeCategoryName`; nil: the device's).
    private var textSize: String?

    @MainActor
    private func launch(kind: String, choice: String, placement: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-placement", kind, "-cmuxMobile.settings.browserOpenDefault", choice,
                                "-cmuxMobile.settings.horizontalTabs", "YES", "-devswitch.shell.toolbarPlacement", placement,
                                // The shipped key bar: an earlier suite on this simulator may have left another variant.
                                "-devswitch.browser.keybar", "groups"]
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        // The app's own appearance setting: the simulator does not follow `XCUIDevice.appearance` on macOS 27 hosts.
        app.launchArguments += ["-cmuxMobile.settings.appearance", XCUIDevice.shared.appearance == .dark ? "dark" : "light"]
        app.launchArguments += ZeroArm.arguments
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
