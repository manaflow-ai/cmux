import XCTest

/// Chief with no link to its Mac (Aziz, 2026-12-13: "I should be shown whatever is stored on
/// disk (the last pages stored, at the very least the last page should be present)").
///
/// - The phone keeps the conversation's newest messages: they show, and nothing is said about
///   the connection (`chief-kept-no-mac`).
/// - The phone keeps none of it: the conversation waits for the Mac with its spinner and the
///   header's "Connecting…" line, and nothing covers it (`chief-nothing-kept-no-mac`; Aziz,
///   2026-12-14, on a "Not Connected" view tried in its place: "I actually preferred a spinner
///   that never ends").
///
/// Mock data; each state is attached as a screenshot.
final class ChiefWithoutMacUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The phone keeps the conversation's newest messages: they show with no Mac connected, with
    /// no spinner and no toast over them. Light and dark.
    @MainActor
    func testKeptMessagesShowWithNoMac() {
        for look in ["light", "dark"] {
            let app = launch("chief-kept-no-mac", look: look)
            defer { app.terminate() }
            XCTAssertTrue(app.cells["conversation.message.kept-3"].firstMatch.waitForExistence(timeout: 30),
                          "the kept messages (\(look))\n\(app.debugDescription)")
            XCTAssertTrue(app.cells["conversation.message.kept-0"].firstMatch.exists, "from the first kept one (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["conversation.initialLoading"].firstMatch.isHittable, "no spinner (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["chief.unavailable"].firstMatch.exists, "no toast or bar (\(look))")
            XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.exists, "the message box stays (\(look))")
            pause(1)
            attach(app, "chief-kept-no-mac-\(look)")
        }
    }

    /// Nothing kept, no Mac connected: the spinner turns and the header says "Connecting…", with
    /// the message box under it and nothing else in the conversation's place. Light and dark.
    @MainActor
    func testNothingKeptWaitsWithTheSpinner() {
        for look in ["light", "dark"] {
            let app = launch("chief-nothing-kept-no-mac", look: look)
            defer { app.terminate() }
            let spinner = app.descendants(matching: .any)["conversation.initialLoading"].firstMatch
            XCTAssertTrue(spinner.waitForExistence(timeout: 30), "the spinner (\(look))\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts["Connecting…"].firstMatch.waitForExistence(timeout: 30),
                          "the header says Connecting (\(look))\n\(app.debugDescription)")
            // It is still there after a while: nothing takes its place.
            pause(3)
            XCTAssertTrue(spinner.exists, "the spinner stays (\(look))\n\(app.debugDescription)")
            XCTAssertEqual(app.cells.matching(NSPredicate(format: "identifier BEGINSWITH 'conversation.message.'")).count, 0,
                           "no message of another conversation (\(look))\n\(app.debugDescription)")
            XCTAssertFalse(app.buttons["Try Again"].firstMatch.exists, "no empty state in its place (\(look))")
            XCTAssertFalse(app.descendants(matching: .any)["chief.unavailable"].firstMatch.exists, "no toast or bar (\(look))")
            XCTAssertTrue(app.textViews["conversation.composer.text"].firstMatch.exists, "the message box stays (\(look))")
            attach(app, "chief-nothing-kept-no-mac-\(look)")
        }
    }

    @MainActor
    private func launch(_ demo: String, look: String = "light") -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.chief.aiSharingConsent", "YES",
                                "-cmux-mobile-demo", demo]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
