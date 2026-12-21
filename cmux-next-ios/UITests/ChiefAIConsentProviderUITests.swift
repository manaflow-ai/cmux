import XCTest

/// Films Chief's AI question (App Review 5.1.2(i)): it names the company of the engine Chief runs
/// on, as the Mac reports it, and it is asked once per installation of the app. The mock Chief
/// reports the engine a launch names (`-cmuxMobile.chief.mockHarness`); a relaunch with another one
/// is the phone on another Mac whose Chief runs that engine.
///
/// 1. The first send on the install (Claude Code, Chief's default): the question names Anthropic
///    (Claude). Agree and Send sends.
/// 2. Another Mac whose Chief runs Codex: not asked again.
/// 3. A Mac whose engine the phone has not read yet: not asked.
/// 4. An endpoint the person added (cmux models): not asked.
/// 5. Sign out in Settings, sign in again, a Chief on Gemini: not asked.
/// 6. Chief's info page: sharing on; turned off, the next send asks again.
/// 7. The App Review demo account: its Chief shares nothing with any AI and asks nothing; its info
///    page names what a default Chief uses.
///
/// The evidence is the run's screen video and these screenshots; the waits pace the video.
final class ChiefAIConsentProviderUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheQuestionIsAskedOnceForTheInstall() throws {
        // 1. The argument shadows any stored answer: this launch is a fresh install, unasked.
        var app = launchChief(harness: "claude", extra: ["-cmuxMobile.chief.aiSharingConsent", "NO"])
        let alert = send("Hello Chief (Claude)", in: app)
        expect(alert, names: ["Anthropic (Claude)"], not: ["OpenAI", "Google"])
        shot(app, "1-first-send-asks")
        alert.buttons["Agree and Send"].tap()
        expectSent("Hello Chief (Claude)", in: app)
        shot(app, "1-first-send-sent")
        app.terminate()

        // 2-4. Other Macs' Chiefs: another company, an engine not read yet, an endpoint.
        for (step, harness) in [(2, "codex"), (3, "none"), (4, "cmux-models")] {
            app = launchChief(harness: harness)
            sendUnasked("Hello Chief (\(harness))", in: app)
            shot(app, "\(step)-\(harness)-not-asked")
            app.terminate()
        }

