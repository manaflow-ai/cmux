import XCTest

/// Aziz, 2026-12-03 (I28): "I can't even kickstart sessions unless the session is started on mac."
/// An agent tab no one sent a message in now starts from the phone's first message
/// (`-cmux-mobile-demo start-on-send`, a scripted Mac's `agent-session-start`, then the demo
/// agent): the message shows at once with "Starting Claude…", the chat streams, and its approval
/// is answered on the phone. The other scripts cover the home-folder question, a folder above
/// home and a failed start (the draft comes back), an offline Mac and an older Mac (nothing until
/// Send, then one line: I51). Every state is captured light and dark.
final class AgentChatStartOnSendUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testFirstMessageStartsTheChatFromThePhoneAndItsApprovalIsAnswered() {
        for dark in [false, true] {
            // A long start, so "Starting Claude…" is on screen long enough to be read and pictured.
            let app = launch("bound", dark: dark, pause: "6")
            let mode = dark ? "dark" : "light"
            attach(app, "unbound-\(mode)")
            send("Fix the failing build", in: app)
            // At once: the person's message and the start's words, before the Mac answered.
            XCTAssertTrue(app.staticTexts["Fix the failing build"].waitForExistence(timeout: 3), "the message shows at once\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "Starting Claude").waitForExistence(timeout: 4), "the turn says it is starting\n\(app.debugDescription)")
            attach(app, "starting-\(mode)")
            // The chat runs on the started session: the agent streams, then asks.
            let allow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow'")).firstMatch
            XCTAssertTrue(text(app, "Starting Claude").waitForNonExistence(timeout: 20), "the start ends\n\(app.debugDescription)")
            attach(app, "streaming-\(mode)")
            XCTAssertTrue(allow.waitForExistence(timeout: 60), "the agent's approval shows on the phone\n\(app.debugDescription)")
            attach(app, "approval-\(mode)")
            allow.tap()
            XCTAssertTrue(allow.waitForNonExistence(timeout: 20), "the approval is answered\n\(app.debugDescription)")
            attach(app, "approval-answered-\(mode)")
            app.terminate()
        }
    }

    @MainActor
    func testTheHomeFolderAsksFirstAsOnTheMac() {
        for dark in [false, true] {
            let app = launch("home", dark: dark)
            let mode = dark ? "dark" : "light"
            send("Tidy my dotfiles", in: app)
            let useHome = app.buttons["Use Home Folder"].firstMatch
            XCTAssertTrue(useHome.waitForExistence(timeout: 20), "the home-folder question shows\n\(app.debugDescription)")
            XCTAssertTrue(text(app, "Start in your home folder?").exists, "it asks as the Mac does\n\(app.debugDescription)")
            attach(app, "home-ask-\(mode)")
            useHome.tap()
            XCTAssertTrue(useHome.waitForNonExistence(timeout: 10), "the question is answered")
            XCTAssertTrue(text(app, "Starting Claude").waitForNonExistence(timeout: 30), "the chat starts in home\n\(app.debugDescription)")
            attach(app, "home-started-\(mode)")
            app.terminate()
        }
    }

    @MainActor
    func testAFolderAboveHomeGivesTheDraftBack() {
        for dark in [false, true] {
            let app = launch("above-home", dark: dark)
            let mode = dark ? "dark" : "light"
            send("Look around", in: app)
            XCTAssertTrue(text(app, "can’t start in /Users").waitForExistence(timeout: 20), "the Mac's words show\n\(app.debugDescription)")
            XCTAssertEqual(composerText(app), "Look around", "the draft came back\n\(app.debugDescription)")
            attach(app, "above-home-\(mode)")
            app.terminate()
        }
    }

    @MainActor
    func testAFailedStartGivesTheDraftBack() {
        for dark in [false, true] {
            let app = launch("fail", dark: dark)
            let mode = dark ? "dark" : "light"
            send("Ship it", in: app)
            XCTAssertTrue(text(app, "isn’t installed").waitForExistence(timeout: 20)
                          || text(app, "isn't installed").waitForExistence(timeout: 1), "the Mac's reason shows\n\(app.debugDescription)")
            XCTAssertEqual(composerText(app), "Ship it", "the draft came back\n\(app.debugDescription)")
            XCTAssertFalse(app.buttons["Retry"].exists, "no failed turn: the message never ran\n\(app.debugDescription)")
            attach(app, "error-\(mode)")
            app.terminate()
        }
    }

