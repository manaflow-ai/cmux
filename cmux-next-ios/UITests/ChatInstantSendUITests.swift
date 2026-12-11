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
    /// the composer to send again.
    @MainActor func testARefusedMessageComesBackToTheComposer() {
        let app = launch("dark", history: true, refuses: true, delay: 4)
        let field = composer(app)
        focus(field, in: app)
        field.typeText("love y xoxo")
        mark("refused: tap")
        app.buttons["Send"].firstMatch.tap()
        let message = app.staticTexts["love y xoxo"].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 2.5), "shown before the Mac answers\n\(app.debugDescription)")
        attach(app, "refused-shown")
        let back = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "love y xoxo"), object: app.textViews["chat.composer.field"])
        XCTAssertEqual(XCTWaiter().wait(for: [back], timeout: 10), .completed, "the refused message is back in the composer\n\(app.debugDescription)")
        XCTAssertTrue(message.waitForNonExistence(timeout: 2), "and gone from the transcript")
        pause(1.5)
        attach(app, "refused-returned")
        attachTrace(app, "refused")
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

    @MainActor private func launch(_ look: String, history: Bool, refuses: Bool = false, delay: Double = 1.5, trace: Bool = false, extra: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ECHO_DELAY"] = String(delay)
        if history { app.launchEnvironment["CMUX_MOBILE_ECHO_HISTORY"] = "1" }
        if refuses { app.launchEnvironment["CMUX_MOBILE_ECHO"] = "refuse" }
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
