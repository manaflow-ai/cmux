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
            TerminalScrollWhileStreamingUITests.expectRowsInPlace(key, stats, scroll)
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
    /// Hard flicks back to back through 14,000 rows of history. What counts is how far the reader
    /// gets while a fetch is out: 37,000 pt/s for 300 ms in the recording, 11,000 pt against the
    /// 7,000 pt the rows were asked ahead. XCUITest's flicks, 0.4 to 0.6 s apart, keep the page at
    /// about 8,500 pt/s however fast the stroke (12,000 to 15,000 pt/s at a flick's start), a
    /// quarter of that reader's speed, so the fake Mac answers a quarter as fast (four answers of
    /// 450 ms to a fetch, about 1.1 s from the ask to the rows): the same distance. At 250 ms to an
    /// answer the old code had the rows in with the reader 1,050 to 2,950 pt from the oldest row.
    /// The flicks come without XCUITest's waits for an idle app (`withoutIdleWaits`): with them its
    /// drags came 3.5 s apart, each fling over before the next.
    /// What fails the test: a fling that ran into the oldest row held while the Mac had older ones.
    @MainActor
    func testAFlingUpNeverStopsAtARowThatIsNotTheStartOfTheHistory() throws {
        try flickingUp(linkMs: 450, name: "flicks")
    }

    /// The same flicks over the recording's own link (four answers of 90 ms, 230 to 290 ms to a
    /// fetch): at a simulator's flick speed the rows were in before the reader on the old code too.
    @MainActor
    func testAFlingUpNeverStopsAtARowThatIsNotTheStartOfTheHistoryOverAFastLink() throws {
        try flickingUp(linkMs: 90, name: "flicks-fast-link")
    }

    /// A fling that does run into the oldest row held (a link slower than the last fetch said, a
    /// first hard flick) goes on into the rows when they come while the page springs back, at the
    /// speed it has left: it does not come to rest at a row that is not the start of the history.
    /// The app asks by where the page is here (`-CmuxMobileOlderRowsByPlace`, the old rule), so
    /// the flicks run into that row as they did.
    @MainActor
    func testAFlingThatRanIntoTheOldestRowHeldGoesOnIntoTheRowsThatCome() throws {
        try flickingUp(linkMs: 450, name: "flicks-late", askedByPlace: true)
    }

    @MainActor
    private func flickingUp(linkMs: Int, name: String, askedByPlace: Bool = false) throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "90",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "14000", "-CmuxMobileFloodBenchLinkMs", "\(linkMs)",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        if askedByPlace { app.launchArguments.append("-CmuxMobileOlderRowsByPlace") }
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
        // A flick's stroke: down most of the page in 33 ms (16,000 pt/s; XCUITest counts in pixels).
        // The page leaves at 12,000 to 15,000 pt/s, as it did for a stroke of 10,000 pt/s.
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        // Back at the end, following: the reader starts from the prompt, as in the recording.
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after the first pull")
        jump.tap()
        hold(1.5)
        // Flick after flick, each catching the last one's fling, as a reader hunting for the start does.
        var lifts: [TimeInterval] = []
        Self.withoutIdleWaits {
            for burst in 0..<3 {
                for _ in 0..<8 {
                    top.press(forDuration: 0.02, thenDragTo: low, withVelocity: XCUIGestureVelocity(48000), thenHoldForDuration: 0)
                    lifts.append(Date().timeIntervalSinceReferenceDate)
                }
                hold(1)
                if burst == 0 { keep("2-on-the-way-up") }
            }
        }
        // Seconds from one flick to the next (the median: a burst's last is followed by a rest).
        let gaps = zip(lifts.dropFirst(), lifts).map { $0 - $1 }.sorted()
        let every = gaps.isEmpty ? 0 : gaps[gaps.count / 2]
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
        let rows = fetches.compactMap { $0["sentRows"] as? Int }.max() ?? 0
        XCTAssertGreaterThanOrEqual(rows, 6000, "the flicks did not go through 6,000 rows of history: \(answered)")
        // After the first pull (the phone held one screen then, and its first row is the oldest from the start).
        let first = timeline.firstIndex { $0.contains("rows placed under the page") } ?? 0
        let later = timeline[first...]
        let ran = later.filter { $0.contains("a fling ran into the oldest row held") }
        let stopped = later.filter { $0.contains("a fling stopped at the oldest row held") }
        let carried = later.filter { $0.contains("the fling goes on into the older rows") }
        let asks = later.filter { $0.contains("older rows asked") || $0.contains("older rows in ") }
        let counts = "FLICKS_FALSE_TOP \(name) flickEvery=\(String(format: "%.2f", every)) fetches=\(fetches.count) rows=\(rows) ranInto=\(ran.count) stopped=\(stopped.count) carried=\(carried.count) \(asks) \(ran) \(carried) \(stopped)"
        print(counts)
        let said = XCTAttachment(string: counts)
        said.name = "\(name)-false-top"
        said.lifetime = .keepAlways
        add(said)
        var caught = false
        if askedByPlace {
            // (The next flick's finger can be down before the rows are in: that fling is over, and none is left to go on.)
            let flings = later.filter { $0.contains("a fling ran into the oldest row held") || $0.contains("F reset: ") }
            let left = zip(flings, flings.dropFirst()).filter { $0.contains("a fling ran into") && $1.contains("reset: no finger") }
            XCTAssertGreaterThan(ran.count, 0, "no fling ran into the oldest row held: nothing was tried")
            caught = !ran.isEmpty && left.isEmpty
            if !caught { XCTAssertGreaterThan(carried.count, 0, "a fling that ran into the oldest row held did not go on into the rows that came: \(ran) \(stopped)") }
        } else {
            XCTAssertEqual(ran.count, 0, "a fling ran into a row that is not the start of the history, \(ran.count) times (it came to rest there \(stopped.count) times): \(ran)")
            XCTAssertEqual(stopped.count, 0, "a fling stopped at a row that is not the start of the history, \(stopped.count) times: \(stopped)")
        }
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        try XCTSkipIf(caught, "every fling that ran into the oldest row held was caught by the next flick")
    }

    /// XCUITest waits for an idle app before and after each touch it sends, and an app that draws
    /// a stream is never idle: its drags came 3.5 s apart, each fling over before the next. While
    /// `body` runs the waits are skipped (XCTest's own switch, `XCUIApplicationProcess`), so a flick
    /// catches the last one's fling.
    @MainActor
    static func withoutIdleWaits(_ body: () -> Void) {
        var swapped: [(Method, IMP)] = []
        if let process = NSClassFromString("XCUIApplicationProcess") {
            for name in ["shouldSkipPreEventQuiescence", "shouldSkipPostEventQuiescence"] {
                guard let method = class_getInstanceMethod(process, NSSelectorFromString(name)) else { continue }
                let skip: @convention(block) (AnyObject) -> Bool = { _ in true }
                swapped.append((method, method_setImplementation(method, imp_implementationWithBlock(skip))))
            }
        }
        body()
        for (method, was) in swapped { method_setImplementation(method, was) }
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
            TerminalScrollWhileStreamingUITests.expectRowsInPlace(key, stats, scroll)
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
    /// there no older rows are asked for (the case after this one). The probe's watchdog asks the
    /// main queue for a turn every 5 ms and times every step of a rebuild (`rebuilds`, `work`,
    /// `stalls` in the result): what the main thread does in a rebuild must not grow with the
    /// rows held.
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

    /// The phone's copy of a terminal holds a bounded scrollback (8 MiB, about 17,000 of these
    /// rows), and older rows come as a replay of every row from the terminal's end. A reader who
    /// keeps flinging up through a history longer than that gets to where the copy is full: a
    /// fetch's replay is pruned at the top as it is parsed, so the copy ends with the rows it had
    /// and none older, the reader still stands near the oldest row held, and the next fetch went
    /// out at once for more rows still: fetch after fetch, two rebuilds a second, each replay
    /// larger than the last (1.2 MB to 6.7 MB in a run), the reader's rows gone from under them.
    ///
    /// The Mac holds 120,000 rows here and the agent writes 120 a second; flick after flick takes
    /// the reader up through the rows held and on at the top for as long again. Prints one
    /// `MIRROR_LIMIT_BENCH` line of JSON. What fails the test: more than two fetches that asked
    /// for more rows than the phone's copy ever held (the one that finds the limit, and one more
    /// when that one went over it by little), a reader who lost their place, frames with the rows
    /// being rebuilt and nothing over them, blank, empty, misplaced or moved frames while the page
    /// rests (it rests at the oldest row held for half the run), and a Jump to bottom that does
    /// not end following the prompt. The flicks' own frames are counted and not asserted: a fling
    /// at this speed outruns Ghostty's frames on the way up, and a prune that lands under one is
    /// not counted by the screen (verify/terminal-scroll-flood.md, Open).
    @MainActor
    func testOlderRowsAreNotAskedForOnceThePhonesCopyIsFull() throws {
        _ = try mirrorLimit(rest: 3, seconds: 135)
    }

    /// "isn't there a viewport jump in the terminal?" (Aziz, 2026-12-17, of the recording of the
    /// test above): at rest on the oldest rows the phone's copy holds, with no touch, every row
    /// on screen was replaced by rows 888 further on. A full copy drops its oldest page of rows
    /// for each page of new ones, the reader stood on that page, and the screen showed the copy's
    /// new first rows: once per page of output, every 7 s at this agent's 120 rows a second.
    ///
    /// The same run as the test above, with 24 s at rest at the oldest row held instead of 3
    /// (three pages of output). What fails it: a row count that dropped the rows under a page at
    /// rest or in motion (`rows-renumbered`), no output held for the
    /// reader, held output that did not go on at Jump to bottom, and everything the test above
    /// fails on (the page must end following the prompt on the last row written).
    @MainActor
    func testTheOldestRowsHeldStayUnderAReaderAtRestWhileAnAgentStreams() throws {
        let scroll = try mirrorLimit(rest: 24, seconds: 185)
        let counters = scroll["counters"] as? [String: Int] ?? [:]
        let timeline = scroll["timeline"] as? [String] ?? []
        let renumbered = counters.filter { $0.key.hasPrefix("rows-renumbered.") }
        func sum(_ prefix: String) -> Int { counters.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +) }
        let line = "READER_HOLD renumbered=\(counters.filter { $0.key.hasPrefix("rows-renumbered.") }) holds=\(counters.filter { $0.key.hasPrefix("reader-") }) prunes=\(counters.filter { $0.key.hasPrefix("history-prune.") }) \(timeline.filter { $0.contains("held for") }.prefix(3))"
        print(line)
        let said = XCTAttachment(string: line)
        said.name = "reader-hold"
        said.lifetime = .keepAlways
        add(said)
        XCTAssertEqual(renumbered.values.reduce(0, +), 0, "the rows under the page were dropped for newer ones: \(renumbered)")
        XCTAssertGreaterThan(sum("reader-hold."), 1, "output was not held for the reader at the oldest rows both times (flicks, then the status bar): \(counters)")
        XCTAssertEqual(sum("reader-hold-ended."), sum("reader-hold."), "output held for the reader did not go on: \(counters.filter { $0.key.hasPrefix("reader-hold") })")
        // Both visits end at a Jump to bottom: a hold a fetch's reset ended is not one of the two.
        XCTAssertGreaterThanOrEqual(sum("reader-hold-ended.following"), 2, "the held output did not go on when each Jump to bottom's glide ended at the prompt: \(counters.filter { $0.key.hasPrefix("reader-hold") })")
        // Output is held from three pages of rows below the first: the rest was on the first row
        // itself (24 s of it; the status bar's visit alone is under 800 frames).
        let firstRow = scroll["firstRow"] as? [String: Any] ?? [:]
        XCTAssertGreaterThan(firstRow["restFrames"] as? Int ?? 0, 900, "the page did not rest at the oldest row held: \(firstRow)")
        XCTAssertGreaterThan(sum("reader-drained."), 0, "no held output was fed to its end: \(counters.filter { $0.key.hasPrefix("reader-") })")
        XCTAssertEqual(sum("reader-drain-late."), 0, "the held output was not on screen in time after Jump to bottom: \(timeline.filter { $0.contains("after it was due") })")
        XCTAssertEqual(sum("reader-hold-spent."), 0, "the held output went over its limit (6 MiB; this run holds about 2 MB in 35 s)")
    }

    /// What a person does at the oldest rows held reaches the terminal behind the output held for
    /// them, so that output goes at once: a typed key brings the page to the prompt with the key's
    /// echo behind it, the composer's Send does too, and Clear (the page menu's,
    /// or the Mac's Cmd-K) empties the page. Held on, a clear waited in the queue and the page
    /// showed the old rows as if nothing had been tapped, and so did the answer to a draft sent (the
    /// Mac pastes it: nothing brought the prompt into view); a few rows a frame, a key's echo came
    /// up to 30 s later.
    @MainActor
    func testAKeyASendAndAClearReachAReaderAtTheOldestRowsHeldWhileAnAgentStreams() throws {
        let app = XCUIApplication()
        app.launchArguments += Self.fullCopyArguments(seconds: 170) + ["-CmuxMobileFloodBenchButtons", "1", "-CmuxMobileFloodBenchHold", "1"]
        app.launch()
        defer { app.terminate() }
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ step: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "reader-hold-\(step)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        flickToTheOldestRowsHeld(app, untilHeld: true)
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom at the oldest row held")
        hold(20)
        keep("1-at-rest")
        app.buttons["flood-bench.key"].tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 4), "the page did not follow the prompt after a key")
        hold(2)
        keep("2-after-a-key")
        let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
        func backToTheOldestRow(_ step: String) {
            if bar.exists { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after the status bar's tap")
            hold(10)
            keep(step)
        }
        backToTheOldestRow("3-at-rest-before-a-send")
        app.buttons["flood-bench.send"].tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 4), "the page did not follow the prompt after the composer's Send")
        hold(2)
        keep("4-after-a-send")
        backToTheOldestRow("5-at-rest-before-a-clear")
        app.buttons["flood-bench.clear"].tap()
        // Nothing is above the prompt: no Jump to bottom.
        XCTAssertTrue(jump.waitForNonExistence(timeout: 4), "the page still shows the old rows after Clear")
        keep("6-after-a-clear")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 240), "no bench result")
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let counters = (scroll["counters"] as? [String: Int] ?? [:]).filter { $0.key.hasPrefix("reader-") }
        // (A slow host's gestures can outlast the flood.)
        let spans = ["flood", "after"].compactMap { object[$0] as? [String: Any] }.filter { $0["echoCount"] as? Int ?? 0 > 0 }
        let echoMax = spans.compactMap { ($0["echoMaxms"] as? NSNumber)?.doubleValue }.max()
        let line = "READER_HOLD_ACTS holds=\(counters) echoMaxms=\(echoMax ?? -1) \((scroll["timeline"] as? [String] ?? []).filter { $0.contains("held for") })"
        print(line)
        let said = XCTAttachment(string: line)
        said.name = "reader-hold-acts"
        said.lifetime = .keepAlways
        add(said)
        func sum(_ prefix: String) -> Int { counters.filter { $0.key.hasPrefix(prefix) }.values.reduce(0, +) }
        // Output was held at the moment of each: the page did not only happen to follow.
        XCTAssertGreaterThanOrEqual(sum("reader-hold-typed."), 2, "no output was held as the key was typed and the draft sent: \(counters)")
        XCTAssertGreaterThanOrEqual(sum("reader-hold-cleared."), 1, "no output was held as the terminal was cleared: \(counters)")
        XCTAssertEqual(sum("reader-hold-ended."), sum("reader-hold."), "held output did not go on: \(counters)")
        // What was held, the echo, the answer and the clear behind it, was fed to its end each time, at most
        // 1.5 s after it was due (at once). (The bench's own echo time is too long here: each fetch of older
        // rows drops output the fake Mac counted, and it waits for as many bytes more.)
        XCTAssertGreaterThanOrEqual(sum("reader-drained."), 3, "held output was not fed to its end after the key, the Send and the Clear: \(counters)")
        XCTAssertEqual(sum("reader-drain-late."), 0, "held output was not on screen in time: \(counters)")
        XCTAssertEqual(scroll["jumpRowMissingFrames"] as? Int, 0, "frames without Jump to bottom on a page away from the prompt")
        XCTAssertEqual(scroll["jumpRowBlinks"] as? Int, 0, "Jump to bottom was hidden and shown in one step")
        XCTAssertNotNil(echoMax, "the key's echo was never on screen")
    }

    /// Older rows come in under a reader and the phone's copy is rebuilt: the still over the page goes
    /// on the first frame of the reader's rows. A frame drawn before those rows were asked for, still
    /// in the GPU when the terminal reported them, was taken for theirs: a reader 12,500 rows up
    /// saw the newest rows for one frame. Here every rebuild's frames come in that order.
    @MainActor
    func testOlderRowsNeverBringAFrameOfOtherRows() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "28",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "20000", "-CmuxMobileFloodBenchLinkMs", "90",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "60",
            "-CmuxMobileFloodBenchReportsFirst",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func drag(_ velocity: XCUIGestureVelocity, holding: TimeInterval = 0) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: velocity, thenHoldForDuration: holding)
        }
        // The first older rows come under a finger kept down, the next ones between and under flings.
        drag(.slow, holding: 1.5)
        hold(1)
        Self.withoutIdleWaits { for _ in 0..<12 { drag(XCUIGestureVelocity(9000)); hold(0.4) } }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 120), "no bench result")
        let summary = XCTAttachment(string: result.label)
        summary.name = "other-rows-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let counters = scroll["counters"] as? [String: Int] ?? [:]
        let ordered = counters.filter { $0.key.hasPrefix("bench-report-first.") }.values.reduce(0, +)
        XCTAssertGreaterThanOrEqual(ordered, 1, "rebuilds whose frames came behind the reader's report: \(counters)")
        XCTAssertEqual(scroll["olderFramesShown"] as? Int, 0, "frames drawn before the rows they were placed at were asked for: \(scroll["olderFrames"] ?? "-")")
        let unproven = counters.filter { $0.key.hasPrefix("held-frame-unproven.") }.values.reduce(0, +)
        // (A slow host can take longer over the next frame than a still waits.)
        XCTAssertLessThan(unproven, ordered, "stills that waited out their time for the reader's rows: \(counters)")
        XCTAssertEqual(scroll["otherRowsAfterRebuild"] as? Int, 0, "frames of other rows than the reader's after a rebuild: \(scroll["otherRows"] ?? "-")")
    }

    /// Jump to bottom hidden and shown again in one step stays with a reader. (A reader on the oldest
    /// rows of a full copy had none for 20 s in a run of the test above, after a frame of other rows
    /// that hid it. This holds the row to its state; it does not bring that loss about: it passed
    /// before the row counted its hides, too.)
    @MainActor
    func testJumpToBottomStaysWithAReaderWhenItIsHiddenAndShownInOneStep() throws {
        let app = XCUIApplication()
        app.launchArguments += Self.fullCopyArguments(seconds: 40) + ["-CmuxMobileFloodBenchButtons", "1"]
        app.launch()
        defer { app.terminate() }
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)), withVelocity: .slow, thenHoldForDuration: 0.3)
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after a scroll up")
        for time in 1...3 {
            app.buttons["flood-bench.row"].tap()
            hold(1)
            XCTAssertTrue(jump.exists, "Jump to bottom did not come back (time \(time))")
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "jump-row-hidden-and-shown"
        shot.lifetime = .keepAlways
        add(shot)
        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 4), "Jump to bottom still shows after its tap")
    }

    /// Older rows are on their way to a reader at rest, who types or taps Jump to bottom as they come in: the
    /// page stays at the prompt. The place read for the reader as the rows came was kept, and
    /// took the page back up to it.
    @MainActor
    func testAKeyOrJumpToBottomAsOlderRowsComeInKeepsThePageAtThePrompt() throws {
        for how in ["type", "jump"] {
            let app = XCUIApplication()
            app.launchArguments += [
                "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "14",
                "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "20000", "-CmuxMobileFloodBenchLinkMs", "1500",
                "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "60",
                "-CmuxMobileFloodBenchMidReplay", how,
            ]
            app.launch()
            defer { app.terminate() }
            func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
            let phase = app.staticTexts["flood-bench.phase"]
            XCTAssertTrue(phase.waitForExistence(timeout: 60), "\(how): the bench never started")
            let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
            XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "\(how): the bench never reached the flood")
            // Up to where older rows are asked for, and at rest before they come.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)), withVelocity: .slow, thenHoldForDuration: 0.2)
            // (No look at Jump to bottom here: on a slow host the rows came, and the key with them, before
            // it. That the page was scrolled up then is what `bench-mid-replay-` below counts.)
            let jump = app.buttons["terminal.jumpToBottom"]
            hold(6)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "at-the-prompt-after-\(how)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertFalse(jump.exists, "\(how): the page went back to the reader's old rows")
            let result = app.staticTexts["flood-bench.result"]
            XCTAssertTrue(result.waitForExistence(timeout: 120), "\(how): no bench result")
            let summary = XCTAttachment(string: result.label)
            summary.name = "mid-replay-\(how)-bench-result"
            summary.lifetime = .keepAlways
            add(summary)
            let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
            let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
            let counters = scroll["counters"] as? [String: Int] ?? [:]
            XCTAssertEqual(counters.filter { $0.key.hasPrefix("bench-mid-replay-\(how).") }.values.reduce(0, +), 1, "\(how): not done as older rows came in: \(counters)")
            XCTAssertEqual(scroll["restPhase"] as? String, "following", "\(how): the page follows")
        }
    }

    /// A long session whose agent streams 120 rows a second, for a reader who goes to where the phone's copy is full.
    private static func fullCopyArguments(seconds: Int) -> [String] {
        [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "\(seconds)",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "120000", "-CmuxMobileFloodBenchLinkMs", "90",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "60",
        ]
    }

    /// Flick after flick up through the rows held, and on at the top once the copy is full: for as
    /// long on every host, or (`untilHeld`) until output waits for the reader there and the page
    /// rests on the oldest row itself. What waits is the agent's output of every second at the top,
    /// and past 6 MiB it goes: a slow host's flicks alone took it over that.
    @MainActor
    private func flickToTheOldestRowsHeld(_ app: XCUIApplication, untilHeld: Bool = false, onTheWay: () -> Void = {}) {
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1)
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        // The phone holds the screen alone: the first pull, finger kept down, brings the first rows.
        top.press(forDuration: 0.05, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 2)
        hold(1)
        Self.withoutIdleWaits {
            // (Held from three pages of rows below the first: one more burst goes to the first, and
            // on a slow host one was 543 rows short.)
            for burst in 0..<14 {
                for _ in 0..<8 {
                    top.press(forDuration: 0.02, thenDragTo: low, withVelocity: XCUIGestureVelocity(48000), thenHoldForDuration: 0)
                }
                hold(1)
                if burst == 3 { onTheWay() }
                let held = app.staticTexts["flood-bench.hold"]
                if untilHeld, held.exists, held.label == "first row" { break }
            }
        }
    }

    /// The run the first two tests above make: `rest` seconds at the oldest row held before the pull.
    @MainActor
    private func mirrorLimit(rest: TimeInterval, seconds: Int) throws -> [String: Any] {
        let app = XCUIApplication()
        app.launchArguments += Self.fullCopyArguments(seconds: seconds) + (rest > 3 ? ["-CmuxMobileFloodBenchHold", "1"] : [])
        app.launch()
        defer { app.terminate() }
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ step: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "mirror-limit-\(step)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        flickToTheOldestRowsHeld(app, untilHeld: rest > 3) { keep("1-on-the-way-up") }
        hold(3)
        keep("2-at-rest-at-the-oldest-row-held")
        if rest > 3 {
            hold(rest - 3)
            keep("2b-still-at-rest-at-the-oldest-row-held")
        }
        // A finger pulls down at the oldest row held and lets go: the page springs back to it.
        top.press(forDuration: 0.05, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 1)
        hold(2)
        keep("3-after-a-pull-at-the-oldest-row-held")
        let jump = app.buttons["terminal.jumpToBottom"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom at the oldest row held")
        jump.tap()
        hold(3)
        keep("4-following-again")
        XCTAssertFalse(jump.exists, "Jump to bottom still shows after its tap")
        if rest > 3 {
            // The status bar's tap goes to the same rows with no gesture: they stay for more than a page of output.
            let bar = XCUIApplication(bundleIdentifier: "com.apple.springboard").statusBars.firstMatch
            if bar.exists { bar.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.02)).tap() }
            hold(10)
            keep("5-at-the-oldest-row-held-after-a-status-bar-tap")
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom after the status bar's tap")
            jump.tap()
            hold(3)
            keep("6-following-again")
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 240), "no bench result")
        print("MIRROR_LIMIT_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "mirror-limit-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let timeline = scroll["timeline"] as? [String] ?? []
        let answered = object["history"] as? [[String: Any]] ?? []
        let fetches = answered.filter { $0["cmd"] as? String == "attach" && ($0["asked"] as? Int ?? 0) >= 2000 }
        // The most rows the phone's copy held, from the screen's own notes of its row count
        // (`17282 rows` at each ask, each replay laid out and each place).
        func rowsNoted(_ note: String) -> Int? {
            var from = note.startIndex
            while let found = note.range(of: " rows", range: from..<note.endIndex) {
                let digits = String(note[..<found.lowerBound].reversed().prefix { $0.isNumber }.reversed())
                if let rows = Int(digits) { return rows }
                from = found.upperBound
            }
            return nil
        }
        let counted = timeline.filter { $0.contains("older rows asked") || $0.contains("replay laid out") || $0.contains("after the replay's report") }
        let held = counted.compactMap(rowsNoted).max() ?? 0
        XCTAssertGreaterThan(held, 2000, "no row count in the timeline: \(timeline.prefix(12))")
        // A fetch that asks for more rows than the copy ever held cannot be kept. The first one
        // finds the limit (nothing said so before it); every one after it was asked for in vain.
        let over = fetches.filter { ($0["asked"] as? Int ?? 0) > held + 500 }
        let full = timeline.filter { $0.contains("the mirror is full") }
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        let flicked: [String] = phases.filter { $0.key.hasPrefix("interacting") }.map { phase in
            let frames = phase.value["frames"] as? Int ?? 0, misplaced = phase.value["misplacedFrames"] as? Int ?? 0
            return "\(phase.key): \(frames) frames, \(misplaced) misplaced, \(phase.value["blankFrames"] as? Int ?? 0) blank"
        }.sorted()
        let counts = "MIRROR_LIMIT held=\(held) fetches=\(fetches.count) over=\(over.count) asked=\(fetches.compactMap { $0["asked"] as? Int }) bytes=\(fetches.compactMap { $0["bytes"] as? Int }) omitted=\(fetches.last?["omitted"] ?? "-") \(flicked) \(full)"
        print(counts)
        let said = XCTAttachment(string: counts)
        said.name = "mirror-limit-fetches"
        said.lifetime = .keepAlways
        add(said)
        XCTAssertTrue(!over.isEmpty || !full.isEmpty, "the reader never got to where the phone's copy is full (\(held) rows held, fetches \(fetches.compactMap { $0["asked"] as? Int }))")
        XCTAssertGreaterThan(fetches.last?["omitted"] as? Int ?? 0, 20000, "the Mac did not hold far more rows than the phone's copy: \(fetches.last ?? [:])")
        XCTAssertLessThanOrEqual(over.count, 2, "\(over.count) fetches asked for more rows than the phone's copy holds (\(held)): fetch after fetch at its limit, asked \(over.compactMap { $0["asked"] as? Int }), replays of \(over.compactMap { $0["bytes"] as? Int }) bytes")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        XCTAssertEqual(scroll["jumpRowMissingFrames"] as? Int, 0, "frames without Jump to bottom on a page away from the prompt: \(timeline.filter { $0.contains("jump to bottom") })")
        XCTAssertEqual(scroll["jumpRowBlinks"] as? Int, 0, "Jump to bottom was hidden and shown in one step: \(timeline.filter { $0.contains("jump to bottom") })")
        let rebuilt = scroll["rebuilt"] as? [String: Any] ?? [:]
        XCTAssertEqual(rebuilt["bareFrames"] as? Int, 0, "frames with the rows being rebuilt and nothing over them: \(rebuilt)")
        XCTAssertFalse(phases.keys.filter { $0.hasPrefix("reading") }.isEmpty, "the page was never at rest above the prompt: \(phases.keys.sorted())")
        for (key, stats) in phases where !key.hasPrefix("interacting") {
            TerminalScrollWhileStreamingUITests.expectRowsInPlace(key, stats, scroll)
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            XCTAssertEqual(stats["topGapFrames"] as? Int, 0, "\(key): the first row rested below the top bar (at most \(stats["topGapMaxPt"] ?? "-") pt): \(scroll["topGap"] ?? "-")")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt): \(scroll["readerMoved"] ?? "-")")
            }
            if key.hasPrefix("following") {
                XCTAssertEqual(stats["followBackFrames"] as? Int, 0, "\(key): a following page went back up: \(scroll["followBack"] ?? "-")")
            }
        }
        // Jump to bottom from the oldest row held ends at the prompt, and the page rests on the last row.
        XCTAssertEqual(scroll["restPhase"] as? String, "following", "the page does not follow the prompt after Jump to bottom")
        XCTAssertLessThanOrEqual((scroll["restBelowBottomPt"] as? NSNumber)?.doubleValue ?? 99, 0.5, "the page rests above the last row")
        return scroll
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
            TerminalScrollWhileStreamingUITests.expectRowsInPlace(key, stats, scroll)
        }
    }
}
