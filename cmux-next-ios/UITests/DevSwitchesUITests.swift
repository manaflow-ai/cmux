import XCTest

/// Settings > Developer > Switches (DEBUG and Demo builds) and the `cmux-dev://switch` link: the page
/// lists every catalog switch with its picker, in light and dark, and a link flips a switch while the
/// page stays open: the row follows, and the navigation does not move
/// (`cmux-next-ios-sim.sh test ui=DevSwitchesUITests video`).
final class DevSwitchesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor private func launchOnSwitches(_ appearance: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "devSwitches",
                                "-cmuxMobile.settings.appearance", appearance] + extra
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        // Switches persist in the app's defaults (another suite's run, an earlier failure): start clean,
        // and let the reset land before the test opens its own links (two quick opens can apply out of order).
        XCTAssertTrue(app.buttons["settings.devswitch.tabs.history"].waitForExistence(timeout: 30), "Switches page\n\(app.debugDescription)")
        app.open(URL(string: "cmux-dev://switch?reset=1")!)
        XCTAssertTrue(waitFor(app.buttons["settings.devswitch.tabs.history"], showing: "Thumb Dock"), "reset landed")
        XCTAssertTrue(app.buttons["settings.devswitch.resetAll"].waitForExistence(timeout: 5))
        pause(1.5)
        return app
    }

    /// The page in both appearances, with a stored switch the catalog does not list (another lane's).
    @MainActor func testSwitchesPageLightAndDark() {
        for appearance in ["light", "dark"] {
            let app = launchOnSwitches(appearance)
            // A stored switch the catalog does not list (another lane's).
            let other = app.descendants(matching: .any)["settings.devswitch.other.demo.lane"].firstMatch
            app.open(URL(string: "cmux-dev://switch?name=demo.lane&value=b")!)
            // One more open if a late reset from the launch cleared it.
            if !other.waitForExistence(timeout: 5) { app.open(URL(string: "cmux-dev://switch?name=demo.lane&value=b")!) }
            let row = app.buttons["settings.devswitch.tabs.history"]
            XCTAssertTrue(row.waitForExistence(timeout: 30), "\(appearance): Tab History row\n\(app.debugDescription)")
            XCTAssertTrue(other.waitForExistence(timeout: 5),
                          "\(appearance): the uncataloged switch is listed")
            pause(1)
            attach(app, "switches-\(appearance)-1-page")
            row.tap()
            pause(1)
            attach(app, "switches-\(appearance)-2-picker-open")
            let today = app.buttons["Today"]
            if today.waitForExistence(timeout: 3) { today.tap() }
            XCTAssertTrue(waitFor(row, showing: "Today"), "\(appearance): the pick shows\n\(app.debugDescription)")
            pause(1)
            attach(app, "switches-\(appearance)-3-picked-today")
            // Reset All closes the list: on a small phone, with every lane's switch, it is below the fold.
            let resetAll = app.buttons["settings.devswitch.resetAll"]
            for _ in 0..<4 where !(resetAll.exists && resetAll.isHittable) { app.swipeUp() }
            resetAll.tap()
            for _ in 0..<4 where !row.exists { app.swipeDown() }
            XCTAssertTrue(waitFor(row, showing: "Thumb Dock"), "\(appearance): Reset All returns the default")
            app.terminate()
        }
    }

    /// The link flips the switch while the Switches page is open: the row follows at once and the
    /// page stays where it is (no navigation), then `reset=1` brings the default back.
    @MainActor func testLinkFlipsSwitchLiveWithoutNavigating() {
        let app = launchOnSwitches("light")
        let row = app.buttons["settings.devswitch.tabs.history"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Tab History row\n\(app.debugDescription)")
        XCTAssertTrue(waitFor(row, showing: "Thumb Dock"), "starts on the default")
        attach(app, "link-1-default")
        app.open(URL(string: "cmux-dev://switch?name=tabs.history&value=address")!)
        XCTAssertTrue(waitFor(row, showing: "Address Pill"), "the link flipped it live\n\(app.debugDescription)")
        XCTAssertTrue(row.exists && app.navigationBars["Switches"].exists, "still on the Switches page")
        attach(app, "link-2-address-pill")
        // A value the catalog does not list changes nothing.
        app.open(URL(string: "cmux-dev://switch?name=tabs.history&value=nope")!)
        pause(1)
        XCTAssertTrue(waitFor(row, showing: "Address Pill"), "an unknown value is refused")
        app.open(URL(string: "cmux-dev://switch?reset=1")!)
        XCTAssertTrue(waitFor(row, showing: "Thumb Dock"), "reset=1 returns the default")
        XCTAssertTrue(app.navigationBars["Switches"].exists, "still on the Switches page")
        attach(app, "link-3-reset")
    }

    @MainActor private func waitFor(_ element: XCUIElement, showing text: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