    @MainActor
    func testAnOfflineMacHoldsTheMessage() {
        for dark in [false, true] {
            let app = launch("stay-offline", dark: dark, pause: "1")
            let mode = dark ? "dark" : "light"
            send("Run the tests", in: app)
            XCTAssertTrue(text(app, "Waiting for MacBook Pro").waitForExistence(timeout: 15), "it waits for the Mac\n\(app.debugDescription)")
            XCTAssertTrue(app.staticTexts["Run the tests"].exists, "the message stays in the chat")
            attach(app, "offline-mac-\(mode)")
            app.terminate()
        }
    }

    /// I51 (Aziz, 2026-12-03): the tab opens with the new-chat prompt and the composer only: no
    /// glyph above the prompt, no "hasn't started" notice above the composer.
    @MainActor
    func testAnUnstartedTabOpensWithOnlyItsPromptAndComposer() {
        for dark in [false, true] {
            let app = launch("bound", dark: dark)
            let mode = dark ? "dark" : "light"
            XCTAssertTrue(app.descendants(matching: .any)["agentChat.emptyState"].firstMatch.waitForExistence(timeout: 20),
                          "the new-chat prompt\n\(app.debugDescription)")
            assertNoStartNotice(app)
            attach(app, "unstarted-open-\(mode)")
            app.terminate()
        }
    }

    /// I51: an older Mac shows nothing on open either; its one line comes after Send, with the
    /// message back in the composer.
    @MainActor
    func testAnOlderMacSaysNothingUntilSendThenKeepsTheDraft() {
        for dark in [false, true] {
            let app = launch("older", dark: dark)
            let mode = dark ? "dark" : "light"
            let field = app.textViews["chat.composer.field"]
            let collapsed = app.buttons["agentChat.composer.collapsed"]
            XCTAssertTrue(field.waitForExistence(timeout: 20) || collapsed.exists, "the composer\n\(app.debugDescription)")
            assertNoStartNotice(app)
            attach(app, "older-mac-open-\(mode)")
            send("Hello", in: app)
            XCTAssertTrue(text(app, "Update cmux on MacBook Pro").waitForExistence(timeout: 10), "the one line after Send\n\(app.debugDescription)")
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            let kept = NSPredicate(format: "value == 'Hello'")
            XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: kept, object: field)], timeout: 10), .completed,
                           "the draft stays\n\(app.debugDescription)")
            XCTAssertFalse(text(app, "hasn").exists, "never the old notice\n\(app.debugDescription)")
            attach(app, "older-mac-after-send-\(mode)")
            app.terminate()
        }
    }

    // MARK: Helpers

    /// No notice that the agent hasn't started, by its words or by the error capsule's place,
    /// held for a moment (the old one came in the chat's first batch).
    @MainActor
    private func assertNoStartNotice(_ app: XCUIApplication) {
        let notice = NSPredicate(format: "label CONTAINS[c] 'hasn' OR label CONTAINS[c] 'Send the first message' OR label CONTAINS[c] 'Update cmux'")
        let shown = app.descendants(matching: .any).matching(notice).firstMatch
        XCTAssertFalse(shown.waitForExistence(timeout: 3), "no start notice before a Send\n\(app.debugDescription)")
    }

    @MainActor
    private func launch(_ script: String, dark: Bool, pause: String = "2") -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_START_SCRIPT"] = script
        app.launchEnvironment["CMUX_MOBILE_START_PAUSE"] = pause
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "start-on-send",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor
    private func send(_ message: String, in app: XCUIApplication) {
        let collapsed = app.buttons["agentChat.composer.collapsed"]
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 20), collapsed.exists { collapsed.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        field.typeText(message)
        app.buttons["Send"].firstMatch.tap()
    }

    /// The composer's text, opening the composer when the chat shows it collapsed.
    @MainActor
    private func composerText(_ app: XCUIApplication) -> String? {
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 5) {
            let collapsed = app.buttons["agentChat.composer.collapsed"]
            if collapsed.exists { collapsed.tap() }
        }
        guard field.waitForExistence(timeout: 10) else { return nil }
        return field.value as? String
    }

    @MainActor
    private func text(_ app: XCUIApplication, _ fragment: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
