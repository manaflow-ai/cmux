import XCTest

/// A finger at the top of the rows the phone holds, while the terminal streams (Aziz, 2026-12-15,
/// a recording of the app: "hitches, blinks, a weird large gap at the very top, subtle layout
/// shifts").
///
/// A terminal that was long before the phone opened it attaches with its latest screen alone;
/// the older rows come from the Mac when the reader scrolls up to the oldest one held, 2,000 at a
/// time, as a second attach whose replay rebuilds the phone's copy of the terminal. The flood
/// bench's fake Mac answers the same way here (`-CmuxMobileFloodBenchHistoryRows`), hosted as a
/// workspace tab hosts a terminal, and a real finger (XCUITest touches) pulls down at the top,
/// flings up to the oldest row held and holds there while the rows arrive.
///
/// Each answer of the fake Mac takes 90 ms, a relayed link's round trip: a fetch is four of them
/// (the channel's terminal, the client's name, `identify`, the attach), so its replay lands about
/// 360 ms after it was asked for, in the reader's next fling. At 25 ms every replay landed
/// between two flings, on a page at rest, and none of the paths this test is for ran.
///
/// Prints one `OLDER_ROWS_BENCH` line of JSON. What fails the test: a frame in which the rows
/// were being rebuilt with nothing over them, a reader who lost their place, a page mostly of
/// background where the terminal has rows, the first row resting below the top bar, and a frame
/// placed where its rows do not belong.
final class TerminalOlderRowsWhileStreamingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testAFingerAtTheTopOfTheRowsHeldWhileAnAgentStreams() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "75",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "9000", "-CmuxMobileFloodBenchLinkMs", "90",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "older-rows-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func reach(_ label: String, timeout: TimeInterval) {
            let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: phase)
            XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: timeout), .completed, "the bench never reached \(label)")
        }
        // Scrolling up is a finger moving down the page, in the rows above the composer.
        func drag(_ velocity: XCUIGestureVelocity, holding: TimeInterval = 0) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: velocity, thenHoldForDuration: holding)
        }
        hold(1.5)
        keep("1-screen-alone-following")
        reach("flood", timeout: 60)
        hold(1.5)
        keep("2-streaming-following")
        // The phone holds the screen alone: the first pull, finger kept down, brings 2,000 rows.
        drag(.slow, holding: 1.5)
        hold(1)
        keep("3-after-the-first-pull")
        // Up to the oldest row held, as a person does it: fling after fling, each catching the last.
        for index in 0..<14 {
            drag(XCUIGestureVelocity(9000))
            hold(0.25)
            if index == 6 { keep("4-on-the-way-up") }
        }
        hold(1.5)
        keep("5-near-the-oldest-row-held")
        // At the top with the finger kept down while the next 2,000 arrive, twice.
        drag(.slow, holding: 1.5)
        hold(1)
        keep("6-after-a-pull-at-the-top")
        for _ in 0..<10 {
            drag(XCUIGestureVelocity(9000))
            hold(0.25)
        }
        hold(1.5)
        drag(.slow, holding: 1.5)
        hold(1.5)
        keep("7-after-the-second-pull-at-the-top")
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after scrolling up")
        jump.tap()
        hold(2)
        keep("8-following-again")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("OLDER_ROWS_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "older-rows-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let answered = object["history"] as? [[String: Any]] ?? []
        let fetches = answered.filter { $0["cmd"] as? String == "attach" && ($0["asked"] as? Int ?? 0) >= 2000 }
        XCTAssertGreaterThanOrEqual(fetches.count, 2, "older rows fetched: \(answered)")
        // A resize replays what the phone holds, never the whole history.
        for resize in answered where resize["cmd"] as? String == "resize" {
            XCTAssertLessThanOrEqual(resize["sentRows"] as? Int ?? 0, 6100, "a resize replayed \(resize)")
        }
        let timeline = scroll["timeline"] as? [String] ?? []
        let rebuilt = scroll["rebuilt"] as? [String: Any] ?? [:]
        XCTAssertEqual(rebuilt["bareFrames"] as? Int, 0, "frames with the rows being rebuilt and nothing over them: \(rebuilt)")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        XCTAssertEqual(timeline.filter { $0.contains("gate expired") }.count, 0, "a replay was not in by its deadline")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        for (key, stats) in phases {
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            XCTAssertEqual(stats["topGapFrames"] as? Int, 0, "\(key): the first row rested below the top bar (at most \(stats["topGapMaxPt"] ?? "-") pt)")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
        XCTAssertFalse(jump.exists, "Jump to bottom still shows after its tap")
    }

    /// "a weird large gap at the very top": the page of a terminal running Codex CLI started a
    /// screen or more above the first row written, and a reader could scroll up into it.
    ///
    /// Codex prints its history through a scroll region from the screen's first row
    /// (`ESC[1;Nr`, the lines, `ESC[r`), and each change of the region homes the cursor. The
    /// phone keeps the Mac's screen on the last rows of a taller one, so that home is rows above
    /// the Mac's screen until Codex's next move, and a frame cut there (a PTY read ends anywhere)
    /// is measured with the cursor in rows nothing wrote. The fake Mac draws the same way here
    /// (`-CmuxMobileFloodBenchAgentStyle codex`) and cuts every eighth such frame.
    @MainActor
    func testThePageStartsAtTheFirstRowWrittenWhileCodexPrintsThroughAScrollRegion() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "30",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentStyle", "codex",
            "-CmuxMobileFloodBenchLiveRows", "10", "-CmuxMobileFloodBenchAgentLines", "1", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "codex-top-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(4)
        keep("1-following")
        // Up to the first row: fling after fling (the rows grow by 30 a second meanwhile).
        for index in 0..<12 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: XCUIGestureVelocity(9000), thenHoldForDuration: 0)
            hold(0.25)
            if index == 5 { keep("2-on-the-way-up") }
        }
        hold(2)
        keep("3-at-the-top")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        print("CODEX_TOP_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "codex-top-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        XCTAssertFalse(phases.keys.filter { $0.hasPrefix("reading") }.isEmpty, "the page was never at rest above the prompt: \(phases.keys.sorted())")
        for (key, stats) in phases {
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0,
                           "\(key): frames mostly of background where the terminal has rows (a run of \(stats["leadingEmptyRowsMax"] ?? "-") from the top)")
            XCTAssertEqual(stats["topGapFrames"] as? Int, 0, "\(key): the first row rested below the top bar (at most \(stats["topGapMaxPt"] ?? "-") pt)")
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
        }
    }
}
