import XCTest

/// A finger opens and shuts a finished turn's "Worked for" line while the next turn streams, and that turn
/// then ends. With `chat.discloseRows` at `spring` the collection view was left showing another row's cell
/// at the running turn's rows, and the turn's end reconfigured one of them from the wrong reuse pool: UIKit
/// raised "Attempted to dequeue a cell for a different registration or reuse identifier than the existing
/// cell when reconfiguring an item" and the app was gone (2026-12-11, three bench runs).
///
/// The taps here are XCUITest's synthesized touches on the line itself, not the scroll bench's call into
/// the cell: the bench only streams the turns (`CMUX_MOBILE_CHAT_BENCH_KIND_HANDS=off`). Reduce Motion has
/// to be off in the simulator: with it on a disclosure opens with no spring.
///
/// Three arms, one test each: today's rows (cut), the spring with today's cell pool decision (the trap),
/// and the spring with `chat.cellPool` at `cell` (the fix).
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
        let app = XCUIApplication()
        // The scroll bench's own launch: a stress chat of rich Codex turns opens by itself and keeps running
        // short turns for the pass's seconds.
        let environment = [
            "CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_STRESS_MOCK": "3", "CMUX_MOBILE_STRESS_MOCK_RATE": "0",
            "CMUX_MOBILE_STRESS_HISTORY": "300", "CMUX_MOBILE_STRESS_STREAM": "0", "CMUX_MOBILE_STRESS_RICH": "1",
            "CMUX_MOBILE_CHAT_BENCH": "1", "CMUX_MOBILE_CHAT_BENCH_PASSES": "kindstream", "CMUX_MOBILE_CHAT_BENCH_KIND_HANDS": "off",
            "CMUX_MOBILE_CHAT_BENCH_KIND_SECONDS": "120", "CMUX_MOBILE_CHAT_BENCH_MOTION": "1", "CMUX_MOBILE_CHAT_BENCH_FOLLOW_MOTION": "1",
        ]
        for (key, value) in environment.merging(switches, uniquingKeysWith: { _, new in new }) { app.launchEnvironment[key] = value }
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }

        let lines = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Worked for"))
        XCTAssertTrue(lines.firstMatch.waitForExistence(timeout: 90), "\(arm): the chat opens with a finished turn's line\n\(app.debugDescription)")
        // The stream starts a few seconds into the pass.
        pause(6)

        let began = Date()
        var rounds = 0
        var taps = 0
        while Date().timeIntervalSince(began) < 80 {
            guard alive(app, arm, "before round \(rounds + 1)", taps) else { return }
            // The lowest "Worked for" line on screen: the turn that just ended, with the running turn under it.
            let screen = app.windows.firstMatch.frame
            var lowest: CGRect?
            for element in lines.allElementsBoundByIndex where element.exists {
                let frame = element.frame
                guard frame.minY > screen.minY + 140, frame.maxY < screen.maxY - 200, frame.height > 8 else { continue }
                if lowest.map({ frame.minY > $0.minY }) ?? true { lowest = frame }
            }
            guard let line = lowest else {
                pause(1)
                continue
            }
            rounds += 1
            // The line stays where it is while its rows open under it: the same place opens and shuts it.
            let point = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: line.minX + 60, dy: line.midY))
            point.tap()
            taps += 1
            pause(1.5)
            if rounds == 1 { attach(app, "\(arm)-1-opened") }
            guard alive(app, arm, "after the opening tap of round \(rounds)", taps) else { return }
            point.tap()
            taps += 1
            pause(1.2)
            if rounds == 1 { attach(app, "\(arm)-2-shut") }
            // The running turn ends within a few seconds.
            pause(4)
            if rounds <= 3 { attach(app, "\(arm)-3-after-round-\(rounds)") }
            guard alive(app, arm, "a few seconds after round \(rounds) shut the line", taps) else { return }
            let jump = app.buttons["Jump to bottom"].firstMatch
            if jump.exists, jump.isHittable {
                jump.tap()
                pause(0.8)
            }
        }
        print("CMUX_WORKED_LINE \(arm): alive after \(rounds) rounds, \(taps) real taps")
        XCTAssertGreaterThan(rounds, 2, "\(arm): fewer than three lines were opened and shut; the run proves nothing")
        attach(app, "\(arm)-9-end")
    }

    /// Whether the app is still in front. A trap ends the process: the test fails here with the tap it followed.
    @MainActor
    private func alive(_ app: XCUIApplication, _ arm: String, _ when: String, _ taps: Int) -> Bool {
        if app.state == .runningForeground { return true }
        print("CMUX_WORKED_LINE \(arm): the app is gone \(when), \(taps) real taps in (state \(app.state.rawValue))")
        XCTFail("\(arm): the app is gone \(when), after \(taps) real taps (state \(app.state.rawValue))")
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
