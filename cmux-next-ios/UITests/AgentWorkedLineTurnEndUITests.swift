import XCTest

/// A finger opens and shuts a finished turn's "Worked for" line while the next turn streams, and that turn
/// then ends. With `chat.discloseRows` at `spring` the collection view was left showing another row's cell
/// at the running turn's rows, and the turn's end reconfigured one of them from the wrong reuse pool: UIKit
/// raised "Attempted to dequeue a cell for a different registration or reuse identifier than the existing
/// cell when reconfiguring an item" and the app was gone (2026-12-11, in the scroll bench's `kindstream` pass).
///
/// The taps here are XCUITest's synthesized touches on the line itself, not the scroll bench's call into
/// the cell: the bench only streams the turns (`CMUX_MOBILE_CHAT_BENCH_KIND_HANDS=off`). Reduce Motion has
/// to be off in the simulator: with it on a disclosure opens with no spring.
///
/// Three arms, one test each: today's rows (cut), the spring with today's cell pool decision (the
/// reproduction: it fails when the app is gone), and the spring with `chat.cellPool` at `cell` (the fix).
/// Each attaches `<arm>-record`, one line a round: where the line was, where it was found again for the
/// second tap, and whether the app was still there. A round counts only when both taps landed on the line.
final class AgentWorkedLineTurnEndUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testRealTapsWithRowsCut() { run("cut", [:]) }
    @MainActor func testRealTapsWithRowsSpring() { run("spring", ["CMUX_MOBILE_CHAT_DISCLOSE_ROWS": "spring"]) }
    @MainActor func testRealTapsWithRowsSpringAndCellPoolFix() {
        run("spring-cell", ["CMUX_MOBILE_CHAT_DISCLOSE_ROWS": "spring", "CMUX_MOBILE_CHAT_CELL_POOL": "cell"])
    }

    @MainActor
    private func run(_ arm: String, _ switches: [String: String]) {
        XCUIDevice.shared.orientation = .portrait
        var record: [String] = []
        let app = XCUIApplication()
        // The scroll bench's own launch: a stress chat of rich Codex turns opens by itself and keeps running
        // short turns for the pass's seconds.
        let environment = [
            "CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_STRESS_MOCK": "3", "CMUX_MOBILE_STRESS_MOCK_RATE": "0",
            "CMUX_MOBILE_STRESS_HISTORY": "300", "CMUX_MOBILE_STRESS_STREAM": "0", "CMUX_MOBILE_STRESS_RICH": "1",
            "CMUX_MOBILE_CHAT_BENCH": "1", "CMUX_MOBILE_CHAT_BENCH_PASSES": "kindstream", "CMUX_MOBILE_CHAT_BENCH_KIND_HANDS": "off",
            "CMUX_MOBILE_CHAT_BENCH_KIND_SECONDS": "150", "CMUX_MOBILE_CHAT_BENCH_MOTION": "1", "CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION": "1",
        ]
        for (key, value) in environment.merging(switches, uniquingKeysWith: { _, new in new }) { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer {
            let attachment = XCTAttachment(string: record.joined(separator: "\n"))
            attachment.name = "\(arm)-record"
            attachment.lifetime = .keepAlways
            add(attachment)
            app.terminate()
        }

        let lines = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Worked for"))
        XCTAssertTrue(lines.firstMatch.waitForExistence(timeout: 90), "\(arm): the chat opens with a finished turn's line\n\(app.debugDescription)")
        // The stream starts a few seconds into the pass.
        pause(6)
        let screen = app.windows.firstMatch.frame
        let band = (top: screen.minY + 130, bottom: screen.maxY - 170)
        record.append("\(arm): screen \(Int(screen.width))x\(Int(screen.height)), lines looked for between y \(Int(band.top)) and \(Int(band.bottom))")

        let began = Date()
        var rounds = 0
        var landed = 0
        while Date().timeIntervalSince(began) < 100 {
            guard alive(app, arm, "before round \(rounds + 1)", &record) else { return }
            // The lowest "Worked for" line on screen: the turn that just ended, with the running turn under it.
            guard let line = find(lines, band, label: nil, near: nil) else {
                pause(0.7)
                continue
            }
            rounds += 1
            let said = "round \(rounds) at \(Int(Date().timeIntervalSince(began))) s: '\(line.label)' at y \(Int(line.frame.midY))"
            tap(app, line.frame)
            pause(0.4)
            if rounds <= 2 { attach(app, "\(arm)-round-\(rounds)-1-after-open-tap") }
            pause(0.9)
            guard alive(app, arm, "after the opening tap of round \(rounds)", &record) else {
                record.append(said + "; the app was gone after the opening tap")
                return
            }
            // The same line, wherever it is now (it stays put when the tap opened it).
            guard let again = find(lines, band, label: line.label, near: line.frame.midY) else {
                record.append(said + "; opened; NOT FOUND for the second tap (no second tap)")
                jumpToNewest(app)
                continue
            }
            tap(app, again.frame)
            landed += 1
            pause(0.4)
            if rounds <= 2 { attach(app, "\(arm)-round-\(rounds)-2-after-shut-tap") }
            // The running turn ends within a few seconds of the tap.
            pause(4.5)
            if rounds <= 2 { attach(app, "\(arm)-round-\(rounds)-3-five-seconds-on") }
            let there = app.state == .runningForeground
            record.append(said + "; second tap on it at y \(Int(again.frame.midY)) (moved \(Int(again.frame.midY - line.frame.midY)) pt); 5 s on the app is \(there ? "there" : "GONE")")
            guard alive(app, arm, "within 5 s of round \(rounds) shutting the line", &record) else { return }
            jumpToNewest(app)
        }
        record.append("\(arm): alive after \(rounds) rounds, \(landed) with both taps on the line")
        XCTAssertGreaterThan(landed, 2, "\(arm): fewer than three lines got both taps; the run proves nothing\n\(record.joined(separator: "\n"))")
        attach(app, "\(arm)-9-end")
    }

    /// A "Worked for" line in the band: the one labelled `label` nearest `y`, or with neither the lowest one.
    /// (Only a line: a row that reads its whole content out starts with the same words and is taller.)
    @MainActor
    private func find(_ lines: XCUIElementQuery, _ band: (top: CGFloat, bottom: CGFloat), label: String?, near y: CGFloat?) -> (label: String, frame: CGRect)? {
        var best: (label: String, frame: CGRect)?
        for element in lines.allElementsBoundByIndex where element.exists {
            let frame = element.frame
            guard frame.height > 8, frame.height < 70, frame.minY > band.top, frame.maxY < band.bottom else { continue }
            let text = element.label
            if let label, text != label { continue }
            if let y {
                if best.map({ abs(frame.midY - y) < abs($0.frame.midY - y) }) ?? true { best = (text, frame) }
            } else if best.map({ frame.minY > $0.frame.minY }) ?? true {
                best = (text, frame)
            }
        }
        return best
    }

    /// One touch on the line's text, a little in from its left edge.
    @MainActor
    private func tap(_ app: XCUIApplication, _ frame: CGRect) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + min(48, frame.width / 2), dy: frame.midY)).tap()
    }

    @MainActor
    private func jumpToNewest(_ app: XCUIApplication) {
        let jump = app.buttons["Jump to bottom"].firstMatch
        if jump.exists, jump.isHittable {
            jump.tap()
            pause(0.8)
        }
    }

    /// Whether the app is still in front. A trap ends the process: the test fails here with the tap it followed.
    @MainActor
    private func alive(_ app: XCUIApplication, _ arm: String, _ when: String, _ record: inout [String]) -> Bool {
        if app.state == .runningForeground { return true }
        record.append("\(arm): the app is gone \(when) (state \(app.state.rawValue))")
        XCTFail("\(arm): the app is gone \(when) (state \(app.state.rawValue))\n\(record.joined(separator: "\n"))")
        return false
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        guard app.state == .runningForeground else { return }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
