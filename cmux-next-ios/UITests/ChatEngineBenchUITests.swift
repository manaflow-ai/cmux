import XCTest

/// The chat engines bench: the agent chat's transcript engines (the DEBUG switch `chat.engine`:
/// `current`, `A` to `E`) run the same flows against the same mock transcript (10,000 messages, paged
/// 40 turns at a time, `ChatBenchFixture`), measured inside the app by `ChatBenchRecorder`:
///
/// 1. open (the rig pushes the chat): first frame with rows, rows settled;
/// 2. stream: a turn streams about 40 tokens a second with tool cards opening and closing, followed
///    at the bottom; then the reader drags up and holds still while it keeps streaming (`streamReading`);
/// 3. jump: Jump to Bottom, until the transcript rests at its end;
/// 4. keyboard: the composer is tapped (`keyboardOpen`), text that wraps to four lines typed (`composerGrow`), editing
///    ends (`keyboardClose`);
/// 5. fling: six fast flings toward older turns (older pages load as they come), six back;
/// 6. loadOlder: flings toward the oldest turn until a page waits, then, with the reader still, the
///    page lands (three times); the row being read must not move.
///
/// The recorder's JSON is the attachment `chat-bench-result` and the line `CMUX_CHAT_BENCH_JSON`.
/// `testLooks*` takes the spot-check screenshots: light, dark and dark at the largest Dynamic Type.
final class ChatEngineBenchUITests: XCTestCase {
    /// Each phase signal and tap with its wall-clock time (the host's clock, which the simulator's
    /// screen recording shares): the attachment `chat-bench-timeline` cuts frame strips from the video.
    private var timeline: [String] = []

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testEngineCurrent() throws { try bench("current") }
    @MainActor func testEngineA() throws { try bench("A") }
    @MainActor func testEngineB() throws { try bench("B") }
    @MainActor func testEngineC() throws { try bench("C") }
    @MainActor func testEngineD() throws { try bench("D") }
    @MainActor func testEngineE() throws { try bench("E") }

    @MainActor func testLooksCurrent() { looks("current") }
    @MainActor func testLooksA() { looks("A") }
    @MainActor func testLooksB() { looks("B") }
    @MainActor func testLooksC() { looks("C") }
    @MainActor func testLooksD() { looks("D") }
    @MainActor func testLooksE() { looks("E") }

    // MARK: The bench

    @MainActor
    private func bench(_ engine: String) throws {
        let out = "/tmp/cmux-chat-bench-\(UUID().uuidString).json"
        timeline = []
        let app = launch(engine, out: out)
        mark("launched")
        defer {
            app.terminate()
            try? FileManager.default.removeItem(atPath: out)
            for suffix in [".state", ".log", ".stalls"] { try? FileManager.default.removeItem(atPath: out + suffix) }
        }
        let composer = try XCTUnwrap(waitForComposer(app), "the bench chat opens (engine \(engine))\n\(app.debugDescription)")
        // The open phase ends by itself a second after the rows settle (8 s at most).
        waitForState(out, timeout: 20) { $0.contains("ended=open") }
        shot(app, "\(engine)-1-open")
        // A chat with turns shows the collapsed "Reply to" capsule; a tap expands and focuses it. Its top edge:
        // the composer's frame can reach under the keyboard's top row once that is up.
        let fieldPoint = CGVector(dx: composer.midX, dy: composer.minY + min(14, composer.height / 3))
        // Warm-up, unmeasured: a fresh simulator covers its first keyboard with a "slide to type" tip, and the
        // first keyboard of a launch loads its process. Raise it once, dismiss the tip, and end editing.
        tap(app, fieldPoint)
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 3) { tip.tap() }
        pause(0.6)
        signal("clear")
        signal("endEditing")
        pause(1.5)

