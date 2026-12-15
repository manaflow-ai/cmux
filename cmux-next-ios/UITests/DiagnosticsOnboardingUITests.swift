import XCTest

/// Setup's Share diagnostics question, on mock data with the App Store rule switched on for the simulator
/// (`CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE=1`; nothing uploads from a DEBUG build).
///
/// Each state: asked when no choice is stored, after setup's own pages; each answer stored and shown by
/// Settings' switch after a relaunch; not asked again once a choice is stored; not asked at all in a build
/// that has no switch. `testCapture*` attach the page in light and dark, at an accessibility text size and in
/// Japanese and Arabic (`diagnostics-onboarding~~…`).
final class DiagnosticsOnboardingUITests: XCTestCase {
    private static let firstRun = ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO"]
    private static let english = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

    override func setUp() {
        continueAfterFailure = false
    }

    /// - Parameters:
    ///   - choice: The App Store rule (the person has the switch); off, the build is a development one.
    ///   - forget: Start from "never chose".
    @MainActor
    private func launch(_ args: [String], choice: Bool = true, forget: Bool, look: String = "light",
                        language: [String] = english) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if choice { app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_CHOICE"] = "1" }
        if forget { app.launchEnvironment["CMUX_MOBILE_TEST_DIAGNOSTICS_FORGET"] = "1" }
        app.launchArguments += language + args + ["-cmuxMobile.settings.appearance", look]
        app.launch()
        return app
    }

    @MainActor private func share(_ app: XCUIApplication) -> XCUIElement { app.buttons["setup.diagnostics.share"] }
    @MainActor private func decline(_ app: XCUIApplication) -> XCUIElement { app.buttons["setup.diagnostics.decline"] }

    /// A new person: the question comes after setup's own pages, says what is sent, links the policy and
    /// offers two answers of the same size. Declining ends setup, and Settings shows the switch off after a
    /// relaunch.
    @MainActor
    func testAskedAfterSetupAndDecliningIsStored() {
        var app = launch(Self.firstRun, forget: true)
        app.passFirstRunSetup()
        XCTAssertTrue(share(app).waitForExistence(timeout: 20), "the question follows setup's pages\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "setup waits for an answer")
        assertSaysWhatIsSent(app)
        let accept = share(app).frame, refuse = decline(app).frame
        XCTAssertEqual(accept.height, refuse.height, accuracy: 0.5, "the two answers are the same height")
        XCTAssertEqual(accept.width, refuse.width, accuracy: 0.5, "the two answers are the same width")
        XCTAssertTrue(decline(app).isHittable, "declining takes one tap, with no scrolling")
        XCTAssertTrue(share(app).isHittable)
        capture(app, "asked-light")
        decline(app).tap()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15), "declining ends setup\n\(app.debugDescription)")
        capture(app, "declined-home")
        app.terminate()

