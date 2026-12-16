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
/// Prints one `OLDER_ROWS_BENCH` line of JSON. What fails the test: older rows asked for only
/// once the reader stood at the oldest one held (a fling stopped there and waited), a frame in which the rows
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
        // The rows are asked for before the reader is at the oldest one held: after the first fetch
        // (the phone held one screen then), never from the top of the page's rows, where a fling
        // had stopped against the end of them and waited (`off` is the offset the fetch was asked at).
        let asks = timeline.filter { $0.contains("older rows asked") }.dropFirst().compactMap { note -> Double? in
            guard let from = note.range(of: "(off=")?.upperBound else { return nil }
            return Double(note[from...].prefix { $0.isNumber || $0 == "-" || $0 == "." })
        }
        XCTAssertFalse(asks.isEmpty, "no fetch after the first: \(timeline)")
        XCTAssertGreaterThan(asks.min() ?? 0, 1500, "older rows were asked for with the reader at the oldest row held (offsets \(asks)): the page stopped there until they came")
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

    /// "when I jump to top to show a new page the scroll hits back at me" (Aziz, 2026-12-15, a
    /// recording of a phone on a long streaming terminal): flick after flick up through the
    /// history, the page ran into the oldest row the phone held, sprang back and rested there,
    /// at a row that is not the start of the history, 4 times in 12 s, once for every 2,000 rows.
    /// The reader moved at 37,000 pt/s over half a second (up to 95,000 pt/s), the rows were
    /// asked for 7,000 pt from the oldest one held and took about 300 ms: the reader was there
    /// 50 to 100 ms after each ask.
    ///
    /// Hard flicks back to back through 14,000 rows of history, the fake Mac answering as that
    /// link did (four answers of 90 ms to a fetch). What fails the test: a fling that stopped at
    /// the oldest row held while the Mac had older ones.
    @MainActor
    func testAFlingUpNeverStopsAtARowThatIsNotTheStartOfTheHistory() throws {
        try flickingUp(linkMs: 90, name: "flicks")
    }

    /// The same over a link four times as slow (a relayed link on a bad network: a second to a fetch).
    @MainActor
    func testAFlingUpNeverStopsAtARowThatIsNotTheStartOfTheHistoryOverASlowLink() throws {
        try flickingUp(linkMs: 250, name: "flicks-slow-link")
    }

    @MainActor
    private func flickingUp(linkMs: Int, name: String) throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "60",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "14000", "-CmuxMobileFloodBenchLinkMs", "\(linkMs)",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ step: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(name)-\(step)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1.5)
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        // The phone holds the screen alone: the first pull, finger kept down, brings the first rows.
        top.press(forDuration: 0.05, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 2)
        hold(1)
        keep("1-the-first-rows")
        // Flick after flick, each catching the last one's fling, as a reader hunting for the start does.
        for index in 0..<30 {
            top.press(forDuration: 0.02, thenDragTo: bottom, withVelocity: XCUIGestureVelocity(24000), thenHoldForDuration: 0)
            if index == 12 { keep("2-on-the-way-up") }
        }
        hold(3)
        keep("3-after-the-flicks")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("FLICKS_BENCH \(name) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "\(name)-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let timeline = scroll["timeline"] as? [String] ?? []
        let answered = object["history"] as? [[String: Any]] ?? []
        let fetches = answered.filter { $0["cmd"] as? String == "attach" && ($0["asked"] as? Int ?? 0) >= 2000 }
        XCTAssertGreaterThanOrEqual(fetches.count, 3, "the flicks did not go through the rows of three fetches: \(answered)")
        // After the first pull (the phone held one screen then, and its first row is the oldest from the start).
        let first = timeline.firstIndex { $0.contains("rows placed under the page") } ?? 0
        let later = timeline[first...]
        let ran = later.filter { $0.contains("a fling ran into the oldest row held") }
        let stopped = later.filter { $0.contains("a fling stopped at the oldest row held") }
        let times = later.filter { $0.contains("older rows in ") }
        print("FLICKS_FALSE_TOP \(name) fetches=\(fetches.count) ranInto=\(ran.count) stopped=\(stopped.count) \(times)")
        XCTAssertEqual(stopped.count, 0, "a fling stopped at a row that is not the start of the history, \(stopped.count) times (it ran into the oldest row held \(ran.count) times): \(stopped)")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
    }

    /// The older rows arrive under a finger that is still down, moving.
    ///
    /// The agent thinks (its live area redrawn 30 times a second, a paragraph every 1.5 s), the
    /// phone holds the screen alone, and a slow pull starts: the fetch goes out at the pull's first
    /// frames and its replay lands about 360 ms later, the finger still moving. The rows under the
    /// finger are the same ones after it: the fake's lines are numbered, and the line at the top of
    /// the page when the still goes is within the pull's travel of the one there at the reset.
    @MainActor
    func testOlderRowsArriveUnderAMovingFinger() throws {
        try underAFinger(appearance: .light)
    }

    /// The same in the dark appearance.
    @MainActor
    func testOlderRowsArriveUnderAMovingFingerInDark() throws {
        try underAFinger(appearance: .dark)
    }

    @MainActor
    private func underAFinger(appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .light }
        let look = appearance == .dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "30",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "9000", "-CmuxMobileFloodBenchLinkMs", "90",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "under-a-finger-\(look)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func pull(holding: TimeInterval) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: .slow, thenHoldForDuration: holding)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1)
        keep("1-the-screen-alone")
        pull(holding: 2)
        hold(0.5)
        keep("2-after-the-pull")
        // The finger goes on over the rows that came.
        pull(holding: 1)
        pull(holding: 1)
        hold(1)
        keep("3-two-pulls-later")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        print("UNDER_A_FINGER_BENCH \(look) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "under-a-finger-\(look)-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let timeline = scroll["timeline"] as? [String] ?? []
        // The line number of the row a note names (`top row 110 '- 008985  let value85 = '`).
        func line(_ note: String) -> Int? {
            guard let quote = note.range(of: "top row ")?.upperBound, let open = note[quote...].firstIndex(of: "'") else { return nil }
            let digits = note[note.index(after: open)...].drop { !$0.isNumber }.prefix { $0.isNumber }
            return digits.count == 6 ? Int(digits) : nil
        }
        let reset = try XCTUnwrap(timeline.firstIndex { $0.contains("reset: finger down") }, "no replay landed under the finger: \(timeline)")
        let released = try XCTUnwrap(timeline[reset...].first { $0.contains("still released") }, "no still over the rows rebuilt under the finger: \(timeline)")
        let before = try XCTUnwrap(line(timeline[reset]), "no numbered line at the top at the reset: \(timeline[reset])")
        let after = try XCTUnwrap(line(released), "no numbered line at the top when the still went: \(released)")
        // The pull is under half a page: 30 rows at most. Lost, the place was the prompt or the oldest row, hundreds away.
        XCTAssertLessThanOrEqual(abs(after - before), 40, "the rows under the finger changed: line \(before) at the reset, \(after) when the still went")
        let rebuilt = scroll["rebuilt"] as? [String: Any] ?? [:]
        XCTAssertEqual(rebuilt["bareFrames"] as? Int, 0, "frames with the rows being rebuilt and nothing over them: \(rebuilt)")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        for (key, stats) in phases {
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
    }

    /// "hitches": the picture stopped for several frames each time older rows arrived, longer with
    /// every fetch (a recording of the app: 100 ms, 160 ms, then half a second in a fling).
    ///
    /// A fetch rebuilds the phone's copy of the terminal from a replay of every row it will hold:
    /// the rows it held, the 2,000 older ones, and every row the agent wrote meanwhile. The agent
    /// writes 120 rows a second here and the reader flings up through fetch after fetch, so the
    /// rebuilds hold about 2,000, 10,000 and then 17,000 rows, all the phone's copy keeps: from
    /// there every fetch leaves the reader near the oldest row held, and a rebuild follows a
    /// rebuild twice a second until the run ends. The probe's watchdog asks the main queue for a
    /// turn every 5 ms and times every step of a rebuild (`rebuilds`, `work`, `stalls` in the
    /// result): what the main thread does in a rebuild must not grow with the rows held.
    ///
    /// Prints one `LONG_HISTORY_REBUILD_BENCH` line of JSON. What fails the test: a step of the
    /// main thread's that ran for more than 40 ms of its own CPU time in a rebuild (the search for
    /// the reader's rows read every row held there: 11 ms at 2,300 rows, 47 ms at 9,500, 80 to
    /// 100 ms at 17,500, on the simulator's Mac; the longest step left, the Jump to bottom row's
    /// layout, is 11 to 19 ms whatever the rows), and a main queue that waited more than two
    /// frames in the rebuilds of 8,000 rows and more (their median: XCUITest's own reads of the
    /// app land in one now and then). And rows placed before their replay was parsed: the cap of
    /// a still from an earlier rebuild ended a later one's replay half way, the reader was put
    /// thousands of rows off and the page showed the rows parsed so far.
    @MainActor
    func testARebuildOfALongHistoryDoesNotHoldTheMainThread() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "150",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "120000", "-CmuxMobileFloodBenchLinkMs", "90",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "60",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func drag(_ velocity: XCUIGestureVelocity, holding: TimeInterval = 0) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: velocity, thenHoldForDuration: holding)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1)
        // The screen alone is held: the first pull brings 2,000 rows under the finger.
        drag(.slow, holding: 1.5)
        // Up through the rows held, fling after fling, while the agent writes: each fetch is larger.
        for _ in 0..<44 {
            drag(XCUIGestureVelocity(9000))
            hold(0.25)
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("LONG_HISTORY_REBUILD_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "long-history-rebuild-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let answered = object["history"] as? [[String: Any]] ?? []
        let fetches = answered.filter { $0["cmd"] as? String == "attach" && ($0["asked"] as? Int ?? 0) >= 2000 }
        XCTAssertGreaterThanOrEqual(fetches.count, 3, "older rows fetched: \(answered)")
        let rebuilds = scroll["rebuilds"] as? [[String: Any]] ?? []
        func number(_ run: [String: Any], _ key: String) -> Double { (run[key] as? NSNumber)?.doubleValue ?? 0 }
        let long = rebuilds.filter { number($0, "rowsAfter") >= 8000 }
        XCTAssertGreaterThanOrEqual(long.count, 2, "no rebuilds of a long history: \(rebuilds)")
        // The main thread's own time in its longest step of a rebuild, whatever the rows held.
        for run in rebuilds {
            XCTAssertLessThanOrEqual(number(run, "stepCPUms"), 40, "the main thread ran `\(run["step"] ?? "?")` for \(number(run, "stepCPUms")) ms in a rebuild of \(Int(number(run, "rowsAfter"))) rows (\(run["how"] ?? "?")): \(run["steps"] ?? "-")")
        }
        // A rebuild's rows are placed once its replay is parsed, or at its own still's cap (1.5 s).
        let early = rebuilds.filter { number($0, "parsedMs") < 0 && number($0, "placedMs") >= 0 && number($0, "placedMs") < 1400 }
        XCTAssertEqual(early.count, 0, "rows placed before their replay was parsed: \(early.map { "\(Int(number($0, "rowsBefore"))) rows -> \(Int(number($0, "rowsAfter"))), \(number($0, "placedMs")) ms after the reset" })")
        // The main queue's longest wait in each rebuild of a long history: two frames at most.
        let waits = long.map { number($0, "stallMs") }.sorted()
        if !waits.isEmpty {
            XCTAssertLessThanOrEqual(waits[waits.count / 2], 33, "the main queue waited in the rebuilds of a long history (ms, each one's longest): \(waits); \(scroll["stalls"] ?? "-")")
        }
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
        try codexTop(appearance: .light)
    }

    /// The same in the dark appearance.
    @MainActor
    func testThePageStartsAtTheFirstRowWrittenWhileCodexPrintsThroughAScrollRegionInDark() throws {
        try codexTop(appearance: .dark)
    }

    @MainActor
    private func codexTop(appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .light }
        let look = appearance == .dark ? "dark" : "light"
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
            shot.name = "codex-top-\(look)-\(name)"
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
        print("CODEX_TOP_BENCH \(look) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "codex-top-\(look)-bench-result"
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
