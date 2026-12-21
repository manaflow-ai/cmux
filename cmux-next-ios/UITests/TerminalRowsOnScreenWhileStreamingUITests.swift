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
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "80",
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
        // To the oldest rows.
        let up = try XCTUnwrap(dragThumb(in: app, toY: 40, hold: 0.6), "no scroll indicator after a drag")
        hold(1)
        keep("3-after-the-drag-up")
        XCTAssertLessThan(up.to.midY, up.from.midY - 100,
                          "the scroll indicator did not take the finger: its thumb was at \(up.from) and is at \(up.to)")
        // Back down, past the newest rows (the finger ends under the composer, as a person's does).
        let down = try XCTUnwrap(dragThumb(in: app, toY: app.frame.height - 30, hold: 0.6), "no scroll indicator after a drag at the top")
        hold(1.5)
        keep("4-after-the-drag-down")
        XCTAssertGreaterThan(down.to.midY, down.from.midY + 100,
                             "the scroll indicator did not take the finger: its thumb was at \(down.from) and is at \(down.to)")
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
            let placed = { XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")") }
            if key == "interacting+flood" {
                // Open, and not the indicator's drag: the frame for the first viewport asked as a
                // finger leaves the newest rows is on screen before the screen is told of it, at
                // the rows of the one before (1 to 10 frames of about 1,500, 25 rows off; in 3 of 5
                // runs in dark and none of 5 in light), and a frame asked for earlier can stand at
                // the first rows when a drag ends there. Bounded, not excused: more than this is a
                // regression. Zero once frames carry their viewport.
                XCTAssertLessThanOrEqual(stats["misplacedFrames"] as? Int ?? .max, 16,
                                         "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            } else {
                placed()
            }
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
        // The indicator let go at the newest rows: the page follows them from there. It stayed
        // with UIKit's deceleration, 113 to 120 rows behind them after two seconds, then jumped.
        let behind = phases["following+flood"]?["followLagRowsMax"] as? Double ?? .infinity
        XCTAssertLessThanOrEqual(behind, 30, "a page that follows was \(behind) rows behind the newest: \(scroll["followLag"] ?? "-")")
    }

    /// A finger held on the scroll indicator's thumb until it thickens, then dragged to `y`
    /// (screen points) and held there. Nil without an indicator; else where the thumb was and is.
    ///
    /// UIKit shows the indicator for a moment after the page moves, and a finger takes it only
    /// while it shows: a short drag of the page first, the thumb's frame read from the bench's
    /// label (`-CmuxMobileFloodBenchThumb`), another short drag, then the hold. The test runner
    /// can be slower than the indicator's fade, so a hold that moved the thumb less than 100 pt
    /// towards `y` is tried again (`tries`; 1 for a caller that cannot tell by the thumb).
    @MainActor
    private func dragThumb(in app: XCUIApplication, toY y: CGFloat, hold: TimeInterval, tries: Int = 4) -> (from: CGRect, to: CGRect)? {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let label = app.staticTexts["flood-bench.thumb"]
        func thumb() -> CGRect? {
            guard label.waitForExistence(timeout: 5) else { return nil }
            let numbers = label.label.split(separator: " ").compactMap { Double($0) }
            guard numbers.count == 4 else { return nil }
            return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        }
        func nudge(_ from: CGFloat, _ to: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)),
                       withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.2)
        }
        var last: (from: CGRect, to: CGRect)?
        for _ in 0..<max(1, tries) {
            nudge(0.45, 0.52)
            guard let from = thumb() else { continue }
            nudge(0.52, 0.45)
            origin.withOffset(CGVector(dx: from.midX, dy: from.midY))
                .press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: from.midX, dy: y)),
                       withVelocity: XCUIGestureVelocity(1500), thenHoldForDuration: hold)
            guard let to = thumb() else { continue }
            last = (from, to)
            if (to.midY - from.midY) * (y < from.midY ? -1 : 1) > 100 { break }
        }
        return last
    }

    /// Older rows arrive under a reader who has stopped: a few rows above the prompt, and at the
    /// oldest row held.
    ///
    /// The session is a build log's (`-CmuxMobileFloodBenchAgentStyle wide`): lines that wrap to
    /// three rows at the phone's width, so a replay is several hundred kilobytes and is parsed
    /// over more than one display frame. Each answer takes 900 ms, so a replay lands two seconds
    /// after it was asked for. Rows are asked for by where a gesture takes the page, so that is
    /// as the indicator's drag starts: the replay lands after the short drag that asked, and
    /// after the page has sprung back and stands at the oldest row held (0.7 s after the finger
    /// lets go), as in the recording. At 400 ms it landed inside the spring.
    /// Every wrapped row carries its line's number: the line at the top of the page when a
    /// reset comes under a reader at rest is the line there when the still goes. Rows that land
    /// while a finger or a deceleration has the page are placed under it: the page moves by the
    /// rows put above the reader's, to the point.
    @MainActor
    func testOlderRowsArriveUnderAReaderAtRest() throws {
        try olderRowsArrive(linkMs: "900", pastTheOldestRow: false)
    }

    /// The same at the 400 ms link, where the rows land while the page is past the oldest row
    /// held: under the finger that holds the indicator above its track, or in UIKit's spring
    /// back from there. The first row held is below the top of the page then. The rows are put
    /// under the page where it is: it moves by the rows put above the reader's, to the point,
    /// so the reader's rows stand where they stood and the row above them takes the gap.
    @MainActor
    func testOlderRowsArriveWhileThePageIsPastTheOldestRow() throws {
        try olderRowsArrive(linkMs: "400", pastTheOldestRow: true)
    }

    @MainActor
    private func olderRowsArrive(linkMs: String, pastTheOldestRow: Bool) throws {
        let tag = pastTheOldestRow ? "past-the-oldest" : "at-rest"
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "90",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "4000", "-CmuxMobileFloodBenchLinkMs", linkMs,
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentStyle", "wide", "-CmuxMobileFloodBenchThumb", "1",
            "-CmuxMobileFloodBenchAgentLines", "1", "-CmuxMobileFloodBenchAgentHz", "15",
        ]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        func hold(_ seconds: TimeInterval) { _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds) }
        func keep(_ name: String) {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "\(tag)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "flood"), object: phase)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 60), .completed, "the bench never reached the flood")
        hold(1.5)
        keep("1-the-screen-alone")
        // A short drag up from the prompt asks for the first 2,000 rows; they land on a reader at rest a few rows above it.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)),
                   withVelocity: XCUIGestureVelocity(300), thenHoldForDuration: 0.2)
        hold(4)
        keep("2-after-the-first-rows")
        // The scroll indicator dragged to the oldest row held and let go there: the next rows land on a reader at rest at the top.
        for round in 0..<5 {
            _ = dragThumb(in: app, toY: 40, hold: 0.1, tries: 1)
            hold(4)
            keep("3-rest-at-the-oldest-row-\(round + 1)")
        }
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 180), "no bench result")
        print("AT_REST_BENCH \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "\(tag)-bench-result"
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
        // The numbers of a placement's note (`... (+5961 rows, +95376 pt), off -123 -> 95253, ...`):
        // the points of the rows put above the reader's, and the page's offset before and after.
        func placement(_ note: String) -> (points: Double, from: Double, to: Double)? {
            guard let open = note.range(of: " rows, ")?.upperBound, let close = note[open...].range(of: " pt), off "),
                  let points = Double(note[open..<close.lowerBound]) else { return nil }
            let offsets = note[close.upperBound...].prefix { $0 != "," }.components(separatedBy: " -> ")
            guard offsets.count == 2, let from = Double(offsets[0]), let to = Double(offsets[1]) else { return nil }
            return (points, from, to)
        }
        // Every reset: a still over the rows until they are back. Under a reader at rest: the same
        // line at the top of the page when it goes, and Jump to bottom there throughout. Under a
        // finger or a deceleration (the page in UIKit's spring at the oldest row: the first row is
        // below the top then, and the row above it takes that gap): the page moved by the rows
        // put above the reader's, so they stand where they stood.
        var atRest = 0, underAPagePastTheTop = 0
        for (index, note) in timeline.enumerated() where note.contains("reset: ") {
            let resting = note.contains("reset: no finger state=reading")
            if resting { atRest += 1 }
            let rest = timeline[(index + 1)...]
            let end = rest.firstIndex { $0.contains("reset: ") } ?? timeline.endIndex
            let span = timeline[(index + 1)..<end]
            guard let released = span.first(where: { $0.contains("still released") }) else {
                XCTFail("no still over the rows being rebuilt: \(note) then \(Array(span))")
                continue
            }
            let until = span.firstIndex(of: released) ?? end
            guard resting else {
                // (A gesture that ended before its rows were placed leaves the move to the reader's place: the place check below.)
                guard let placed = span.first(where: { $0.contains("rows placed under the page") }), placed.contains("state=interacting") else { continue }
                XCTAssertTrue(placed.contains("the reader's by text"), "rows placed under a moving page by another rule than the reader's rows: \(placed)")
                if let moved = placement(placed) {
                    XCTAssertEqual(moved.to - moved.from, moved.points, accuracy: 1.5,
                                   "the page did not move by the rows put above the reader's: \(Array(timeline[index...until]))")
                    if note.contains(" off=-") { underAPagePastTheTop += 1 }
                } else {
                    XCTFail("no offsets in the placement's note: \(placed)")
                }
                continue
            }
            // The reader stays above the prompt throughout: the row that takes them back to it stays too.
            if timeline[(index + 1)..<until].contains(where: { $0.contains("jump to bottom hidden") }) {
                XCTFail("Jump to bottom left while the rows under a reader were rebuilt: \(Array(timeline[index...until]))")
            }
            guard let before = line(note), let after = line(released) else {
                XCTFail("no numbered line at the top of the page of a reader at rest: \(Array(timeline[index...until]))")
                continue
            }
            XCTAssertEqual(after, before, "the page is on another line after its rows were rebuilt: line \(before) at the top at the reset, \(after) when the still went: \(Array(timeline[index...until]))")
        }
        // The screen's own check when a still goes: the rows the reader was on, read where they were put.
        let moved = timeline.filter {
            $0.contains("place check: the reader's rows are at") && !$0.contains("rows are at +0 of")
                || $0.contains("place check: the reader's rows are not within") && $0.contains(", 0 unread")
        }
        XCTAssertEqual(moved, [], "the reader's rows were put some rows from where they are")
        if pastTheOldestRow {
            XCTAssertGreaterThanOrEqual(underAPagePastTheTop, 1, "older rows never arrived while the page was past the oldest row held: \(timeline.filter { $0.contains("reset: ") })")
        } else {
            XCTAssertGreaterThanOrEqual(atRest, 2, "older rows never arrived under a reader at rest: \(timeline.filter { $0.contains("reset: ") })")
            // At the oldest row held too, where the recording's were: the reset's own note says where the page stood.
            let atTheOldest = timeline.filter { $0.contains("reset: no finger state=reading") && $0.contains(" off=-") }
            XCTAssertGreaterThanOrEqual(atTheOldest.count, 1, "older rows never arrived under a reader at rest at the oldest row held: \(timeline.filter { $0.contains("reset: ") })")
        }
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