        // Streaming, followed at the bottom; then the reader drags up and holds still.
        signal("stream")
        pause(8)
        drag(app, from: 0.35, to: 0.62, velocity: .slow, hold: 0.6)
        signal("streamReading")
        pause(10)
        signal("idle")
        shot(app, "\(engine)-2-stream-reading")
        pause(3)

        // Jump to Bottom (the button is found before the phase: a query costs the app frames).
        if let jump = waitForOnScreen(app.buttons.matching(identifier: "Jump to bottom"), label: "Jump to bottom", in: app, timeout: 5) {
            let point = center(jump)
            signal("jump")
            tap(app, point)
            pause(2.5)
            signal("idle")
        } else {
            note("no Jump to bottom button after the reader left the bottom")
            DemoScroll.toBottom(app)
        }
        shot(app, "\(engine)-3-jumped")

        // The keyboard, and the composer growing four lines.
        signal("keyboardOpen")
        tap(app, fieldPoint)
        pause(1.5)
        // The recorder types the text (ChatBenchFixture.composerText, four lines), as a person would: XCTest's typeText
        // snapshots the app between keys, on the main thread the phase measures.
        signal("composerGrow")
        pause(3.5)
        signal("idle")
        shot(app, "\(engine)-4-composer")
        signal("keyboardClose")
        pause(1.5)
        signal("clear")
        signal("idle")
        pause(1)

        // Flings: toward older turns (pages load as they come), then back.
        signal("fling")
        for _ in 0..<6 {
            fling(app, towardOlder: true)
            pause(0.3)
        }
        pause(2)
        for _ in 0..<6 {
            fling(app, towardOlder: false)
            pause(0.3)
        }
        pause(2)
        signal("idle")
        shot(app, "\(engine)-5-flung")

        // Older pages landing under a still reader. The bench moves the transcript to its oldest loaded row
        // (`nearTop`, no finger), the engine asks for the page before it, and the page waits; with nothing moving,
        // the test releases it. A fling after each page brings the next request, as a reader going up would.
        signal("loadOlder")
        var released = 0
        var steps: [String] = []
        for attempt in 0..<40 where released < 3 {
            let line = readState(out)
            let now = values(line)
            steps.append(line ?? "no state")
            if (now["held"] ?? 0) > 0 {
                if now["moving"] == 0 {
                    pause(0.5)
                    signal("release")
                    released += 1
                    pause(2.5)
                } else {
                    pause(0.5)
                }
                continue
            }
            if attempt % 4 == 0 { signal("nearTop") } else { fling(app, towardOlder: true) }
            pause(1.2)
        }
        signal("finish")
        shot(app, "\(engine)-6-older")
        note("loadOlder: released \(released) pages\n" + steps.joined(separator: "\n"))

