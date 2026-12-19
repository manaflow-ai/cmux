import XCTest

/// A send's frames, judged one by one (`ChatSendTransitionMeter`, read from the app's DEBUG trace).
///
/// A real Mac and an iPhone with Reduce Motion on showed, 2026-12-12, three sends of three with:
/// the keyboard gone in one frame; the older turns 210 pt lower for two frames, then replaced in
/// one frame by a view that showed only "Working"; the person's own message fading in after
/// "Working"; the send button drawn under the composer's lower corner. ChatInstantSendUITests
/// passed on that build: it looks at the screen before and after a send, never during one.
///
/// Each case sends from the software keyboard in a chat with turns and asserts, over every frame
/// of the second after each tap: the message is on screen no later than "Working"; the transcript
/// is never empty; the send button's frame is inside the composer's, at its trailing end; the older turns move by no
/// more than a spring's frame between frames; the keyboard goes down over more than one frame.
///
/// Run it twice: as is, and with Reduce Motion on in the simulator (the fleet step's
/// `reducemotion=1`), where a send is a cross-fade and the same rules hold.
final class ChatSendTransitionFramesUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// The demo Mac records the message 50 ms after the tap, as a Mac on the same network does:
    /// its record takes the shown message's place while the send is still being drawn.
    @MainActor func testSendsWithTheKeyboardUpLight() { sends("light", delay: 0.05) }

    @MainActor func testSendsWithTheKeyboardUpDark() { sends("dark", delay: 0.05) }

    /// The Mac records it 1.5 s later: the whole send is drawn from the message as the phone shows it.
    @MainActor func testSendsWithTheKeyboardUpAndASlowMacLight() { sends("light", delay: 1.5) }

    @MainActor func testSendsWithTheKeyboardUpAndASlowMacDark() { sends("dark", delay: 1.5) }

    @MainActor private func sends(_ look: String, delay: Double) {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_ECHO_DELAY"] = String(delay)
        app.launchEnvironment["CMUX_MOBILE_ECHO_HISTORY"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-demo", "instant-send",
                                "-devswitch.features.voice", "off",
                                "-cmux-mobile-kbd-pin-trace"]
        app.launch()
        app.passFirstRunSetup()
        let field = app.textViews["chat.composer.field"]
        let collapsed = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !field.exists, !collapsed.exists { pause(0.25) }
        XCTAssertTrue(field.exists || collapsed.exists, "the chat's composer\n\(app.debugDescription)")
        pause(1.0)
        let probe = app.staticTexts["debug.kbd-pin"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10), "the trace's probe (a DEBUG build with -cmux-mobile-kbd-pin-trace)")
        let texts = ["instant one", "instant two"]
        for (index, text) in texts.enumerated() {
            if !field.exists, collapsed.waitForExistence(timeout: 5) { collapsed.tap() }
            XCTAssertTrue(field.waitForExistence(timeout: 5), "the composer opens\n\(app.debugDescription)")
            for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
                field.tap()
                _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
            }
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(text): the keyboard comes up")
            field.typeText(text)
            let send = app.buttons["Send"].firstMatch
            XCTAssertTrue(send.waitForExistence(timeout: 3), "\(text): the send arrow\n\(app.debugDescription)")
            let center = CGPoint(x: send.frame.midX, y: send.frame.midY)
            // The app is left alone from before the tap until the judged second is over: a query
            // snapshots the app on its main thread.
            pause(1.2)
            print("SEND-MARK \(String(format: "%.3f", Date().timeIntervalSince1970)) frames-\(look)-\(delay)-\(index + 1) tap")
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x, dy: center.y)).tap()
            pause(2.2)
            let counts = Self.counts(probe.value as? String ?? "")
            let said = "\(look), Mac at \(delay) s, send \(index + 1) (\(counts.raw))"
            XCTAssertEqual(counts["st"], index + 1, "the trace judged this send: \(said)")
            XCTAssertGreaterThanOrEqual(counts["stf"] ?? 0, 12 * (index + 1), "at least 12 frames of each send were judged: \(said)")
            XCTAssertEqual(counts["stw"], 0, "\"Working\" is never on screen before the person's message: \(said)")
            // Reduce Motion: nothing flies, so the message is its own row, whole, no later than the
            // frame "Working" first shows in (the rule above). The composer's collapse is not
            // animated then, on base too: the keyboard and button rules are not this test's there.
            if counts["strm"] != 1 {
                XCTAssertEqual(counts["ste"], 0, "the transcript is never empty: \(said)")
                XCTAssertGreaterThanOrEqual(counts["stbf"] ?? 0, 8 * (index + 1), "the send button and the composer were read: \(said)")
                XCTAssertEqual(counts["stb"], 0, "the send button is drawn inside the composer: \(said)")
                XCTAssertEqual(counts["stba"], 0, "the send button stays at the composer's trailing end: \(said)")
                XCTAssertEqual(counts["stj"], 0, "the older turns never jump: \(said)")
                XCTAssertEqual(counts["stsj"], 0, "the sent message stays anchored through the inset transition: \(said)")
                XCTAssertEqual(counts["stk"], 0, "the keyboard is never gone in one frame: \(said)")
                XCTAssertGreaterThanOrEqual(counts["stkm"] ?? 0, 2 * (index + 1), "the keyboard goes down over more than one frame: \(said)")
            }
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", text)).count, 1, "\(text) is in the chat once\n\(app.debugDescription)")
            attach(app, "frames-\(look)-\(delay)-send\(index + 1)")
            XCTAssertTrue(app.buttons["Stop"].firstMatch.waitForNonExistence(timeout: 60), "the demo agent's turn ends\n\(app.debugDescription)")
            pause(1.0)
        }
        attachTrace(app, probe, "frames-\(look)-\(delay)")
        app.terminate()
    }

    /// The meter's counts in the probe's value (`st=2 stf=118 stw=0 ...`), and that part of it as text.
    private struct Counts {
        var values: [String: Int] = [:]
        var raw = ""
        subscript(key: String) -> Int? { values[key] }
    }

    private static func counts(_ value: String) -> Counts {
        var counts = Counts()
        var kept: [String] = []
        for word in value.split(separator: " ") {
            let pair = word.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].hasPrefix("st"), pair[0].count <= 5 else { continue }
            kept.append(String(word))
            if let number = Int(pair[1]) { counts.values[String(pair[0])] = number }
        }
        counts.raw = kept.joined(separator: " ")
        return counts
    }

    /// The app's trace: every frame of each send as read (`sn= sft= sm= sw= so= soy= sbtn= scard=`).
    @MainActor private func attachTrace(_ app: XCUIApplication, _ probe: XCUIElement, _ name: String) {
        let line = probe.value as? String ?? ""
        guard let file = line.split(separator: " ").first(where: { $0.hasPrefix("file=") })?.dropFirst(5),
              let trace = try? String(contentsOfFile: String(file).replacingOccurrences(of: "%20", with: " "), encoding: .utf8) else {
            XCTContext.runActivity(named: "trace unreadable (\(line.prefix(200)))") { _ in }
            return
        }
        let attachment = XCTAttachment(string: trace)
        attachment.name = "send-transition-trace-\(name).txt"
        attachment.lifetime = .keepAlways
        add(attachment)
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
