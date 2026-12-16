import XCTest

/// What is on screen while the page moves faster than its rows are drawn, and while the rows
/// are rebuilt under a reader (Aziz, 2026-12-15, a recording of the app with the first fix in:
/// "a blinking-ish effect").
///
/// Frame by frame, the recording shows two things. A finger on the scroll indicator (held on
/// it until it thickens, then dragged): UIKit moves the page with the thumb, a hundred rows or
/// more per display frame, and the page was empty for four frames, showed three to eight rows
/// at its top for eight, and was whole again once the thumb slowed. And older rows arriving
/// under a reader at rest at the oldest row held: Jump to bottom went and came back at every
/// arrival, and one arrival left the page a thousand rows above the reader's place.
///
/// The flood bench's fake Mac (`TerminalFloodBench`, DEBUG), a real finger (XCUITest touches)
/// and `TerminalScrollProbe`, which measures every committed frame. Prints one line of JSON per
/// case. What fails a case: a frame with background where the terminal has rows, a frame placed
/// where its rows do not belong, a reader who is not on the same line after a rebuild, and Jump
/// to bottom leaving while the reader stays.
final class TerminalRowsOnScreenWhileStreamingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// The scroll indicator dragged through a long session, up to the oldest rows and back
    /// down past the newest, while an agent streams.
    @MainActor
    func testTheScrollIndicatorDraggedThroughALongSessionWhileAnAgentStreams() throws {
        try scrub(appearance: .light)
    }

    /// The same in the dark appearance.
    @MainActor
    func testTheScrollIndicatorDraggedThroughALongSessionWhileAnAgentStreamsInDark() throws {
        try scrub(appearance: .dark)
    }

    @MainActor
    private func scrub(appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .light }
        let look = appearance == .dark ? "dark" : "light"
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "50",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchThumb", "1", "-CmuxMobileFloodBenchPrefillRows", "4000",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentLines", "2", "-CmuxMobileFloodBenchAgentHz", "30",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "scrub-\(look)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 120), .completed, "the bench never reached the flood")
        hold(1.5)
        keep("1-following")
        // Up into the session: fling after fling, each catching the last.
        for _ in 0..<7 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: XCUIGestureVelocity(9000), thenHoldForDuration: 0)
            hold(0.25)
        }
        hold(2)
        keep("2-reading")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let label = app.staticTexts["flood-bench.thumb"]
        // The thumb's frame in screen points.
        func thumb() -> CGRect? {
            guard label.waitForExistence(timeout: 5) else { return nil }
            let numbers = label.label.split(separator: " ").compactMap { Double($0) }
            guard numbers.count == 4 else { return nil }
            return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        }
        // A short move of the page: UIKit shows the indicator, and a finger can take it for the moment it shows.
        func nudge(_ from: CGFloat, _ to: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
                       withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.2)
        }
        // A finger held on the thumb until it thickens, then dragged to `y` (screen points) and held there.
        func drag(_ from: CGRect, toY y: CGFloat) {
            origin.withOffset(CGVector(dx: from.midX, dy: from.midY))
                .press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: from.midX, dy: y)),
                       withVelocity: XCUIGestureVelocity(1500), thenHoldForDuration: 0.6)
        }
        nudge(0.45, 0.52)
        hold(0.3)
        let before = try XCTUnwrap(thumb(), "no scroll indicator after a drag: \(label.exists ? label.label : "no label")")
        nudge(0.52, 0.45)
        // To the oldest rows.
        drag(before, toY: 40)
        hold(1)
        keep("3-after-the-drag-up")
        let top = try XCTUnwrap(thumb(), "no scroll indicator after its drag")
        XCTAssertLessThan(top.midY, before.midY - 100,
                          "the scroll indicator did not take the finger: its thumb was at \(before) and is at \(top)")
        nudge(0.45, 0.52)
        hold(0.3)
        let high = try XCTUnwrap(thumb(), "no scroll indicator after a drag at the top")
        nudge(0.52, 0.45)
        // Back down, past the newest rows (the finger ends under the composer, as a person's does).
        drag(high, toY: app.frame.height - 30)
        hold(1.5)
        keep("4-after-the-drag-down")
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("SCRUB_BENCH \(look) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "scrub-\(look)-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        // The drags were the ones this case is for: the page moved further in one frame than the
        // rows a frame holds beyond the page (48 on each side).
        let fastest = phases["interacting+flood"]?["pageRowsPerFrameMax"] as? Double ?? 0
        XCTAssertGreaterThan(fastest, 60, "the page never moved faster than a frame's spare rows (\(fastest) rows in a frame at most)")
        for (key, stats) in phases {
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
    }

    /// Older rows arrive under a reader who has stopped: at the oldest row held, and on the way
    /// to it.
    ///
    /// The session is a build log's (`-CmuxMobileFloodBenchAgentStyle wide`): lines that wrap to
    /// three rows at the phone's width, so a replay is several hundred kilobytes and is parsed
    /// over more than one display frame. Each answer takes 300 ms (a fetch is four of them), so
    /// a replay lands more than a second after it was asked for, after the fling that asked.
    /// Every wrapped row carries its line's number: the line at the top of the page when a
    /// reset comes is the line there when the still goes.
    @MainActor
    func testOlderRowsArriveUnderAReaderAtRest() throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "70",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "4000", "-CmuxMobileFloodBenchLinkMs", "300",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentStyle", "wide",
            "-CmuxMobileFloodBenchAgentLines", "1", "-CmuxMobileFloodBenchAgentHz", "15",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "at-rest-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func drag(_ velocity: XCUIGestureVelocity) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: velocity, thenHoldForDuration: 0)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1.5)
        keep("1-the-screen-alone")
        // The first pull asks for 2,000 rows; they land after it, on a reader a few rows above the prompt.
        drag(.slow)
        hold(3)
        keep("2-after-the-first-rows")
        // Up to the oldest row held and a rest there, again and again: each rest takes the next rows in.
        for round in 0..<6 {
            for _ in 0..<4 {
                drag(XCUIGestureVelocity(9000))
                hold(0.25)
            }
            hold(3)
            keep("3-rest-\(round + 1)")
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("AT_REST_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "at-rest-bench-result"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        let scroll = try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
        let timeline = scroll["timeline"] as? [String] ?? []
        // The number of the line a note's top row is of (`top row 110 '3 lint #000123 fetch #00'`).
        func line(_ note: String) -> Int? {
            guard let quote = note.range(of: "top row ")?.upperBound, let open = note[quote...].firstIndex(of: "'") else { return nil }
            var text = note[note.index(after: open)...]
            while let hash = text.firstIndex(of: "#") {
                let digits = text[text.index(after: hash)...].prefix { $0.isNumber }
                if digits.count == 6 { return Int(digits) }
                text = text[text.index(after: hash)...]
            }
            return nil
        }
        // Every reset that came to a reader with no finger on the page and none flinging it.
        var atRest = 0
        for (index, note) in timeline.enumerated() where note.contains("reset: no finger state=reading") {
            atRest += 1
            let rest = timeline[(index + 1)...]
            let end = rest.firstIndex { $0.contains("reset: ") } ?? timeline.endIndex
            let span = timeline[(index + 1)..<end]
            guard let released = span.first(where: { $0.contains("still released") }) else {
                XCTFail("no still over the rows rebuilt under a reader at rest: \(note) then \(Array(span))")
                continue
            }
            let until = span.firstIndex(of: released) ?? end
            // The reader stays above the prompt throughout: the row that takes them back to it stays too.
            if timeline[(index + 1)..<until].contains(where: { $0.contains("jump to bottom hidden") }) {
                XCTFail("Jump to bottom left while the rows under a reader were rebuilt: \(Array(timeline[index...until]))")
            }
            guard let before = line(note), let after = line(released) else { continue }
            XCTAssertLessThanOrEqual(abs(after - before), 2,
                                     "a reader at rest lost their place: line \(before) at the reset, \(after) when the still went: \(Array(timeline[index...until]))")
        }
        XCTAssertGreaterThanOrEqual(atRest, 2, "older rows never arrived under a reader at rest: \(timeline.filter { $0.contains("reset: ") })")
        let rebuilt = scroll["rebuilt"] as? [String: Any] ?? [:]
        XCTAssertEqual(rebuilt["bareFrames"] as? Int, 0, "frames with the rows being rebuilt and nothing over them: \(rebuilt)")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        XCTAssertEqual(timeline.filter { $0.contains("gate expired") }.count, 0, "a replay was not in by its deadline")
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
}
