import XCTest

/// Setup's optional Share diagnostics page, on mock data (`CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE=1`: a simulator asks
/// only with it, so the other suites' setup walks are unchanged; a phone asks on every build).
/// The page's switch (off) is stored on Continue as Settings' own switch, a saved choice is never asked about again,
/// and a cmux team account is asked too.
final class OnboardingDiagnosticsUITests: XCTestCase {
    /// A fresh first run that never answered: setup not done, nothing restored, no stored choice.
    private static let freshFirstRun = ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                        "-cmux-mobile-fresh-diagnostics-choice"]
    private static let english = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

    private enum Page: String { case intro, team, pairMac, notifications, diagnostics }

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    private func launch(_ args: [String], email: String? = nil, look: String = "light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] = "1"
        if let email { app.launchEnvironment["CMUX_MOBILE_MOCK_EMAIL"] = email }
        app.launchArguments += Self.english + args + ["-cmuxMobile.settings.appearance", look]
        app.launch()
        return app
    }

    /// Walks setup the quiet way, as `passFirstRunSetup` does, until the shell shows or `stopAt` is on screen.
    /// Returns the pages seen, in order.
    @MainActor @discardableResult
    private func walkSetup(_ app: XCUIApplication, stopAt: Page? = nil) -> [Page] {
        var seen: [Page] = []
        let marker = app.buttons["setup.diagnostics.continue"]
        for _ in 0..<14 where !app.shellMarker.exists {
            if marker.exists {
                if seen.last != .diagnostics { seen.append(.diagnostics) }
                if stopAt == .diagnostics { return seen }
                // Never answered by the walk itself: a test that does not stop here expects no page.
                XCTFail("setup offered Share diagnostics (pages: \(seen))")
                return seen
            } else if app.buttons["setup.intro.continue"].exists {
                seen.append(.intro)
                app.leaveIntro()
                _ = app.buttons["setup.intro.continue"].waitForNonExistence(timeout: 5)
            } else if app.scrollViews["setup.teams.choose"].exists, app.buttons["Manaflow"].exists {
                seen.append(.team)
                app.buttons["Manaflow"].tap()
                _ = app.scrollViews["setup.teams.choose"].waitForNonExistence(timeout: 5)
            } else if app.buttons["setup.pair-mac.cta"].exists {
                seen.append(.pairMac)
                app.buttons["setup.pair-mac.cta"].tap()
                _ = app.buttons["setup.pair-mac.cta"].waitForNonExistence(timeout: 5)
            } else if app.buttons["setup.notifications.not-now"].exists {
                seen.append(.notifications)
                app.buttons["setup.notifications.not-now"].tap()
                _ = app.buttons["setup.notifications.not-now"].waitForNonExistence(timeout: 5)
            } else {
                _ = app.shellMarker.waitForExistence(timeout: 1.5)
            }
        }
        return seen
    }

    /// Settings → Privacy & Security's switch, after a relaunch with setup done.
    @MainActor
    private func settingsSwitch(look: String = "light") -> (XCUIApplication, XCUIElement) {
        let app = launch(["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                          "-cmux-mobile-settings-page", "privacy"], look: look)
        app.passFirstRunSetup()
        XCTAssertTrue(app.navigationBars["Privacy & Security"].waitForExistence(timeout: 30), app.debugDescription)
        let choice = app.switches["settings.diagnostics.share"].firstMatch
        for _ in 0..<12 where !(choice.exists && choice.isHittable) { app.swipeUp(velocity: 500) }
        XCTAssertTrue(choice.exists, app.debugDescription)
        return (app, choice)
    }

    /// The switch row (`app.switches`, as the permissions page's), starting off.
    @MainActor
    private func diagnosticsSwitch(_ app: XCUIApplication) -> XCUIElement {
        let row = app.switches["setup.diagnostics.toggle"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        return row
    }

    /// Turns the switch on, tapping its knob as the permissions tests do.
    @MainActor
    private func turnOn(_ app: XCUIApplication) {
        let row = diagnosticsSwitch(app)
        let inner = row.switches.firstMatch
        if inner.exists, inner.frame != row.frame {
            inner.tap()
        } else {
            row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -30, dy: 0)).tap()
        }
        let on = NSPredicate(format: "value == '1'")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: on, evaluatedWith: row)], timeout: 5), .completed, app.debugDescription)
    }

    @MainActor
    private func assertDisclosure(_ app: XCUIApplication) {
        let row = diagnosticsSwitch(app)
        XCTAssertEqual(row.value as? String, "0", "the switch starts off: nothing is shared until the person turns it on")
        XCTAssertTrue(row.label.contains("Share diagnostics"), "the switch says what it controls (\(row.label))")
        let note = app.staticTexts["setup.diagnostics.note"]
        XCTAssertTrue(note.exists, app.debugDescription)
        for part in ["Crash, performance, usage and connection reports", "approximate location", "IP address", "anytime in Settings"] {
            XCTAssertTrue(note.label.contains(part), "the footnote names \(part) (\(note.label))")
        }
        XCTAssertTrue(app.links["Privacy Policy"].firstMatch.exists, "the privacy policy link, inline in the footnote")
        XCTAssertTrue(app.buttons["setup.diagnostics.continue"].isHittable, "declining is one tap: Continue with the switch off")
    }

    // MARK: - States

    /// No stored choice: the page shows after the other questions. Continue with the switch off stores off, lands on the shell,
    /// Settings reads off after a relaunch, and a second first run never asks again.
    @MainActor
    func testDeclineStoresOffAndIsNotAskedAgain() {
        var app = launch(Self.freshFirstRun)
        let seen = walkSetup(app, stopAt: .diagnostics)
        XCTAssertEqual(seen.last, .diagnostics, "setup offers the page (pages: \(seen))")
        XCTAssertEqual(seen.first, .intro)
        assertDisclosure(app)
        capture(app, "diagnostics-page-light")
        app.buttons["setup.diagnostics.continue"].tap()
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 15), "setup ends after the answer\n\(app.debugDescription)")
        app.terminate()

        let (settings, choice) = settingsSwitch()
        XCTAssertEqual(choice.value as? String, "0", "the switch left off is Settings' switch off")
        capture(settings, "settings-after-decline")
        settings.terminate()

        // Setup again (another account, a reinstall of setup), the choice kept: never asked again.
        app = launch(["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO"])
        let again = walkSetup(app)
        XCTAssertFalse(again.contains(.diagnostics), "a saved choice is never asked about again (pages: \(again))")
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 15))
        app.terminate()
    }

    /// The switch turned on, then Continue, stores on, and Settings reads on after a relaunch.
    @MainActor
    func testShareStoresOn() {
        let app = launch(Self.freshFirstRun, look: "dark")
        let seen = walkSetup(app, stopAt: .diagnostics)
        XCTAssertEqual(seen.last, .diagnostics, "setup offers the page (pages: \(seen))")
        capture(app, "diagnostics-page-dark")
        turnOn(app)
        capture(app, "diagnostics-page-dark-on")
        app.buttons["setup.diagnostics.continue"].tap()
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 15), app.debugDescription)
        app.terminate()

        let (settings, choice) = settingsSwitch(look: "dark")
        XCTAssertEqual(choice.value as? String, "1", "the switch turned on is Settings' switch on")
        capture(settings, "settings-after-share")
        settings.terminate()
    }

    /// A cmux team account is asked too, on a first run with no stored choice, and its answer is Settings' switch.
    @MainActor
    func testTeamAccountIsAskedToo() {
        let app = launch(Self.freshFirstRun, email: "agent@manaflow.ai")
        let seen = walkSetup(app, stopAt: .diagnostics)
        XCTAssertEqual(seen.last, .diagnostics, "staff are asked as well (pages: \(seen))")
        capture(app, "team-account-page")
        app.buttons["setup.diagnostics.continue"].tap()
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 15), app.debugDescription)
        app.terminate()

        let (settings, choice) = settingsSwitch()
        XCTAssertEqual(choice.value as? String, "0", "a team account that declined has Settings' switch off")
        capture(settings, "team-settings-after-decline")
        settings.terminate()
    }

    /// The page at accessibility text size and in Arabic (right to left), for the review's screenshots.
    @MainActor
    func testCaptureLargeTextAndRightToLeft() {
        var app = launch(Self.freshFirstRun + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"])
        XCTAssertEqual(walkSetup(app, stopAt: .diagnostics).last, .diagnostics)
        capture(app, "diagnostics-page-ax-xl")
        app.swipeUp(velocity: 500)
        capture(app, "diagnostics-page-ax-xl-scrolled")
        app.terminate()

        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] = "1"
        app.launchArguments += Self.freshFirstRun + ["-AppleLanguages", "(ar)", "-AppleLocale", "ar_SA"]
        app.launch()
        let share = app.buttons["setup.diagnostics.continue"]
        for _ in 0..<14 where !share.exists {
            app.tapFirstRunSetupPage()
            for id in ["setup.pair-mac.cta", "setup.notifications.not-now"] where app.buttons[id].exists && app.buttons[id].isHittable {
                app.buttons[id].tap()
            }
            _ = share.waitForExistence(timeout: 1.5)
        }
        XCTAssertTrue(share.exists, app.debugDescription)
        XCTAssertTrue(app.switches["setup.diagnostics.toggle"].firstMatch.label.contains("مشاركة بيانات التشخيص"), "the page is localized")
        capture(app, "diagnostics-page-arabic")
        app.terminate()
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
