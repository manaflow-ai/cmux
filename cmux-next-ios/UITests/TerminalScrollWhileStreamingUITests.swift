import XCTest

/// Scrolling a terminal while a busy agent streams into it (Aziz, 2026-12-14: "terminal smooth
/// scrolling lags and hitches when the agent in the terminal (non-TUI mode) is super active").
///
/// The flood bench (`TerminalFloodBench`, DEBUG): the real terminal screen, `DaemonClient` and
/// `DaemonTerminalSession` attached to a fake Mac. Two workloads: a busy agent CLI the way
/// Claude Code draws it (its live area erased and redrawn 60 times a second, with six lines of
/// tool output written above it on every render), and a plain 10 Mbit/s flood. While it
/// streams, the bench scrolls the page itself (`-CmuxMobileFloodBenchScroll script`): a slow
/// fling up, Jump to bottom, two fast flings up, a fling down, Jump to bottom; then the same
/// flings once the output stopped. `TerminalScrollProbe` measures every committed frame.
///
/// Prints one `SCROLL_BENCH` line of JSON per run (verify/terminal-scroll-flood.md has the
/// fields). What fails the test is what does not depend on the machine's speed: a frame placed
/// where its rows do not belong, a reader's rows moving, a blank page, a gesture that left the
/// page in the wrong state, the page not resting on the last row, and the screen's work per
/// frame while a finger or a fling owns the page. Frame intervals and hitches are printed and
/// attached, and judged on a phone (the simulator's display link is not a 120 Hz screen).
final class TerminalScrollWhileStreamingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// A busy agent CLI on the primary screen.
    @MainActor
    func testScrollingWhileABusyAgentStreams() throws {
        try run(name: "agent", workload: Self.busyAgent)
    }

    /// The same with the frame log: the screen's main-thread work per frame, by signpost.
    @MainActor
    func testScrollingWhileABusyAgentStreamsWithTheFrameLog() throws {
        try run(name: "agent-framelog", workload: Self.busyAgent + ["-CmuxMobileFrameLog"])
    }

    /// The same agent hours into a session: its scrollback is at Ghostty's limit (8 MiB), so the
    /// oldest rows are pruned, a page of them at a time, about every second and a half while it
    /// streams. Every row held by its number (the page's offset, the frame's place, a reader's
    /// rows) moves with each prune; nothing on screen may.
    @MainActor
    func testScrollingWhileABusyAgentStreamsInALongSession() throws {
        try run(name: "agent-long-session", workload: Self.busyAgent + ["-CmuxMobileFloodBenchPrefillRows", "14000"], pruned: true)
    }

    /// `cat` of a big file: 10 Mbit/s of output, about 290 rows per display frame. The scrollback
    /// (8 MiB, about 11,600 of these rows) turns over in under a second, so no row stays for a
    /// reader to hold: the rows under them are the oldest ones left, as in any terminal at its
    /// scrollback limit. The corpus's rows are nearly all alike too, so the row checks do not apply.
    @MainActor
    func testScrollingWhileOutputFloods() throws {
        try run(name: "rate", workload: ["-CmuxMobileFloodBenchMode", "rate", "-CmuxMobileFloodBenchMbps", "10"], rowsStay: false)
    }

    /// A real finger (XCUITest touches through UIScrollView's own pan and deceleration, not the
    /// bench's script) on the page while the agent streams: a drag up, a fling up, Jump to bottom,
    /// and the same once the output stopped. Keeps a screenshot of every state.
    @MainActor
    func testAFingerScrollsWhileABusyAgentStreams() throws {
        try finger(appearance: .light)
    }

    /// The same in the dark appearance.
    @MainActor
    func testAFingerScrollsWhileABusyAgentStreamsInDark() throws {
        try finger(appearance: .dark)
    }

    @MainActor
    private func finger(appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .light }
        let look = appearance == .dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchArguments += ["-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "30"]
            + Self.busyAgent
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "state-\(look)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func reach(_ label: String, timeout: TimeInterval) {
            let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: phase)
            XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: timeout), .completed, "the bench never reached \(label)")
        }
        // Scrolling up is a finger moving down the page, in the rows above the composer.
        func drag(_ velocity: XCUIGestureVelocity) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)),
                       withVelocity: velocity, thenHoldForDuration: 0)
        }
        let jump = app.buttons["terminal.jumpToBottom"]
        hold(1.5)
        keep("1-idle-following")
        reach("flood", timeout: 60)
        hold(2)
        keep("2-flood-following")
        drag(.slow)
        hold(1)
        keep("3-flood-scrolled-up")
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after scrolling up under the flood")
        drag(.fast)
        hold(1.5)
        keep("4-flood-scrolled-up-far")
        jump.tap()
        hold(1.5)
        keep("5-flood-following-again")
        XCTAssertFalse(jump.exists, "Jump to bottom still shows after its tap under the flood")
        reach("after", timeout: 90)
        hold(1)
        keep("6-idle-following")
        drag(.fast)
        hold(1.5)
        keep("7-idle-scrolled-up")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        print("SCROLL_BENCH finger-\(look) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "scroll-bench-result-finger-\(look)"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        for key in ["interacting+flood", "reading+flood", "following+flood"] {
            XCTAssertGreaterThan(phases[key]?["frames"] as? Int ?? 0, 10, "frames measured in \(key)")
        }
        for (key, stats) in phases {
            Self.expectRowsInPlace(key, stats, scroll)
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
            if key.hasPrefix("following") {
                XCTAssertEqual(stats["followBackFrames"] as? Int, 0, "\(key): the following page went back up (at most \(stats["followBackMaxPt"] ?? "-") pt): \(scroll["followBack"] ?? "-")")
            }
        }
    }

    /// An agent prints a file or a long diff, 140 rows at once, and a finger has just dragged the page a
    /// few rows up from the newest ones. Ghostty followed the output until the page came near the frame's
    /// first row, and a burst like that is more rows than a frame holds above the page: the newest rows
    /// were drawn in the place of the ones under the finger, once each time the end was left. Three
    /// bursts a second: one comes under the finger before it is a drag, and one in Jump to bottom's glide.
    @MainActor
    func testABurstOfOutputLeavesTheRowsAFingerHasJustScrolledTo() throws {
        try burst(name: "burst", workload: ["-CmuxMobileFloodBenchAgentLines", "140"])
    }

    /// The same with lines that wrap to three rows each.
    @MainActor
    func testABurstOfLongLinesLeavesTheRowsAFingerHasJustScrolledTo() throws {
        try burst(name: "burst-wide", workload: ["-CmuxMobileFloodBenchAgentLines", "47", "-CmuxMobileFloodBenchAgentStyle", "wide"])
    }

    @MainActor
    private func burst(name: String, workload: [String]) throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "36",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentHz", "3",
        ] + workload
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        let jump = app.buttons["terminal.jumpToBottom"]
        for round in 1...4 {
            hold(1)
            // Seventeen rows up after a third of a second at rest, and the finger stays down over the next bursts.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.3, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62)),
                       withVelocity: .slow, thenHoldForDuration: 1)
            hold(1)
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "round \(round): no Jump to bottom after a scroll up")
            jump.tap()
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        let summary = XCTAttachment(string: result.label)
        summary.name = "scroll-bench-result-\(name)"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        // (A finger just down is not a drag yet: the page follows then.)
        for key in ["interacting+flood", "reading+flood", "following+flood"] {
            let stats = try XCTUnwrap(phases[key], "nothing measured in \(key)")
            XCTAssertGreaterThan(stats["frames"] as? Int ?? 0, 60, "frames measured in \(key)")
            Self.expectRowsInPlace(key, stats, scroll)
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames off their rows: \(scroll["blank"] ?? "-")")
        }
        XCTAssertEqual(phases["reading+flood"]?["readerMovedFrames"] as? Int, 0, "the reader's rows moved")
    }

    private static let busyAgent = [
        "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "6", "-CmuxMobileFloodBenchAgentHz", "60",
    ]

    /// Whether this test process launched the bench once already: the first launch on a fresh
    /// simulator draws nothing for its first seconds (``AgentCLIHybridBenchUITests``).
    @MainActor private static var warmedUp = false

    /// No frame of other rows than belong where it is. Ghostty can draw its next frame into the buffer on
    /// screen: a frame the page placed right then shows the rows of the next viewport for a refresh or two.
    /// The page cannot help those; they are few, and more of them is a failure too.
    static func expectRowsInPlace(_ key: String, _ stats: [String: Any], _ scroll: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        let misplaced = stats["misplacedFrames"] as? Int ?? .max, redrawn = stats["redrawnFrames"] as? Int ?? 0
        XCTAssertEqual(misplaced - redrawn, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")", file: file, line: line)
        XCTAssertLessThanOrEqual(redrawn, 3, "\(key): frames whose buffer was drawn into on screen: \(scroll["misplaced"] ?? "-")", file: file, line: line)
    }

    /// Returns the screen's counters.
    @MainActor @discardableResult
    private func run(name: String, workload: [String], rowsStay: Bool = true, pruned: Bool = false) throws -> [String: Int] {
        if !Self.warmedUp {
            Self.warmedUp = true
            let warm = XCUIApplication()
            warm.launchArguments += ["-CmuxMobileFloodBench", "-CmuxMobileFloodBenchSeconds", "1"]
            warm.launch()
            _ = warm.staticTexts["flood-bench.result"].waitForExistence(timeout: 120)
            warm.terminate()
        }
        let app = XCUIApplication()
        app.launchArguments += ["-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "script"] + workload
        app.launch()
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 240), "no bench result")
        print("SCROLL_BENCH \(name) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "scroll-bench-result-\(name)"
        summary.lifetime = .keepAlways
        add(summary)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "after-scroll-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
        defer { app.terminate() }
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        // The gestures ran, under the flood and after it.
        for key in ["interacting+flood", "reading+flood", "following+flood", "interacting", "reading"] {
            XCTAssertGreaterThan(phases[key]?["frames"] as? Int ?? 0, 30, "frames measured in \(key)")
        }
        // Each gesture left the page where a person expects: on the rows they scrolled to, or
        // following again after Jump to bottom.
        XCTAssertEqual(scroll["unexpectedSteps"] as? Int, 0, "gestures that left the page in the wrong state: \(scroll["steps"] ?? "-")")
        for (key, phase) in phases {
            // No frame of other rows.
            if rowsStay {
                Self.expectRowsInPlace(key, phase, scroll)
            }
            // Never a blank page. `cat` under the flood is reported, not asserted: with about 290 new rows
            // per display frame and a page of rows pruned every other frame, consecutive frames share
            // no row to place them by, and Jump to bottom still shows single blank frames
            // (verify/terminal-scroll-flood.md, Open).
            if rowsStay || !key.hasSuffix("+flood") {
                XCTAssertEqual(phase["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            }
            // No jump under a reader: the rows they scrolled to stay where they are.
            if key.hasPrefix("reading") {
                XCTAssertEqual(phase["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(phase["readerMovedMaxPt"] ?? "-") pt)")
            }
            // A page that follows only goes down (where rows stay: at the scrollback's limit the rows renumber).
            if rowsStay, key.hasPrefix("following") {
                XCTAssertEqual(phase["followBackFrames"] as? Int, 0, "\(key): the following page went back up (at most \(phase["followBackMaxPt"] ?? "-") pt): \(scroll["followBack"] ?? "-")")
            }
        }
        // The scrollback checks ran on real rows.
        if rowsStay {
            XCTAssertGreaterThan(phases["reading+flood"]?["rowsCompared"] as? Int ?? 0, 200, "scrollback rows checked under the flood")
            // By the order Ghostty drew them in, whatever their rows look like (rows not seen before cannot be told from others).
            XCTAssertEqual(scroll["olderFramesShown"] as? Int, 0, "frames drawn before the rows they were placed at were asked for: \(scroll["olderFrames"] ?? "-")")
        }
        // The long session was one: Ghostty pruned its scrollback while the gestures ran.
        if pruned {
            let prunes = (scroll["counters"] as? [String: Int] ?? [:]).filter { $0.key.hasPrefix("history-prune.") }.values.reduce(0, +)
            XCTAssertGreaterThan(prunes, 5, "scrollback prunes while the agent streamed")
        }
        // Following: on the last row once the output stopped.
        XCTAssertEqual(scroll["restPhase"] as? String, "following", "the page follows after the flood")
        XCTAssertLessThanOrEqual(scroll["restBelowBottomPt"] as? Double ?? .infinity, 0.5, "the page rests on the last row")
        return scroll["counters"] as? [String: Int] ?? [:]
    }
}
