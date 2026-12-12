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
        attachTrace(app, "multiline")
        app.terminate()
    }

    @MainActor func testSendAtAccessibilityTextSize() {
        let app = launch("light", history: true, extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let field = composer(app)
        send("how are u", in: app, field: field, name: "large-type")
        waitForTurnEnd(app)
        attach(app, "large-type-after")
        attachTrace(app, "large-type")
        app.terminate()
    }

    /// The Mac takes 8 s to record the message: it is in the chat, once, long before that, the
    /// composer empty and the turn shown as started.
    @MainActor func testAMessageIsShownBeforeTheMacRecordsIt() {
        let app = launch("dark", history: true, delay: 8)
        let field = composer(app)
        focus(field, in: app)
        field.typeText("how are u")
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 3), "the send arrow\n\(app.debugDescription)")
        mark("slow Mac: tap")
        let tapped = Date()
        send.tap()
        let message = app.staticTexts.matching(NSPredicate(format: "label == %@", "how are u"))
        XCTAssertTrue(message.firstMatch.waitForExistence(timeout: 3), "shown at once\n\(app.debugDescription)")
        XCTAssertLessThan(Date().timeIntervalSince(tapped), 6, "shown before the Mac recorded it (8 s)")
        XCTAssertEqual(message.count, 1, "shown once")
        XCTAssertTrue(app.buttons["Stop"].firstMatch.waitForExistence(timeout: 2), "the turn shows as started\n\(app.debugDescription)")
        attach(app, "slow-mac-shown")
        pause(max(0, 9.5 - Date().timeIntervalSince(tapped)))
        mark("slow Mac: recorded")
        XCTAssertEqual(message.count, 1, "once after the Mac's record took its place\n\(app.debugDescription)")
        attach(app, "slow-mac-recorded")
        waitForTurnEnd(app)
        XCTAssertEqual(message.count, 1, "and once when the turn ended")
        attachTrace(app, "slow-mac")
        app.terminate()
    }

    /// The Mac refuses the message: it was shown at once, then leaves the transcript and is back in
    /// the composer; sent again from there it goes, once.
    @MainActor func testARefusedMessageComesBackToTheComposerAndGoesWhenSentAgain() {
        failedThenRetried(echo: "refuse", name: "refused")
    }

    /// The link is down and does not come back in time: the message waits in the transcript
    /// ("Waiting for <Mac>…"), then comes back to the composer with its text; sent again, it goes.
    @MainActor func testAMessageThatTimesOutComesBackAndGoesWhenSentAgain() {
        failedThenRetried(echo: "timeout", name: "timeout")
    }

    @MainActor private func failedThenRetried(echo: String, name: String) {
        let app = launch("dark", history: true, echo: echo, delay: 4)
        let field = composer(app)
        focus(field, in: app)
        field.typeText("love y xoxo")
        mark("\(name): tap")
        app.buttons["Send"].firstMatch.tap()
        let messages = app.staticTexts.matching(NSPredicate(format: "label == %@", "love y xoxo"))
        XCTAssertTrue(messages.firstMatch.waitForExistence(timeout: 2.5), "\(name): shown before the Mac answers\n\(app.debugDescription)")
        if echo == "timeout" {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Waiting for")).firstMatch.waitForExistence(timeout: 2),
                          "\(name): its working row says what it waits for\n\(app.debugDescription)")
        }
        attach(app, "\(name)-shown")
        let back = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "love y xoxo"), object: app.textViews["chat.composer.field"])
        XCTAssertEqual(XCTWaiter().wait(for: [back], timeout: 10), .completed, "\(name): the message is back in the composer\n\(app.debugDescription)")
        XCTAssertTrue(messages.firstMatch.waitForNonExistence(timeout: 2), "\(name): and gone from the transcript")
        pause(1.5)
        attach(app, "\(name)-returned")
        // Retry: the text never left the phone; the same send goes now.
        mark("\(name): retry")
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 3), "\(name): the returned draft can be sent\n\(app.debugDescription)")
        send.tap()
        XCTAssertTrue(messages.firstMatch.waitForExistence(timeout: 2.5), "\(name): shown again at once")
        pause(5.5)
        XCTAssertEqual(messages.count, 1, "\(name): in the chat once after the Mac recorded the retry\n\(app.debugDescription)")
        attach(app, "\(name)-retried")
        waitForTurnEnd(app)
        XCTAssertEqual(messages.count, 1, "\(name): once when the turn ended")
        app.terminate()
    }

    /// The link is down for 5 s: the message is in the transcript at once, waiting, and goes by
    /// itself when the Mac is back, once.
    @MainActor func testAMessageSentOfflineWaitsInTheTranscriptAndGoesWhenTheMacIsBack() {
        let app = launch("dark", history: true, echo: "offline", delay: 5)
        let field = composer(app)
        focus(field, in: app)
        field.typeText("how are u")
        mark("offline: tap")
        app.buttons["Send"].firstMatch.tap()
        let messages = app.staticTexts.matching(NSPredicate(format: "label == %@", "how are u"))
        let waiting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Waiting for")).firstMatch
        XCTAssertTrue(messages.firstMatch.waitForExistence(timeout: 2.5), "shown with no link\n\(app.debugDescription)")
        XCTAssertTrue(waiting.waitForExistence(timeout: 2), "its working row says what it waits for\n\(app.debugDescription)")
        XCTAssertEqual(messages.count, 1)
        attach(app, "offline-waiting")
        XCTAssertTrue(waiting.waitForNonExistence(timeout: 8), "the Mac is back: it went\n\(app.debugDescription)")
        pause(1.0)
        mark("offline: delivered")
        XCTAssertEqual(messages.count, 1, "delivered once: one message\n\(app.debugDescription)")
        attach(app, "offline-delivered")
        waitForTurnEnd(app)
        XCTAssertEqual(messages.count, 1, "once when the turn ended")
        app.terminate()
    }

    /// What does not fly is still drawn where it goes: a message sent while a turn runs (a steer
    /// or a queue row) and a message too long to fly (it folds).
    @MainActor func testMessagesSentWhileATurnRunsAndLongMessagesStillShow() {
        let app = launch("dark", history: true)
        let field = composer(app)
        send("test", in: app, field: field, name: "running-first")
        // While its turn runs: the next message steers it or waits in the queue.
        focus(field, in: app)
        field.typeText("also the tests")
        let sendButton = app.buttons["Send"].firstMatch
        XCTAssertTrue(sendButton.waitForExistence(timeout: 3), "a draft can be sent while a turn runs\n\(app.debugDescription)")
        sendButton.tap()
        let steer = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "also the tests"))
        XCTAssertTrue(steer.firstMatch.waitForExistence(timeout: 3), "a message sent while a turn runs shows at once\n\(app.debugDescription)")
        pause(1.5)
        attach(app, "while-running")
        waitForTurnEnd(app)
        pause(1.0)
        // Too long to fly: drawn where it rests, folded.
        let long = (1...14).map { "line \($0) of a long message that will not fit on a dozen lines" }.joined(separator: " ")
        focus(field, in: app)
        field.typeText(long)
        let sendLong = app.buttons["Send"].firstMatch
        XCTAssertTrue(sendLong.waitForExistence(timeout: 3))
        mark("long: tap")
        sendLong.tap()
        let shownLong = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "line 1 of a long message")).firstMatch
        XCTAssertTrue(shownLong.waitForExistence(timeout: 3), "a long message shows at once\n\(app.debugDescription)")
        pause(2.5)
        attach(app, "long-message")
        app.terminate()
    }

    @MainActor private func threeSends(_ look: String, history: Bool) {
        // The app's motion trace reads the call stack on every scroll write, which costs frames:
        // one run carries it (the flight's drawn frames); the others are judged by their video.
        let app = launch(look, history: history, trace: look == "dark" && !history)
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
        attachTrace(app, "\(look)-\(history ? "history" : "empty")")
        app.terminate()
    }

    /// Types `text` and taps send, then leaves the app alone while the message flies (a query
    /// snapshots the app on its main thread, and the flight's frames are what a `video` run
    /// measures), and checks it is in the chat once after the Mac's record took its place.
    @MainActor private func send(_ text: String, in app: XCUIApplication, field: XCUIElement, name: String) {
        focus(field, in: app)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(name): the keyboard comes up")
        field.typeText(text)
        let send = app.buttons["Send"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 3), "\(name): the send arrow\n\(app.debugDescription)")
        let center = CGPoint(x: send.frame.midX, y: send.frame.midY)
        pause(1.2)
        mark("\(name) tap")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x, dy: center.y)).tap()
        pause(2.6)
        mark("\(name) recorded")
        let message = app.staticTexts.matching(NSPredicate(format: "label == %@", text))
        XCTAssertEqual(message.count, 1, "\(name): in the chat once after the Mac's record\n\(app.debugDescription)")
        let composer = app.textViews["chat.composer.field"]
        XCTAssertTrue(!composer.exists || ((composer.value as? String) ?? "").isEmpty, "\(name): the field emptied")
        attach(app, name)
    }

    @MainActor private func waitForTurnEnd(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["Stop"].firstMatch.waitForNonExistence(timeout: 60), "the demo agent's turn ends\n\(app.debugDescription)")
        pause(0.8)
    }

    /// The chat's composer field. A chat with turns opens with the composer as one line
    /// (`agentChat.composer.collapsed`): `focus` opens it.
    @MainActor private func composer(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textViews["chat.composer.field"]
        let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !field.exists, !collapsed.exists { pause(0.25) }
        XCTAssertTrue(field.exists || collapsed.exists, "the chat's composer\n\(app.debugDescription)")
        pause(1.0)
        return field
    }

    @MainActor private func launch(_ look: String, history: Bool, echo: String? = nil, delay: Double = 1.5, trace: Bool = false, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ECHO_DELAY"] = String(delay)
        if history { app.launchEnvironment["CMUX_MOBILE_ECHO_HISTORY"] = "1" }
        if let echo { app.launchEnvironment["CMUX_MOBILE_ECHO"] = echo }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", "instant-send",
                                "-devswitch.features.voice", "off"] + (trace ? ["-cmux-mobile-kbd-pin-trace"] : []) + extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    /// Taps until the field has the keyboard (a first tap can land while the chat still settles).
    /// With the keyboard down in a chat with turns the composer is one line (`agentChat.composer.collapsed`);
    /// a tap opens it.
    @MainActor private func focus(_ field: XCUIElement, in app: XCUIApplication) {
        if !field.exists {
            let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
            if collapsed.waitForExistence(timeout: 5) { collapsed.tap() }
            XCTAssertTrue(field.waitForExistence(timeout: 5), "the composer opens\n\(app.debugDescription)")
        }
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
    }

    /// The app's motion trace (`-cmux-mobile-kbd-pin-trace`): every frame of each flight as drawn
    /// (`sendframe`), the transcript's scroll under it, the keyboard's notifications.
    @MainActor private func attachTrace(_ app: XCUIApplication, _ name: String) {
        let probe = app.staticTexts["debug.kbd-pin"]
        guard probe.exists else { return }
        let line = probe.value as? String ?? ""
        guard let file = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let trace = try? String(contentsOfFile: String(file).replacingOccurrences(of: "%20", with: " "), encoding: .utf8) else {
            XCTContext.runActivity(named: "trace unreadable (\(line.prefix(200)))") { _ in }
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "instant-send-trace-\(name).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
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
