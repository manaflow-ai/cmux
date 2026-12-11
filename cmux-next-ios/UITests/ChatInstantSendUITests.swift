import XCTest

/// Aziz, 2026-12-11, with a recording of the ChatGPT iPhone app sending three messages: "I want to
/// see my message appear in the gui instantly and with the same animation as chatgpt here." A sent
/// message is in the transcript at once, before the Mac records it, and flies there from the
/// composer's field (`ChatSendMotion`).
///
/// The demo Mac of `-cmux-mobile-demo instant-send` records each message late (1.5 s here), so every
/// case sees the message on screen while the Mac has not answered, then the Mac's record taking its
/// place: one message, never two. Each case prints `SEND-MARK` lines with the wall clock, to find
/// each send in a `video` run; the recording's frames are what
/// `reports/latency-20261211/instant-send.html` (cmuxterm-hq) compares with ChatGPT's.
final class ChatInstantSendUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// The recording's three sends in an empty chat, dark as recorded.
    @MainActor func testThreeSendsDark() { threeSends("dark", history: false) }

    @MainActor func testThreeSendsLight() { threeSends("light", history: false) }

    /// The same in a chat with turns already: the older turns scroll away over the top.
    @MainActor func testThreeSendsInAChatWithHistoryDark() { threeSends("dark", history: true) }

    @MainActor func testThreeSendsInAChatWithHistoryLight() { threeSends("light", history: true) }

    /// A message of several lines, and the largest text size.
    @MainActor func testMultilineSend() {
        let app = launch("dark", history: true)
        let field = composer(app)
        let text = "first line of a longer message that wraps in the bubble, second line, and a third one to be sure it does"
        send(text, in: app, field: field, name: "multiline")
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", text)).count, 1, "one message\n\(app.debugDescription)")
        waitForTurnEnd(app)
        attach(app, "multiline-after")
        app.terminate()
    }

    @MainActor func testSendAtAccessibilityTextSize() {
        let app = launch("light", history: true, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let field = composer(app)
        send("how are u", in: app, field: field, name: "large-type")
        waitForTurnEnd(app)
        attach(app, "large-type-after")
        app.terminate()
    }

    /// The Mac refuses the message: it was shown at once, then leaves the transcript and is back in
    /// the composer to send again.
    @MainActor func testARefusedMessageComesBackToTheComposer() {
        let app = launch("dark", history: true, refuses: true)
        let field = composer(app)
        mark("refused: send")
        field.typeText("love y xoxo")
        app.buttons["Send"].firstMatch.tap()
        let message = app.staticTexts["love y xoxo"].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 1), "shown before the Mac answers\n\(app.debugDescription)")
        pause(0.9)
        attach(app, "refused-shown")
        let back = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "love y xoxo"), object: app.textViews["chat.composer.field"])
        XCTAssertEqual(XCTWaiter().wait(for: [back], timeout: 6), .completed, "the refused message is back in the composer\n\(app.debugDescription)")
        XCTAssertTrue(message.waitForNonExistence(timeout: 2), "and gone from the transcript")
        pause(1.5)
        attach(app, "refused-returned")
        app.terminate()
    }

    @MainActor private func threeSends(_ look: String, history: Bool) {
        let app = launch(look, history: history)
        let field = composer(app)
        attach(app, "\(look)-before")
        for (index, text) in ["test", "how are u", "love y xoxo"].enumerated() {
            send(text, in: app, field: field, name: "\(look)-send\(index + 1)")
            waitForTurnEnd(app)
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", text)).count, 1,
                           "\(look): \(text) is in the chat once after the Mac recorded it\n\(app.debugDescription)")
            pause(0.6)
        }
        attach(app, "\(look)-after")
        app.terminate()
    }

    /// Types `text`, taps send, and checks the message is on screen while the Mac still holds its
    /// record back, once.
    @MainActor private func send(_ text: String, in app: XCUIApplication, field: XCUIElement, name: String) {
        focus(field)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(name): the keyboard comes up")
        field.typeText(text)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 3), "\(name): the send arrow\n\(app.debugDescription)")
        pause(1.0)
        mark("\(name) tap")
        let tapped = Date()
        send.tap()
        let message = app.staticTexts.matching(NSPredicate(format: "label == %@", text))
        XCTAssertTrue(message.firstMatch.waitForExistence(timeout: 1), "\(name): shown at once\n\(app.debugDescription)")
        XCTAssertLessThan(Date().timeIntervalSince(tapped), 1.4, "\(name): shown before the Mac recorded it (1.5 s)")
        XCTAssertEqual(message.count, 1, "\(name): shown once")
        XCTAssertEqual((app.textViews["chat.composer.field"].value as? String) ?? "", "", "\(name): the field emptied")
        // Through the Mac's record taking the shown message's place.
        pause(2.2)
        mark("\(name) recorded")
        XCTAssertEqual(message.count, 1, "\(name): still once after the Mac's record\n\(app.debugDescription)")
        attach(app, name)
    }

    @MainActor private func waitForTurnEnd(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["Stop"].firstMatch.waitForNonExistence(timeout: 60), "the demo agent's turn ends\n\(app.debugDescription)")
        pause(0.8)
    }

    @MainActor private func composer(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["chat.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the chat's composer\n\(app.debugDescription)")
        pause(1.0)
        return field
    }

    @MainActor private func launch(_ look: String, history: Bool, refuses: Bool = false, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ECHO_DELAY"] = "1.5"
        if history { app.launchEnvironment["CMUX_MOBILE_ECHO_HISTORY"] = "1" }
        if refuses { app.launchEnvironment["CMUX_MOBILE_ECHO"] = "refuse" }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", "instant-send",
                                "-devswitch.features.voice", "off"] + extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Taps until the field has the keyboard (a first tap can land while the chat still settles).
    @MainActor private func focus(_ field: XCUIElement) {
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
    }

    /// A line in the step's console with the wall clock, to find each send in the video.
    private func mark(_ step: String) {
        print("SEND-MARK \(String(format: "%.3f", Date().timeIntervalSince1970)) \(step)")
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
