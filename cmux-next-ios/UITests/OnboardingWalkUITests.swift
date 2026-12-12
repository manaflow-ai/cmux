import XCTest

/// The whole first run in one launch, paced for a recording (`simctl io recordVideo`):
/// Welcome, sign-in, the greeting, the intro's strip (a swipe, then Continue page by page), the space choice, Connect your
/// Mac (the Mac asks, then allows this iPhone), notifications, then the Chief tab. Dark, then light.
/// Each stop is attached as `walk~~<look>~~<step>`.
final class OnboardingWalkUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testWalkDark() { walk(dark: true) }
    @MainActor func testWalkLight() { walk(dark: false) }

    @MainActor
    private func walk(dark: Bool) {
        let look = dark ? "dark" : "light"
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO",
                                "-cmux-mobile-setup-approval", "demo", "-cmuxMobile.settings.appearance", look]
        app.launch()
        defer { app.terminate() }
        func shot(_ step: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "walk~~\(look)~~\(step)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        let google = app.buttons["Continue with Google"]
        XCTAssertTrue(google.waitForExistence(timeout: 30), "Welcome\n\(app.debugDescription)")
        pause(4.5)  // the welcome's intro plays
        shot("01-welcome")
        google.tap()

        let hello = app.buttons["setup.hello.continue"]
        XCTAssertTrue(hello.waitForExistence(timeout: 20), "greeting\n\(app.debugDescription)")
        pause(2.2)  // the greeting types
        shot("01b-hello")
        hello.tap()

        let tour = app.scrollViews["setup.intro.tour"].firstMatch
        XCTAssertTrue(tour.waitForExistence(timeout: 20), "intro\n\(app.debugDescription)")
        pause(1.8)
        shot("02-intro-terminal")
        // A swipe to the second page, then Continue page by page; Continue on the last page
        // (where Skip hides) leaves the strip.
        let continueButton = app.buttons["setup.intro.continue"]
        for (index, page) in ["agent", "chief", "browser"].enumerated() {
            if index == 0 { tour.swipeLeft() } else { continueButton.tap() }
            XCTAssertTrue(isCurrent(app.buttons["setup.intro.dot.\(page)"]), "\(index == 0 ? "a swipe" : "Continue") shows \(page)")
            pause(1.6)
            shot(String(format: "%02d-intro-%@", index + 3, page))
        }
        // Skip stays in the bar on the last page, hidden and disabled, so the bar keeps its height.
        let skip = app.buttons["setup.intro.skip"]
        XCTAssertFalse(skip.exists && skip.isEnabled, "no Skip on the last page")
        continueButton.tap()

        let manaflow = app.buttons["Manaflow"]
        XCTAssertTrue(manaflow.waitForExistence(timeout: 15), "space choice\n\(app.debugDescription)")
        pause(1.5)
        shot("06-team")
        manaflow.tap()

        let cta = app.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(cta.waitForExistence(timeout: 15), "Connect your Mac\n\(app.debugDescription)")
        XCTAssertEqual(cta.label, "Not now", "no Continue before a Mac allows the phone")
        shot("07-pair-connecting")
        XCTAssertTrue(label(app, "Allow this iPhone on").waitForExistence(timeout: 10), "the Mac asks\n\(app.debugDescription)")
        XCTAssertEqual(cta.label, "Not now", "no Continue while the Mac asks")
        pause(1.0)
        shot("08-pair-asking")
        XCTAssertTrue(label(app, "is ready").waitForExistence(timeout: 10), "the Mac allowed the phone\n\(app.debugDescription)")
        XCTAssertEqual(cta.label, "Continue")
        pause(2.4)
        shot("09-pair-ready")
        cta.tap()

        let notNow = app.buttons["setup.notifications.not-now"]
        if notNow.waitForExistence(timeout: 6) {
            pause(1.8)
            shot("10-notifications")
            notNow.tap()
        }
        if app.descendants(matching: .any)["setup.finale"].firstMatch.waitForExistence(timeout: 4) {
            pause(0.5)
            shot("10b-finale")
        }
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15), "setup ends on the Chief tab\n\(app.debugDescription)")
        XCTAssertFalse(label(app, "Start your first agent").exists, "no first agent page")
        pause(2.5)
        shot("11-home")
    }

    private func label(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor
    private func isCurrent(_ dot: XCUIElement, timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if dot.isSelected { return true }
            pause(0.2)
        }
        return false
    }

    /// Paces the recording: nothing waits on it.
    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