        // 5. Sign out in Settings; the next launch signs in again, on a Chief on Gemini.
        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += english + ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                          "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "account"]
        app.launch()
        chooseTeamIfAsked(app)
        let signOut = app.buttons["settings.logout"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 40), "Settings > Account shows Sign out\n\(app.debugDescription)")
        for _ in 0..<6 where !signOut.isHittable { app.windows.firstMatch.swipeUp(velocity: .slow) }
        signOut.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'settings.logout'", "Sign out")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "the sign-out confirmation\n\(app.debugDescription)")
        confirm.tap()
        XCTAssertTrue(app.buttons["Continue with email"].waitForExistence(timeout: 15), "signed out to Welcome\n\(app.debugDescription)")
        shot(app, "5-signed-out")
        app.terminate()
        app = launchChief(harness: "gemini", afterSignOut: true)
        sendUnasked("Hello Chief (Gemini), signed in again", in: app)
        shot(app, "5-signed-in-again-not-asked")
        app.terminate()

        // 6. Chief's info page: sharing on; turned off, the next send asks again.
        app = launchChief(harness: "claude")
        openInfo(app)
        let toggle = app.switches["chief.settings.aiConsent"]
        XCTAssertEqual(toggle.value as? String, "1", "agreed on this install: sharing on")
        shot(app, "6-info-on")
        // A person flips a switch by its knob (a tap on the row's middle does nothing on iOS).
        let knob = toggle.switches.firstMatch
        if knob.exists, knob.isHittable { knob.tap() } else { toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap() }
        XCTAssertEqual(toggle.value as? String, "0")
        pause(1)
        shot(app, "6-info-off")
        let back = app.navigationBars.buttons["BackButton"]
        (back.exists ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 10), "back in the conversation\n\(app.debugDescription)")
        let again = send("After turning it off", in: app)
        expect(again, names: ["Anthropic (Claude)"], not: ["OpenAI"])
        shot(app, "6-asks-again-after-off")
        again.buttons["Not Now"].tap()
        app.terminate()

        // 7. The App Review demo account, unasked: no question, a reply, and its info page.
        app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1"
        app.launchArguments += english + ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "chief", "-cmux-mobile-no-restore",
                                          "-cmuxMobile.chief.aiSharingConsent", "NO"]
        app.launch()
        // The Chief tab's root is the demo Mac's Chief: its message box, no list in front of it.
        let demoField = composer(app)
        XCTAssertTrue(demoField.waitForExistence(timeout: 30), "the Chief tab opens on the demo Mac's Chief\n\(app.debugDescription)")
        demoField.tap()
        demoField.typeText("What can you do?")
        app.buttons["conversation.composer.send"].tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 3), "the demo Chief shares nothing: no question\n\(app.debugDescription)")
        expectSent("What can you do?", in: app)
        pause(4)
        shot(app, "7-demo-no-ask-reply")
        openInfo(app)
        shot(app, "7-demo-info-footer")
        app.terminate()
    }

    /// The question per engine (Claude, Codex, Gemini, an endpoint) and Chief's info footer in dark
    /// appearance, for the run on the narrow iPhone 16e. Each launch is unasked; nothing is agreed.
    @MainActor
    func testTheQuestionsInDark() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        let cases: [(harness: String, names: [String], not: [String])] = [
            ("claude", ["Anthropic (Claude)"], ["OpenAI", "Google"]),
            ("codex", ["OpenAI (Codex)", "Anthropic (Claude)"], ["Google"]),
            ("gemini", ["Google (Gemini)", "Anthropic (Claude)"], ["OpenAI"]),
            ("cmux-models", ["the AI service of the coding agent Chief uses on your Mac"], ["Anthropic", "OpenAI", "Google"]),
        ]
        for (index, item) in cases.enumerated() {
            let app = launchChief(harness: item.harness,
                                  extra: ["-cmuxMobile.chief.aiSharingConsent", "NO", "-cmuxMobile.settings.appearance", "dark"])
            let alert = send("Hello Chief", in: app)
            expect(alert, names: item.names, not: item.not)
            shot(app, "dark-\(index + 1)-\(item.harness)-asks")
            alert.buttons["Not Now"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
            if item.harness == "codex" {
                openInfo(app)
                shot(app, "dark-2-codex-info-footer")
            }
            app.terminate()
        }
    }

    private let english = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

    /// The mock Chief, open, on an engine of `harness`.
    @MainActor
    private func launchChief(harness: String, extra: [String] = [], afterSignOut: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += english + ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                          "-cmux-mobile-demo", "chief-open", "-cmuxMobile.chief.mockHarness", harness] + extra
        app.launch()
        if afterSignOut { chooseTeamIfAsked(app) }
        XCTAssertTrue(composer(app).waitForExistence(timeout: 30), "Chief opens\n\(app.debugDescription)")
        pause(1.5)
        return app
    }

    /// A sign-in can ask for the team first (as Settings' sign-out tests do): the mock account's.
    @MainActor
    private func chooseTeamIfAsked(_ app: XCUIApplication) {
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 3), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
    }

    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["conversation.composer.text"]
    }

    /// Types `text`, taps Send and returns the question that comes up.
    @MainActor
    private func send(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let field = composer(app)
        field.tap()
        field.typeText(text)
        app.buttons["conversation.composer.send"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "the send asks first\n\(app.debugDescription)")
        XCTAssertTrue(alert.staticTexts["Chief Uses AI"].exists, "the title the App Review notes cite")
        XCTAssertTrue(alert.buttons["Agree and Send"].exists, "the button the App Review notes cite")
        pause(1.5)
        return alert
    }

    /// Types `text`, taps Send: it goes with no question.
    @MainActor
    private func sendUnasked(_ text: String, in app: XCUIApplication) {
        let field = composer(app)
        field.tap()
        field.typeText(text)
        app.buttons["conversation.composer.send"].tap()
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 3), "agreed on this install: no question\n\(app.debugDescription)")
        expectSent(text, in: app)
    }

    @MainActor
    private func expect(_ alert: XCUIElement, names: [String], not others: [String]) {
        let text = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
        for name in names { XCTAssertTrue(text.contains(name), "the question names \(name): \(text)") }
        for other in others { XCTAssertFalse(text.contains(other), "the question does not name \(other): \(text)") }
    }

    @MainActor
    private func expectSent(_ text: String, in app: XCUIElement) {
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        XCTAssertTrue(messages.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: 10),
                      "\(text) sent\n\(app.debugDescription)")
        pause(1.5)
    }

    /// Chief's info page, scrolled to "Share Messages with AI" and its footer.
    @MainActor
    private func openInfo(_ app: XCUIApplication) {
        let name = app.descendants(matching: .any)["conversation.header.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10), "Chief's name opens its info\n\(app.debugDescription)")
        if name.isHittable { name.tap() } else { name.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        let toggle = app.switches["chief.settings.aiConsent"]
        for _ in 0..<8 where !(toggle.exists && toggle.isHittable) {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(toggle.exists, "Share Messages with AI\n\(app.debugDescription)")
        app.swipeUp(velocity: .slow)
        pause(1.5)
    }

    @MainActor
    private func pause(_ seconds: Double) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