        var data: Data?
        for _ in 0..<40 {
            if let contents = FileManager.default.contents(atPath: out), !contents.isEmpty {
                data = contents
                break
            }
            pause(0.5)
        }
        for (suffix, name) in [(".log", "chat-bench-log"), (".stalls", "main-stall-stacks")] {
            if let text = FileManager.default.contents(atPath: out + suffix), !text.isEmpty {
                let file = XCTAttachment(string: String(decoding: text, as: UTF8.self))
                file.name = name
                file.lifetime = .keepAlways
                add(file)
            }
        }
        let result = try XCTUnwrap(data, "the recorder wrote its result to \(out)")
        let marks = XCTAttachment(string: timeline.joined(separator: "\n"))
        marks.name = "chat-bench-timeline"
        marks.lifetime = .keepAlways
        add(marks)
        let text = String(decoding: result, as: UTF8.self)
        let attachment = XCTAttachment(string: text)
        attachment.name = "chat-bench-result"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let object = try? JSONSerialization.jsonObject(with: result),
           let line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            print("CMUX_CHAT_BENCH_JSON " + String(decoding: line, as: UTF8.self))
        }
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: result) as? [String: Any])
        let phases = (json["phases"] as? [[String: Any]])?.compactMap { $0["phase"] as? String } ?? []
        XCTAssertEqual(json["engine"] as? String, engine, "the switch reached the app")
        for phase in ["open", "stream", "streamReading", "keyboardOpen", "composerGrow", "keyboardClose", "fling", "loadOlder"] {
            XCTAssertTrue(phases.contains(phase), "phase \(phase) recorded: \(phases)")
        }
        XCTAssertEqual(app.state, .runningForeground, "no crash")
    }

    // MARK: Looks

    /// Screenshots for the judge: the newest turn, older history (code, markdown, tables) and a
    /// streaming turn, in light, dark, and dark at the largest Dynamic Type.
    @MainActor
    private func looks(_ engine: String) {
        let variants: [(String, [String])] = [
            ("light", ["-cmuxMobile.settings.appearance", "light"]),
            ("dark", ["-cmuxMobile.settings.appearance", "dark"]),
            ("dark-ax5", ["-cmuxMobile.settings.appearance", "dark",
                          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]),
        ]
        for (name, arguments) in variants {
            let app = launch(engine, out: nil, arguments: arguments)
            XCTAssertNotNil(waitForComposer(app), "the bench chat opens (engine \(engine), \(name))\n\(app.debugDescription)")
            pause(6)
            shot(app, "looks-\(engine)-\(name)-1-newest")
            fling(app, towardOlder: true)
            pause(2.5)
            shot(app, "looks-\(engine)-\(name)-2-history")
            fling(app, towardOlder: false)
            fling(app, towardOlder: false)
            pause(2)
            signal("stream")
            pause(7)
            shot(app, "looks-\(engine)-\(name)-3-streaming")
            app.terminate()
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(_ engine: String, out: String?, arguments: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_LIST_SCREEN"] = "chat"
        app.launchEnvironment["CMUX_MOBILE_LIST_PASSES"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_SETTLE"] = "0"
        app.launchEnvironment["CMUX_MOBILE_LIST_LEAVE_NEWEST"] = "0"
        app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH"] = "1"
        if let out { app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_OUT"] = out }
        if let ref = ProcessInfo.processInfo.environment["CMUX_CHAT_BENCH_REF"] { app.launchEnvironment["CMUX_MOBILE_CHAT_BENCH_REF"] = ref }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-devswitch.chat.engine", engine] + arguments
        app.launch()
        return app
    }

    /// The bench chat's composer once its transcript has landed: the collapsed "Reply to" capsule a chat
    /// with turns shows until tapped. The rig's tab opens empty for a moment (its expanded field) before the
    /// mock session attaches and replays the bench history, so the field counts only after 30 s with no
    /// capsule. Its frame in the app's coordinates.
    @MainActor
    private func waitForComposer(_ app: XCUIApplication, timeout: TimeInterval = 120) -> CGRect? {
        let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        let field = app.descendants(matching: .any)["chat.composer.field"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        let fieldCounts = Date().addingTimeInterval(min(30, timeout / 2))
        while Date() < deadline {
            if let frame = onScreen(capsule, in: app) { return frame }
            if Date() > fieldCounts, let frame = onScreen(field, in: app) { return frame }
            pause(0.5)
        }
        return nil
    }

    /// The match on screen: a pager keeps neighbour chats laid out beside the one shown, each with its own
    /// button (engine C's run, 2026-12-04, tapped a neighbour's off screen).
    @MainActor
    private func waitForOnScreen(_ query: XCUIElementQuery, label: String, in app: XCUIApplication, timeout: TimeInterval) -> CGRect? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let window = (try? app.windows.firstMatch.snapshot().frame) ?? app.frame
            if let all = try? query.firstMatch.snapshot(), all.frame.width > 1,
               window.contains(CGPoint(x: all.frame.midX, y: all.frame.midY)) { return all.frame }
            if let tree = try? app.snapshot() {
                var found: CGRect?
                func walk(_ node: XCUIElementSnapshot) {
                    guard found == nil else { return }
                    if node.elementType == .button, node.identifier == label || node.label == label,
                       node.frame.width > 1, window.contains(CGPoint(x: node.frame.midX, y: node.frame.midY)) {
                        found = node.frame
                        return
                    }
                    for child in node.children { walk(child) }
                }
                walk(tree)
                if let found { return found }
            }
            pause(0.25)
        }
        return nil
    }

    /// Waits until the recorder's state line passes `test` (or the timeout).
    @MainActor
    private func waitForState(_ out: String, timeout: TimeInterval, _ test: (String) -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let line = readState(out), test(line) { return }
            pause(0.25)
        }
        note("state wait timed out: \(readState(out) ?? "no state")")
    }

    /// The element's frame when it is on screen, else nil. A snapshot, never `exists` then `isHittable` or
    /// `frame`: those are separate queries, and an element that goes between them fails the test
    /// (the empty chat's field gave way to the bench chat's capsule mid-check, engine B, 2026-12-04).
    @MainActor
    private func onScreen(_ element: XCUIElement, in app: XCUIApplication) -> CGRect? {
        guard let frame = try? element.snapshot().frame, frame.width > 1, frame.height > 1 else { return nil }
        guard let window = try? app.windows.firstMatch.snapshot().frame else { return frame }
        return window.contains(CGPoint(x: frame.midX, y: frame.midY)) ? frame : nil
    }

    /// Names a recorder phase (`ChatBenchRecorder`): a Darwin notification, since the app runs in its
    /// own process.
    @MainActor
    private func signal(_ name: String) {
        mark("signal \(name)")
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.rig.bench.\(name)" as CFString), nil, nil, true)
        // Delivered on the app's main queue: let it arrive before the next gesture.
        pause(0.15)
    }

    @MainActor
    private func mark(_ event: String) {
        timeline.append(String(format: "%.3f %@", Date().timeIntervalSince1970, event))
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "bench pause")], timeout: seconds)
    }

    private func center(_ frame: CGRect) -> CGVector { CGVector(dx: frame.midX, dy: frame.midY) }

    @MainActor
    private func tap(_ app: XCUIApplication, _ point: CGVector) {
        mark("tap \(Int(point.dx)),\(Int(point.dy))")
        app.coordinate(withNormalizedOffset: .zero).withOffset(point).tap()
    }

    /// A finger's drag from `from` to `to` (fractions of the screen's height), held still at the end
    /// so nothing coasts.
    @MainActor
    private func drag(_ app: XCUIApplication, from: CGFloat, to: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
    }

    /// A fast fling: the finger moves down (toward older turns) or up (toward newer) and lets go.
    @MainActor
    private func fling(_ app: XCUIApplication, towardOlder: Bool) {
        mark(towardOlder ? "fling older" : "fling newer")
        let (from, to): (CGFloat, CGFloat) = towardOlder ? (0.3, 0.72) : (0.72, 0.3)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// The recorder's state line (`<out>.state`: `phase=loadOlder held=1 moving=0 ...`). A file the app
    /// writes, so reading it costs the app nothing (an XCTest query snapshots its tree on its main thread).
    private func readState(_ out: String) -> String? {
        FileManager.default.contents(atPath: out + ".state").map { String(decoding: $0, as: UTF8.self) }
    }

    private func values(_ line: String?) -> [String: Double] {
        var values: [String: Double] = [:]
        for part in (line ?? "").split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2, let value = Double(pair[1]) { values[String(pair[0])] = value }
        }
        return values
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func note(_ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = "chat-bench-note"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Without the Jump to Bottom button (an engine that has none yet): flings to the end instead.
private enum DemoScroll {
    @MainActor
    static func toBottom(_ app: XCUIApplication) {
        for _ in 0..<8 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                .press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                       withVelocity: .fast, thenHoldForDuration: 0)
        }
    }
}
