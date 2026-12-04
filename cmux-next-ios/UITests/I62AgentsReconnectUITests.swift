import XCTest

/// I62 proof (proof branch only): Aziz, 2026-12-03, creating an agent chat on the phone said
/// "Agents on Aziz's MacBook Pro (NIGHTLY) aren't connected. Try again in a moment." after the Mac
/// app restarted its agents. Here the Mac is the stress rig's mock Codex (`-cmux-mobile-demo
/// i62-reconnect`, no model): its agents channel drops before the first message and again mid-chat,
/// each time a message goes out during the outage, the channel comes back by itself and the agent
/// answers. Nothing ever says agents aren't connected.
final class I62AgentsReconnectUITests: XCTestCase {
    /// What the chat showed, each time it changed: the sent message on screen or not, and a
    /// "Connecting to…" line (attached per pass as `timeline-<mode>`).
    private var timeline: [String] = []
    private var watched: String?
    private var lastSeen = ""
    /// When the watched message last went missing from the accessibility tree, and whether that
    /// stretch already counted as a gap.
    private var goneSince: Date?
    private var goneCounted = false
    private var gaps: [String] = []
    private var allGaps: [String] = []
    private var start = Date()
    /// How long the sent message may be missing from the tree before it counts as gone.
    private static let gapAfter: TimeInterval = 0.75

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAgentsComeBackAndAnswerAfterDrops() {
        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            let app = launch(dark: dark)
            timeline = []
            gaps = []
            watched = nil
            lastSeen = ""
            goneSince = nil
            goneCounted = false
            start = Date()
            let field = composer(app)
            hold(app, 2, "opened-\(mode)")
            attach(app, "opened-\(mode)")

            // The Mac restarts its agents; the first message is written and sent while they are down.
            field.typeText("Fix the failing build")
            RigSignal.post("i62.drop")
            hold(app, 1, "agents-down-before-send-\(mode)")
            attach(app, "agents-down-before-send-\(mode)")
            app.buttons["Send"].firstMatch.tap()
            if !shows(app, "Fix the failing build", within: 3) { gap(app, "first message not on screen 3 s after Send", "sent-\(mode)") }
            watched = "Fix the failing build"
            hold(app, 1.5, "sent-waiting-\(mode)")
            attach(app, "sent-waiting-\(mode)")

            // The channel comes back by itself and the mock Codex answers the message.
            XCTAssertTrue(appears(app, "reproduce it", timeout: 30, "back-replying-\(mode)"), "the agent answers once agents are back\n\(app.debugDescription)")
            watched = nil // the reply is in: the message may scroll away from here on
            noRefusal(app, "back-replying-\(mode)")
            attach(app, "back-replying-\(mode)")
            XCTAssertTrue(appears(app, "500 rows", timeout: 40, "reply-done-\(mode)"), "the reply finishes\n\(app.debugDescription)")
            hold(app, 2, "reply-done-\(mode)")
            attach(app, "reply-done-\(mode)")

            // Mid-chat, the Mac restarts its agents again; the next message goes out during it.
            let next = composer(app)
            next.typeText("Now add a test for it")
            RigSignal.post("i62.drop")
            hold(app, 1, "second-drop-\(mode)")
            app.buttons["Send"].firstMatch.tap()
            if !shows(app, "Now add a test for it", within: 3) { gap(app, "second message not on screen 3 s after Send", "second-sent-\(mode)") }
            watched = "Now add a test for it"
            hold(app, 1.5, "second-drop-\(mode)")
            attach(app, "second-drop-\(mode)")
            // The second reply opens with its plan; from there it may scroll the message away.
            XCTAssertTrue(appears(app, "Reproduce the failure", timeout: 45, "second-replying-\(mode)"), "the agent answers the second message\n\(app.debugDescription)")
            watched = nil
            XCTAssertTrue(appears(app, "48 tests pass", timeout: 45, "second-reply-\(mode)"), "the second reply finishes\n\(app.debugDescription)")
            hold(app, 2, "second-reply-\(mode)")
            attach(app, "second-reply-\(mode)")
            let log = XCTAttachment(string: timeline.joined(separator: "\n"))
            log.name = "timeline-\(mode)"
            log.lifetime = .keepAlways
            add(log)
            allGaps += gaps.map { "\(mode): \($0)" }
            app.terminate()
        }
        // Gaps are recorded, not fatal on the spot, so one run films both drops in both modes;
        // the run is red while a sent message is ever off screen before its reply.
        XCTAssertTrue(allGaps.isEmpty, "a sent message was off screen while agents were down:\n\(allGaps.joined(separator: "\n"))")
    }

    @MainActor
    private func gap(_ app: XCUIApplication, _ what: String, _ step: String) {
        attach(app, "GAP-\(step)")
        gaps.append(String(format: "%.1fs %@", Date().timeIntervalSince(start), what))
        timeline.append(String(format: "%6.1fs %@: %@", Date().timeIntervalSince(start), step, what))
    }

    /// Watches for `seconds` that nothing says agents aren't connected or didn't answer, and that
    /// no message came back unsent.
    @MainActor
    private func hold(_ app: XCUIApplication, _ seconds: Double, _ step: String) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            noRefusal(app, step)
            observe(app, step)
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "tick")], timeout: 0.25)
        } while Date() < end
    }

    /// Notes when the sent message leaves or comes back, and any "Connecting to…" line.
    @MainActor
    private func observe(_ app: XCUIApplication, _ step: String) {
        let connecting = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Connecting to")).firstMatch
        // Never reads the label: the line can go between `exists` and the read (fleet c09753c8).
        var now = connecting.exists ? "connecting line shown" : "no connecting line"
        if let watched {
            let there = app.staticTexts[watched].exists
            now += there ? "; message on screen" : "; message not in the tree"
            if there {
                goneSince = nil
                goneCounted = false
            } else {
                // The chat's rebuild on the session's source crossfades the transcript: for a frame
                // the old text leaves the tree before the new one joins, with the bubble on screen
                // throughout (fleet 41ff6514, video 36.2-37.1 s). A gap is the message missing for
                // longer than that; the I62 bug held it off screen for about 6 s.
                let since = goneSince ?? Date()
                goneSince = since
                if !goneCounted, Date().timeIntervalSince(since) >= Self.gapAfter {
                    goneCounted = true
                    now += "; MESSAGE GONE"
                    attach(app, "GAP-\(step)")
                    gaps.append(String(format: "%.1fs %@ (missing since %.1fs)", Date().timeIntervalSince(start), step, since.timeIntervalSince(start)))
                }
            }
        }
        guard now != lastSeen else { return }
        lastSeen = now
        timeline.append(String(format: "%6.1fs %@: %@", Date().timeIntervalSince(start), step, now))
    }

    /// Polls fast (a message may show for under a second before the chat rebuilds).
    @MainActor
    private func shows(_ app: XCUIApplication, _ text: String, within seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if app.staticTexts[text].exists { return true }
        } while Date() < end
        return false
    }

    @MainActor
    private func noRefusal(_ app: XCUIApplication, _ step: String) {
        let refusal = NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@",
                                  "aren't connected", "aren’t connected", "didn't answer", "didn’t answer", "Not sent")
        let shown = app.descendants(matching: .any).matching(refusal).firstMatch
        if shown.exists {
            attach(app, "REFUSAL-\(step)")
            XCTFail("\(step): \(shown.label)\n\(app.debugDescription)")
        }
    }

    @MainActor
    private func launch(dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "i62-reconnect",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launch()
        return app
    }

    /// The composer's field, focused.
    @MainActor
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        let collapsed = app.buttons["agentChat.composer.collapsed"]
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 20), collapsed.exists { collapsed.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer\n\(app.debugDescription)")
        for _ in 0..<5 where !((field.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) {
            field.tap()
            _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field)], timeout: 2)
        }
        return field
    }

    /// Waits for `fragment` in any element's label or a text view's text (the reply's markdown).
    @MainActor
    private func appears(_ app: XCUIApplication, _ fragment: String, timeout: TimeInterval, _ step: String) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        let labeled = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
        let typed = app.textViews.matching(NSPredicate(format: "value CONTAINS %@", fragment)).firstMatch
        repeat {
            if labeled.exists || typed.exists { return true }
            noRefusal(app, step)
            observe(app, step)
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "tick")], timeout: 0.4)
        } while Date() < end
        return false
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