        app = launch(["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings"], forget: false)
        XCTAssertEqual(settingsSwitchValue(app), "0", "the stored answer is off after a relaunch")
        capture(app, "declined-settings-after-relaunch")
        app.terminate()
    }

    /// Accepting is stored the same way, and Settings shows the switch on after a relaunch.
    @MainActor
    func testAcceptingIsStored() {
        var app = launch(Self.firstRun + ["-cmux-mobile-setup-step", "diagnostics"], forget: true, look: "dark")
        XCTAssertTrue(share(app).waitForExistence(timeout: 30), "the question\n\(app.debugDescription)")
        capture(app, "asked-dark")
        share(app).tap()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15), "accepting ends setup\n\(app.debugDescription)")
        app.terminate()

        app = launch(["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings"], forget: false, look: "dark")
        XCTAssertEqual(settingsSwitchValue(app), "1", "the stored answer is on after a relaunch")
        capture(app, "accepted-settings-after-relaunch")
        app.terminate()
    }

    /// A stored choice, either one, is kept: setup run again (another account on this iPhone, a relaunch
    /// mid-setup, an update) never asks a second time.
    @MainActor
    func testAStoredChoiceIsNeverAskedAgain() {
        for (answer, look) in [("decline", "light"), ("share", "dark")] {
            var app = launch(Self.firstRun + ["-cmux-mobile-setup-step", "diagnostics"], forget: true, look: look)
            let button = app.buttons["setup.diagnostics.\(answer)"]
            XCTAssertTrue(button.waitForExistence(timeout: 30), "the question\n\(app.debugDescription)")
            button.tap()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 15))
            app.terminate()

            app = launch(Self.firstRun, forget: false, look: look)
            app.passFirstRunSetup()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20),
                          "setup ends with no question after \(answer)\n\(app.debugDescription)")
            XCTAssertFalse(share(app).exists, "not asked again after \(answer)")
            capture(app, "not-asked-again-after-\(answer)")
            app.terminate()
        }
    }

    /// Leaving the question unanswered stores nothing: the next setup asks again, and Settings still has
    /// no stored answer to show as the person's.
    @MainActor
    func testAnUnansweredQuestionStoresNothing() {
        var app = launch(Self.firstRun + ["-cmux-mobile-setup-step", "diagnostics"], forget: true)
        XCTAssertTrue(share(app).waitForExistence(timeout: 30), "the question\n\(app.debugDescription)")
        app.terminate()

        // A plain first run, not the page by name: it shows only because no choice is stored.
        app = launch(Self.firstRun, forget: false)
        app.passFirstRunSetup()
        XCTAssertTrue(share(app).waitForExistence(timeout: 20), "asked again: nothing was stored\n\(app.debugDescription)")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "setup waits for an answer")
        capture(app, "asked-again-unanswered")
        app.terminate()
    }

    /// A build with no Share diagnostics switch (a development build here; cmux INTERNAL and cmux team
    /// accounts follow the same rule, `DiagnosticsOptInOfferTests`) has no question.
    @MainActor
    func testABuildWithNoSwitchIsNeverAsked() {
        let app = launch(Self.firstRun, choice: false, forget: true)
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20), "setup ends with no question\n\(app.debugDescription)")
        XCTAssertFalse(share(app).exists)
        capture(app, "not-asked-no-switch")
        app.terminate()
    }

    /// The page at an accessibility text size: both answers stay reachable, the words scroll above them.
    @MainActor
    func testCaptureAccessibilityText() {
        for look in ["light", "dark"] {
            let app = launch(Self.firstRun + ["-cmux-mobile-setup-step", "diagnostics",
                                              "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"],
                             forget: true, look: look)
            XCTAssertTrue(share(app).waitForExistence(timeout: 30), "the question\n\(app.debugDescription)")
            XCTAssertTrue(share(app).isHittable && decline(app).isHittable, "both answers on screen at a large text size")
            capture(app, "asked-ax-\(look)")
            app.swipeUp()
            capture(app, "asked-ax-\(look)-scrolled")
            app.terminate()
        }
    }

    /// The page in two of the app's other languages (one right to left): the answers carry the catalog's words.
    @MainActor
    func testCaptureTranslations() {
        for (language, locale, accept, refuse) in [("ja", "ja_JP", "診断情報を共有", "共有しない"), ("ar", "ar_SA", "مشاركة بيانات التشخيص", "عدم المشاركة"),
                                                   ("de", "de_DE", "Diagnosedaten teilen", "Nicht teilen")] {
            let app = launch(Self.firstRun + ["-cmux-mobile-setup-step", "diagnostics"], forget: true,
                             language: ["-AppleLanguages", "(\(language))", "-AppleLocale", locale])
            XCTAssertTrue(share(app).waitForExistence(timeout: 30), "the question\n\(app.debugDescription)")
            XCTAssertEqual(share(app).label, accept)
            XCTAssertEqual(decline(app).label, refuse)
            capture(app, "asked-\(language)")
            app.terminate()
        }
    }

    @MainActor
    private func assertSaysWhatIsSent(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        func text(_ id: String) -> String { app.descendants(matching: .any)[id].firstMatch.label }
        let sent = text("setup.diagnostics.fact.sent")
        for word in ["Usage", "performance", "crash", "connection"] {
            XCTAssertTrue(sent.contains(word), "what is sent names \(word): \(sent)", file: file, line: line)
        }
        let location = text("setup.diagnostics.fact.location")
        XCTAssertTrue(location.contains("IP address") && location.contains("approximate location"), location, file: file, line: line)
        XCTAssertTrue(text("setup.diagnostics.fact.excluded").contains("Terminal content"), file: file, line: line)
        XCTAssertTrue(text("setup.diagnostics.settings").contains("Settings"), file: file, line: line)
        XCTAssertTrue(app.descendants(matching: .any)["setup.diagnostics.policy"].firstMatch.exists, "the privacy policy link", file: file, line: line)
        XCTAssertEqual(share(app).label, "Share diagnostics", file: file, line: line)
        XCTAssertEqual(decline(app).label, "Don’t share", file: file, line: line)
    }

    /// Settings' Share diagnostics switch, scrolled to.
    @MainActor
    private func settingsSwitchValue(_ app: XCUIApplication) -> String? {
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "Settings\n\(app.debugDescription)")
        let choice = app.switches["settings.diagnostics.share"].firstMatch
        for _ in 0..<12 where !(choice.exists && choice.isHittable) { app.swipeUp(velocity: 500) }
        XCTAssertTrue(choice.exists, "Settings has the switch\n\(app.debugDescription)")
        return choice.value as? String
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "diagnostics-onboarding~~\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
