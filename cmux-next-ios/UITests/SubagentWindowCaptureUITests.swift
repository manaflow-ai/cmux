import XCTest

/// A 2,000-item finished subagent's transcript (the list rig, `CMUX_MOBILE_LIST_SCREEN=subagent`,
/// ListStressChatScreens), captured the same way on any build: as it opens, at its end, read back
/// from the end through held drags, and at its start. With the subagent window (#74279) the oldest
/// items wait on this run's disk and come back a page at a time as the reader scrolls up; without it
/// every item is in memory. The stills are named `uistate~~subagent-window~~<state>~~<look>`.
///
/// `testReadingBackKeepsTheReader` scrolls up from the end in held drags and measures, at every
/// step, the row being read: how far the drag moved it, and whether it moved again while the list
/// was at rest (a page landing above it). Its numbers go in the `subagent-window-readback` note.
final class SubagentWindowCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let group = "subagent-window"
    static let items = 2000

    static func rig(count: Int = items, streams: Bool = false) -> [String: String] {
        var env = ["CMUX_MOBILE_LIST_SCREEN": "subagent", "CMUX_MOBILE_LIST_COUNT": "\(count)",
                   "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0"]
        // Running: a token every 20 ms and a tool call every 500 ms while the reader reads back.
        if streams { env["CMUX_MOBILE_LIST_STREAM"] = "1" }
        return env
    }

    /// The largest accessibility text size.
    static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    @MainActor
    static func opened(_ app: XCUIApplication) -> String? {
        C.wait(app.navigationBars["WireGuard dialer"], "the transcript", timeout: 60)
    }

    @MainActor
    static func footer(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["chat.subagent.footer"].firstMatch
    }

    @MainActor
    static func pill(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["Subagent of Rig chat"].firstMatch
    }

    @MainActor
    static func onScreen(_ app: XCUIApplication, _ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        return !frame.isEmpty && app.windows.firstMatch.frame.contains(frame)
    }

    /// The message rows on screen ("Step N: ..."), by label.
    @MainActor
    static func steps(_ app: XCUIApplication) -> [String: CGRect] {
        RowFrames.read(app.windows.firstMatch) { $0.label.hasPrefix("Step ") ? $0.label : nil }
    }

    @MainActor
    static func settledSteps(_ app: XCUIApplication) -> [String: CGRect] {
        RowFrames.settled(app.windows.firstMatch, timeout: 8) { $0.label.hasPrefix("Step ") ? $0.label : nil }
    }

    /// The item number in a "Step N: ..." label.
    static func number(_ label: String) -> Int? {
        let digits = label.dropFirst(5).prefix { $0.isNumber }
        return Int(digits)
    }

    /// Fast swipes until the end's footer is on screen, then rest.
    @MainActor
    static func toEnd(_ app: XCUIApplication) -> String? {
        for _ in 0..<200 where !onScreen(app, footer(app)) { app.swipeUp(velocity: .fast) }
        guard onScreen(app, footer(app)) else { return "the footer never showed" }
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    /// Held drags up from the end, `count` of them, 400 pt each: the same offset on any build
    /// whose rows have the same heights.
    @MainActor
    static func readBack(_ app: XCUIApplication, count: Int) -> String? {
        let root = app.windows.firstMatch
        for _ in 0..<count { RowFrames.drag(root, by: 400) }
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    /// Fast swipes down until the parent pill (the transcript's first row) is on screen.
    @MainActor
    static func toStart(_ app: XCUIApplication) -> String? {
        for _ in 0..<300 where !onScreen(app, pill(app)) {
            app.swipeDown(velocity: .fast)
            if !pill(app).exists { C.pause(0.3) }
        }
        guard onScreen(app, pill(app)) else { return "the parent pill never showed" }
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    @MainActor
    func testSubagentWindowStates() {
        let g = Self.group
        capture([
            Scene(group: g, id: "open", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { _ = Self.settledSteps(app); C.pause(1.5); return nil }])
            },
            Scene(group: g, id: "end", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }])
            },
            Scene(group: g, id: "read-back-20", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 20) }])
            },
            Scene(group: g, id: "read-back-60", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 60) }])
            },
            Scene(group: g, id: "start", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toStart(app) }])
            },
            // Under the window's 300 items: nothing goes to disk, the transcript is the same on any build.
            Scene(group: g, id: "small-250-end", env: Self.rig(count: 250), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }])
            },
            // The largest text size: rows several times taller, so a page back covers more screens.
            Scene(group: g, id: "read-back-20-ax", args: Self.largestText, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 20) }])
            },
        ])
    }

    /// The same read-back while the subagent still runs (a token every 20 ms, a call every 500 ms): the
    /// reader away from the end holds the window, and the stream lands below them.
    @MainActor
    func testReadingBackWhileRunningKeepsTheReader() {
        readBack(env: Self.rig(streams: true), args: [], label: "running", drags: 60)
    }

    /// The read-back at the largest text size.
    @MainActor
    func testReadingBackAtLargestTextKeepsTheReader() {
        readBack(env: Self.rig(), args: Self.largestText, label: "largest-text", drags: 80)
    }

    /// From the end, held drags of 400 pt toward the start. At each step: the row read before the
    /// drag, where the drag left it (its move), and where it is 1.5 s later at rest (a page that
    /// landed above it in the meantime would move it). Stops at the parent pill or after 160 drags.
    @MainActor
    func testReadingBackKeepsTheReader() {
        readBack(env: Self.rig(), args: [], label: "finished", drags: 160)
    }

    @MainActor
    private func readBack(env: [String: String], args: [String], label: String, drags: Int) {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"] + args
        app.launch()
        defer { app.terminate() }
        XCTAssertNil(Self.opened(app))
        XCTAssertNil(Self.toEnd(app))
        let root = app.windows.firstMatch
        var lines: [String] = ["step\treader\tdrag_move\trest_drift\tlowest_step_seen"]
        var moves: [CGFloat] = []
        var worstDrift: CGFloat = 0
        var lowest = Int.max
        var steps = 0
        for step in 0..<drags {
            if Self.onScreen(app, Self.pill(app)) { break }
            let before = Self.settledSteps(app)
            guard let reader = RowFrames.reader(before, in: root), let from = before[reader] else {
                RowFrames.drag(root, by: 400)
                lines.append("\(step)\t-\t-\t-\t\(lowest)")
                continue
            }
            RowFrames.drag(root, by: 400)
            let moved = Self.settledSteps(app)
            C.pause(1.5)
            let rested = Self.settledSteps(app)
            for label in rested.keys { if let n = Self.number(label) { lowest = min(lowest, n) } }
            steps += 1
            guard let at = moved[reader] else {
                // The drag took the row off screen (a row shorter than the drag): its next read wins.
                lines.append("\(step)\t\(reader.prefix(9))\toff\t-\t\(lowest)")
                continue
            }
            let move = at.minY - from.minY
            moves.append(move)
            let drift = rested[reader].map { abs($0.minY - at.minY) } ?? .infinity
            worstDrift = max(worstDrift, drift)
            lines.append(String(format: "%d\t%@\t%.1f\t%.1f\t%d", step, String(reader.prefix(9)), move, drift, lowest))
        }
        let sorted = moves.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let worstMove = moves.map { abs($0 - median) }.max() ?? 0
        let summary = String(format: "SUBAGENT-WINDOW-READBACK case=%@ steps=%d measured=%d median_move=%.1f worst_move_off_median=%.1f worst_rest_drift=%.1f lowest_step_seen=%d pill=%@",
                             label, steps, moves.count, median, worstMove, worstDrift, lowest, Self.onScreen(app, Self.pill(app)) ? "yes" : "no")
        print(summary)
        let note = XCTAttachment(string: ([summary] + lines).joined(separator: "\n"))
        note.name = "subagent-window-readback-\(label)"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertLessThanOrEqual(worstDrift, 1, "the row being read moved at rest (a page landed under it)")
    }
}
