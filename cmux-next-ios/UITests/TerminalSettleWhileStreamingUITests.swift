import XCTest

/// Where a terminal page comes to rest while its terminal streams: the end of a fling that older
/// rows arrived in, a page that follows the newest row, a reader just above it, and Jump to
/// bottom from far up (Aziz, 2026-12-15, a recording of the app on a long session printing in
/// bursts).
///
/// The flood bench's fake Mac (`TerminalFloodBench`) keeps a scrollback and answers as the real
/// daemon does: the screen alone at first, older rows 2,000 at a time on a second attach whose
/// replay rebuilds the phone's copy of the terminal, each answer a link's round trip late.
/// `TerminalScrollProbe` reads the page on every display frame, before it is committed.
///
/// Prints one `SETTLE_BENCH` line of JSON per case.
final class TerminalSettleWhileStreamingUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: A fling that crosses a rebuild

    /// A finger's fling up crosses the line older rows are asked at, and their replay lands
    /// while UIKit decelerates the page: every row is rebuilt and 2,000 are put above the ones
    /// on screen, under the deceleration.
    ///
    /// The fake Mac's history lines are numbered, one a row, so the probe reads where the page is
    /// from the line at its top (`fling` in the report), not from the phone's row numbers, which
    /// the rebuild replaces. The rows go one way for the whole deceleration, no frame moves them
    /// further than a decelerating page can, and they are where the fling left them once the
    /// page is at rest. A deceleration that worked its offsets out from where it began (before
    /// the rows above were there) would end at the wrong rows or bounce off an edge that is no
    /// longer one.
    @MainActor
    func testAFlingThatOlderRowsArriveInGoesOnAndRestsWhereItStops() throws {
        try flingAcrossARebuild(linkMs: 90, name: "fling")
    }

    /// The same on a slow link (each answer 250 ms late: the rows arrive a second after they were
    /// asked for, in the deceleration's last, slow stretch).
    @MainActor
    func testAFlingThatOlderRowsArriveInLateGoesOnAndRestsWhereItStops() throws {
        try flingAcrossARebuild(linkMs: 250, name: "fling-slow-link")
    }

    /// The terminal reports its row count from its renderer's thread, in no order with the replay's
    /// batches: a count taken inside the replay can be the first one heard after its last batch.
    /// Here every replay's is (the bench hands the screen the count of its first 7/8). A reader
    /// flung up from the newest rows is on rows that count leaves out: placed by it, the page went
    /// 247 rows further up mid-deceleration. The rows wait for the replay's own count.
    @MainActor
    func testAFlingGoesOnWhenARowCountFromInsideTheReplayIsHeardLast() throws {
        try flingAcrossARebuild(linkMs: 90, name: "fling-mid-replay-count", extra: ["-CmuxMobileFloodBenchMidReplayReport"])
    }

    @MainActor
    private func flingAcrossARebuild(linkMs: Int, name: String, extra: [String] = []) throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchScroll", "mark", "-CmuxMobileFloodBenchSeconds", "20",
            "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchHistoryRows", "9000", "-CmuxMobileFloodBenchLinkMs", "\(linkMs)",
            "-CmuxMobileFloodBenchMode", "agent", "-CmuxMobileFloodBenchAgentHz", "30", "-CmuxMobileFloodBenchScrollTrackTop",
            // Asked by where the page is (the rule before 2026-12-16): the bench puts the page a page
            // below that line with flings of its own, which the rule by speed would answer with a
            // fetch before the finger's flick. How the rows are placed under a deceleration is the same.
            "-CmuxMobileOlderRowsByPlace",
        ] + extra
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        // The phone holds the screen alone: a flick up brings the first 2,000 rows, as it bounces.
        try reach(phase, "pull", timeout: 90)
        keep(app, "\(name)-1-the-screen-alone")
        flick(app)
        for round in 1...3 {
            // A page below the line older rows are asked at: the flick crosses it.
            try reach(phase, "mark-\(round)", timeout: 60)
            if round == 1 { keep(app, "\(name)-2-below-the-line") }
            flick(app)
        }
        // The bench rests the page for two seconds after the last fling, then reports.
        let scroll = try result(app, name: name)
        keep(app, "\(name)-3-at-rest-after-the-last-fling")
        let timeline = scroll["timeline"] as? [String] ?? []
        XCTAssertEqual(scroll["unexpectedSteps"] as? Int, 0, "a flick brought no older rows, or left the page elsewhere than on its rows: \(scroll["steps"] ?? "-")")
        let fling = scroll["fling"] as? [String: Any] ?? [:]
        XCTAssertGreaterThanOrEqual(fling["rebuildsCrossed"] as? Int ?? 0, 2, "older rows placed while the page decelerated: \(fling); \(timeline)")
        if !extra.isEmpty {
            XCTAssertGreaterThanOrEqual(timeline.filter { $0.contains("bench: a report from inside the replay") }.count, 2, "the bench handed no count from inside a replay: \(timeline)")
            XCTAssertFalse((fling["placed"] as? [String] ?? []).isEmpty, "no rebuild's rows were read before and after they were placed: \(fling); \(timeline)")
        }
        XCTAssertEqual(fling["backFrames"] as? Int, 0, "the rows went back the way they came mid-fling (at most \(fling["backMaxPt"] ?? "-") pt): \(fling["log"] ?? "-")")
        XCTAssertEqual(fling["jumpFrames"] as? Int, 0, "the rows jumped mid-fling (at most \(fling["jumpMaxPt"] ?? "-") pt over a decelerating page's move): \(fling["log"] ?? "-")")
        XCTAssertEqual(fling["endJumps"] as? Int, 0, "the page rested elsewhere than where its fling ended (at most \(fling["endJumpMaxPt"] ?? "-") pt): \(fling["log"] ?? "-")")
        XCTAssertEqual(timeline.filter { $0.contains("place DROPPED") }.count, 0, "a reader lost their place: \(timeline.filter { $0.contains("DROPPED") })")
        XCTAssertEqual(timeline.filter { $0.contains("gate expired") }.count, 0, "a replay was not in by its deadline")
        let rebuilt = scroll["rebuilt"] as? [String: Any] ?? [:]
        XCTAssertEqual(rebuilt["bareFrames"] as? Int, 0, "frames with the rows being rebuilt and nothing over them: \(rebuilt)")
        for (key, stats) in scroll["phases"] as? [String: [String: Any]] ?? [:] where key.hasPrefix("reading") {
            XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
        }
    }

    // MARK: A stream that comes in bursts

    /// At the bottom of a terminal whose program prints in bursts (3 to 120 lines, then a pause of
    /// up to 1.2 s): the page follows. No frame shows a blank row above the composer, the page
    /// never goes back up, and it rests on the last row when the output stops.
    @MainActor
    func testAFollowingPageStaysOnTheLastRowWhileOutputComesInBursts() throws {
        let app = XCUIApplication()
        app.launchArguments += Self.bursts + ["-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "25",
                                              "-CmuxMobileFloodBenchPrefillRows", "400"]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        try reach(phase, "flood", timeout: 60)
        hold(6)
        keep(app, "follow-1-in-the-stream")
        hold(8)
        keep(app, "follow-2-in-the-stream")
        let scroll = try result(app, name: "follow")
        keep(app, "follow-3-the-stream-stopped")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        XCTAssertGreaterThan(phases["following+flood"]?["frames"] as? Int ?? 0, 600, "frames measured while following the stream")
        XCTAssertEqual(phases.keys.filter { !$0.hasPrefix("following") }, [], "the page left the bottom with nobody touching it")
        for (key, stats) in phases {
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            XCTAssertEqual(stats["followBackFrames"] as? Int, 0, "\(key): the following page went back up (at most \(stats["followBackMaxPt"] ?? "-") pt): \(scroll["followBack"] ?? "-")")
        }
        XCTAssertEqual(scroll["restPhase"] as? String, "following", "the page follows after the stream")
        XCTAssertLessThanOrEqual(scroll["restBelowBottomPt"] as? Double ?? .infinity, 0.5, "the page rests on the last row")
    }

    /// A reader one row above the newest rows of the same stream. With nothing arriving, a finger
    /// moves the page up by a row or so and lifts; then the stream starts. The reader's rows stay
    /// where they are for the twelve seconds of bursts that follow: the page does not go back to
    /// the bottom at the lift, and nothing that arrives moves it.
    ///
    /// A lift within two rows of the bottom used to follow again whichever way the finger went
    /// (verify/terminal-scroll-model.md), so a small scroll up to hold a line did nothing: the
    /// page went back down and on with the output.
    @MainActor
    func testAReaderOneRowAboveTheNewestRowsIsNotMovedWhileOutputComesInBursts() throws {
        let app = XCUIApplication()
        app.launchArguments += Self.bursts + ["-CmuxMobileFloodBenchScroll", "touch", "-CmuxMobileFloodBenchSeconds", "14",
                                              "-CmuxMobileFloodBenchPrefillRows", "400", "-CmuxMobileFloodBenchIdleSeconds", "10"]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        try reach(phase, "ready", timeout: 90)
        keep(app, "reader-1-at-the-bottom")
        // Up by a row and a half at most, slowly, the finger stopped before it lifts (no momentum).
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 26)), withVelocity: XCUIGestureVelocity(60),
                    thenHoldForDuration: 0.4)
        hold(0.5)
        keep(app, "reader-2-one-row-up")
        try reach(phase, "flood", timeout: 60)
        hold(6)
        keep(app, "reader-3-six-seconds-of-bursts-later")
        let scroll = try result(app, name: "reader")
        keep(app, "reader-4-the-stream-stopped")
        let timeline = scroll["timeline"] as? [String] ?? []
        let settles = timeline.filter { $0.contains("settled -> ") }
        XCTAssertEqual(settles.count, 1, "one lift: \(settles)")
        let lift = settles.first ?? ""
        // The lift was the small one this case is about: under two rows from the bottom.
        let rows = number(before: " rows above the bottom", in: lift)
        XCTAssertNotNil(rows, "no distance in \(lift)")
        XCTAssertGreaterThan(rows ?? 0, 0.5, "the finger moved the page up: \(lift)")
        XCTAssertLessThan(rows ?? .infinity, 2, "the finger moved the page under two rows: \(lift)")
        XCTAssertTrue(lift.contains("settled -> reading"), "the lift left the page on its rows, a row above the bottom: \(lift)")
        let phases = scroll["phases"] as? [String: [String: Any]] ?? [:]
        XCTAssertGreaterThan(phases["reading+flood"]?["frames"] as? Int ?? 0, 400, "frames measured at rest a row above the newest rows: \(phases.keys.sorted())")
        XCTAssertNil(phases["following+flood"], "the page followed the stream")
        for (key, stats) in phases {
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["misplacedFrames"] as? Int, 0, "\(key): frames placed where their rows do not belong: \(scroll["misplaced"] ?? "-")")
            if key.hasPrefix("reading") {
                XCTAssertEqual(stats["readerMovedFrames"] as? Int, 0, "\(key): the reader's rows moved (at most \(stats["readerMovedMaxPt"] ?? "-") pt)")
            }
        }
        XCTAssertEqual(scroll["restPhase"] as? String, "reading", "the reader is still on their rows when the stream stops")
    }

    /// Jump to bottom from 10,000 rows up, in the same stream. The bench flings the page to the
    /// oldest row held (each fling brings 2,000 older rows). The first jump is the bench's own,
    /// 60 ms after older rows were asked for that far up, so their replay rebuilds the terminal
    /// in the glide. It comes first: the phone's copy of the terminal is full a few fetches
    /// later, and no older rows are asked for then. The pill is tapped here for the two jumps
    /// after it, the last from far up a full copy. Each time the page follows from then on and
    /// is on the last row; no frame of a following page shows a blank row or goes back up.
    @MainActor
    func testJumpToBottomFromFarUpLandsOnTheLastRowWhileOutputComesInBursts() throws {
        let app = XCUIApplication()
        app.launchArguments += Self.bursts + ["-CmuxMobileFloodBenchScroll", "far", "-CmuxMobileFloodBenchSeconds", "30",
                                              "-CmuxMobileFloodBenchHistoryRows", "40000",
                                              // Asked by where the page is, 2,000 rows a fetch: asked by its speed, the
                                              // bench's flings (the whole history in one) bring 6,000 at a time, and the
                                              // copy is full before a fetch is asked for 10,000 rows up. How a jump glides
                                              // and where it lands is the same.
                                              "-CmuxMobileOlderRowsByPlace"]
        app.launch()
        defer { app.terminate() }
        let phase = app.staticTexts["flood-bench.phase"]
        XCTAssertTrue(phase.waitForExistence(timeout: 60), "the bench never started")
        let jump = app.buttons["terminal.jumpToBottom"]
        for round in 2...3 {
            try reach(phase, "far-\(round)", timeout: 180)
            XCTAssertTrue(jump.waitForExistence(timeout: 5), "no Jump to bottom far up")
            keep(app, "jump-\(round)-far-up")
            jump.tap()
            hold(1.2)
            keep(app, "jump-\(round)-landed")
            XCTAssertFalse(jump.exists, "Jump to bottom still shows after its tap")
            // (The last jump ends the script: the result is waited for below.)
            if round < 3 { try reach(phase, "flood", timeout: 60) }
        }
        let scroll = try result(app, name: "jump-far", timeout: 300)
        keep(app, "jump-far-at-rest-after-the-stream")
        let timeline = scroll["timeline"] as? [String] ?? []
        let steps = scroll["steps"] as? [[String: Any]] ?? []
        XCTAssertEqual(steps.count, 3, "three jumps: \(steps)")
        XCTAssertEqual(scroll["unexpectedSteps"] as? Int, 0, "a jump from under 10,000 rows up, or one that did not follow, or never reached the last row: \(steps)")
        // The first jump's glide had a rebuild in it: older rows were asked for with the page 10,000
        // rows up (the step's `rowsUp`), their reset came before the glide ended and their rows
        // were laid out after the tap.
        XCTAssertEqual(steps.first?["rebuiltInGlide"] as? Bool, true, "no rebuild in the first jump's glide: \(steps.first ?? [:]); \(timeline.filter { $0.contains("[jump 1]") })")
        XCTAssertEqual(steps.first?["copyFull"] as? Bool, false, "the phone's copy was full at the first jump: no older rows can come in its glide")
        // The last jump was from far up a full copy.
        XCTAssertEqual(steps.last?["copyFull"] as? Bool, true, "the phone's copy never filled: the last jump is not one from a full copy (\(steps))")
        XCTAssertEqual(timeline.filter { $0.contains("gate expired") }.count, 0, "a replay was not in by its deadline")
        for (key, stats) in scroll["phases"] as? [String: [String: Any]] ?? [:] where !key.hasPrefix("interacting") {
            XCTAssertEqual(stats["blankFrames"] as? Int, 0, "\(key): frames with blank rows: \(scroll["blank"] ?? "-")")
            XCTAssertEqual(stats["emptyFrames"] as? Int, 0, "\(key): frames mostly of background where the terminal has rows")
            if key.hasPrefix("following") {
                XCTAssertEqual(stats["followBackFrames"] as? Int, 0, "\(key): the following page went back up (at most \(stats["followBackMaxPt"] ?? "-") pt): \(scroll["followBack"] ?? "-")")
            }
        }
        XCTAssertEqual(scroll["restPhase"] as? String, "following", "the page follows after the stream")
        XCTAssertLessThanOrEqual(scroll["restBelowBottomPt"] as? Double ?? .infinity, 0.5, "the page rests on the last row")
    }

    /// A program that prints in bursts, hosted as a workspace tab hosts a terminal, over a relayed link.
    private static let bursts = [
        "-CmuxMobileFloodBench", "-CmuxMobileFloodBenchHost", "tab", "-CmuxMobileFloodBenchMode", "agent",
        "-CmuxMobileFloodBenchAgentStyle", "stream", "-CmuxMobileFloodBenchLinkMs", "90",
    ]

    // MARK: Helpers

    private func hold(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "hold")], timeout: seconds)
    }

    @MainActor
    private func keep(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "settle-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func reach(_ phase: XCUIElement, _ label: String, timeout: TimeInterval) throws {
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: phase)
        guard XCTWaiter.wait(for: [reached], timeout: timeout) == .completed else {
            throw Stalled(label: label, at: phase.label)
        }
    }

    /// The bench did not get to a phase in time.
    private struct Stalled: Error, CustomStringConvertible {
        let label: String, at: String
        var description: String { "the bench never reached \(label) (it is at \(at))" }
    }

    /// The number that ends where `suffix` begins in `note`.
    private func number(before suffix: String, in note: String) -> Double? {
        guard let end = note.range(of: suffix)?.lowerBound else { return nil }
        let digits = note[..<end].reversed().prefix { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(String(digits.reversed()))
    }

    /// A fling up: a finger moving down the rows above the composer, lifted while it moves.
    @MainActor
    private func flick(_ app: XCUIApplication) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                   withVelocity: XCUIGestureVelocity(9000), thenHoldForDuration: 0)
    }

    /// The bench's scroll report once the run is done, printed and attached.
    @MainActor
    private func result(_ app: XCUIApplication, name: String, timeout: TimeInterval = 180) throws -> [String: Any] {
        let result = app.staticTexts["flood-bench.result"]
        XCTAssertTrue(result.waitForExistence(timeout: timeout), "no bench result")
        print("SETTLE_BENCH \(name) \(result.label)")
        let summary = XCTAttachment(string: result.label)
        summary.name = "settle-bench-result-\(name)"
        summary.lifetime = .keepAlways
        add(summary)
        let object = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(result.label.utf8)) as? [String: Any], "no JSON in \(result.label)")
        return try XCTUnwrap(object["scroll"] as? [String: Any], "no scroll report in \(result.label)")
    }
}
