import XCTest

/// The reader's shift while a 2,000-item subagent's older rows come back (the subagent window,
/// #74279): from the end, held drags of 400 pt toward the start, on the same rig as
/// SubagentWindowCaptureUITests. At each step it measures the row being read: how far the drag moved
/// it, and whether it moved again while the list was at rest (a page that landed above it in the
/// meantime would move it). Each test's numbers go in its `subagent-window-readback-<case>` note and
/// a `SUBAGENT-WINDOW-READBACK` line; it fails when the row being read moves at rest.
///
/// Its own suite, not the parity suite's: about 300 held drags take longer than the stills, and the
/// parity gate runs its suite twice (base and head) in one fleet step.
final class SubagentWindowReadBackUITests: XCTestCase {
    typealias S = SubagentWindowCaptureUITests

    /// A finished subagent: stops at the parent pill or after 160 drags.
    @MainActor
    func testReadingBackKeepsTheReader() {
        readBack(env: S.rig(), args: [], label: "finished", drags: 160)
    }

    /// The same read-back while the subagent still runs (a token every 20 ms, a call every 500 ms): the
    /// reader away from the end holds the window, and the stream lands below them.
    @MainActor
    func testReadingBackWhileRunningKeepsTheReader() {
        readBack(env: S.rig(streams: true), args: [], label: "running", drags: 60)
    }

    /// The read-back at the largest text size.
    @MainActor
    func testReadingBackAtLargestTextKeepsTheReader() {
        readBack(env: S.rig(), args: S.largestText, label: "largest-text", drags: 80)
    }

    @MainActor
    private func readBack(env: [String: String], args: [String], label: String, drags: Int) {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"] + args
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        XCTAssertNil(S.opened(app))
        XCTAssertNil(S.toEnd(app))
        let root = app.windows.firstMatch
        var lines: [String] = ["step\treader\tdrag_move\trest_drift\tlowest_step_seen"]
        var moves: [CGFloat] = []
        var worstDrift: CGFloat = 0
        var lowest = Int.max
        var steps = 0
        for step in 0..<drags {
            if S.onScreen(app, S.pill(app)) { break }
            let before = S.settledSteps(app)
            guard let reader = RowFrames.reader(before, in: root), let from = before[reader] else {
                RowFrames.drag(root, by: 400)
                lines.append("\(step)\t-\t-\t-\t\(lowest)")
                continue
            }
            RowFrames.drag(root, by: 400)
            let moved = S.settledSteps(app)
            UIStateCaptureCase.pause(1.5)
            let rested = S.settledSteps(app)
            for label in rested.keys { if let n = S.number(label) { lowest = min(lowest, n) } }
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
                             label, steps, moves.count, median, worstMove, worstDrift, lowest, S.onScreen(app, S.pill(app)) ? "yes" : "no")
        print(summary)
        let note = XCTAttachment(string: ([summary] + lines).joined(separator: "\n"))
        note.name = "subagent-window-readback-\(label)"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertLessThanOrEqual(worstDrift, 1, "the row being read moved at rest (a page landed under it)")
    }
}
