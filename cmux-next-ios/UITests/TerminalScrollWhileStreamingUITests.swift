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

    /// `cat` of a big file: 10 Mbit/s of output. The scrollback (8 MiB) turns over in under a
    /// second at that rate, so no row stays for a reader to hold: the rows under them are the
    /// oldest ones left, as in any terminal at its scrollback limit. The row checks do not apply.
    @MainActor
    func testScrollingWhileOutputFloods() throws {
        try run(name: "rate", workload: ["-CmuxMobileFloodBenchMode", "rate", "-CmuxMobileFloodBenchMbps", "10"], rowsStay: false)
    }

    private static let busyAgent = [
        "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "6", "-CmuxMobileFloodBenchAgentHz", "60",
    ]

    /// Whether this test process launched the bench once already: the first launch on a fresh
    /// simulator draws nothing for its first seconds (``AgentCLIHybridBenchUITests``).
    @MainActor private static var warmedUp = false

    @MainActor
    private func run(name: String, workload: [String], rowsStay: Bool = true) throws {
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
            // No frame of other rows, and never a blank page.
            if rowsStay {
                XCTAssertEqual(phase["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            }
            XCTAssertEqual(phase["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            // No jump under a reader: the rows they scrolled to stay where they are.
            if key.hasPrefix("reading") {
                XCTAssertEqual(phase["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(phase["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
        // The scrollback checks ran on real rows.
        if rowsStay {
            XCTAssertGreaterThan(phases["reading+flood"]?["rowsCompared"] as? Int ?? 0, 200, "scrollback rows checked under the flood")
        }
        // Following: on the last row once the output stopped.
        XCTAssertEqual(scroll["restPhase"] as? String, "following", "the page follows after the flood")
        XCTAssertLessThanOrEqual(scroll["restBelowBottomPt"] as? Double ?? .infinity, 0.5, "the page rests on the last row")
    }
}
